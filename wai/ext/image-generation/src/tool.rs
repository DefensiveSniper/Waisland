use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use schemars::JsonSchema;
use schemars::r#gen::SchemaSettings;
use serde::Deserialize;
use serde_json::Map;
use serde_json::Value;
use wai_api::ImageBackground;
use wai_api::ImageEditRequest;
use wai_api::ImageGenerationRequest;
use wai_api::ImageQuality;
use wai_api::ImageUrl;
use wai_core::context::extension_image_generation_output_hint;
use wai_core::image_generation_artifact_path;
use wai_extension_api::ExtensionTurnItem;
use wai_extension_api::FunctionCallError;
use wai_extension_api::ToolCall;
use wai_extension_api::ToolExecutor;
use wai_extension_api::ToolName;
use wai_extension_api::ToolOutput;
use wai_extension_api::ToolPayload;
use wai_extension_api::ToolSpec;
use wai_extension_api::parse_tool_input_schema;
use wai_protocol::items::ImageGenerationItem;
use wai_protocol::models::ContentItem;
use wai_protocol::models::DEFAULT_IMAGE_DETAIL;
use wai_protocol::models::FunctionCallOutputBody;
use wai_protocol::models::FunctionCallOutputContentItem;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_protocol::models::ResponseInputItem;
use wai_protocol::models::ResponseItem;
use wai_tools::ResponsesApiNamespace;
use wai_tools::ResponsesApiNamespaceTool;
use wai_tools::ResponsesApiTool;
use wai_tools::ToolExposure;
use wai_tools::default_namespace_description;
use wai_utils_absolute_path::AbsolutePathBuf;
use wai_utils_image::PromptImageBudget;
use wai_utils_image::validate_and_compress_generated_preview;

use crate::CONFIGURED_TOOL_NAME;
use crate::IMAGE_GEN_NAMESPACE;
use crate::IMAGEGEN_TOOL_NAME;
use crate::backend::CodexImagesBackend;
use crate::backend::ConfiguredImageBackend;
use crate::backend::ImageGenOptions;
use crate::backend::InlineImage;

const IMAGE_MODEL: &str = "gpt-image-2";
const MAX_EDIT_IMAGES: usize = 5;
const MAX_GOOGLE_REFERENCE_IMAGES: usize = 14;
const MAX_OPENAI_REFERENCE_IMAGES: usize = 16;
const MAX_LOCAL_IMAGE_BYTES: usize = 100 * 1024 * 1024;
const IMAGEGEN_DESCRIPTION: &str = include_str!("../imagegen_description.md");
// 回传给对话模型的预览预算：长边 1568px、JPEG 75% 质量、上限 1 MB，本地落盘与界面仍留无损原图。
const MODEL_PREVIEW_BUDGET: PromptImageBudget = PromptImageBudget {
    max_dimension: 1568,
    target_bytes: 1024 * 1024,
    start_quality: 75,
    min_quality: 45,
};

fn validate_and_preview_for_model(
    b64_data: &str,
    mime_type: &str,
) -> Result<(String, String), &'static str> {
    validate_and_compress_generated_preview(b64_data, mime_type, &MODEL_PREVIEW_BUDGET)
}

#[derive(Clone)]
pub(crate) struct ImageGenerationTool {
    backend: CodexImagesBackend,
    codex_home: AbsolutePathBuf,
    thread_id: String,
}

impl ImageGenerationTool {
    pub(crate) fn new(
        backend: CodexImagesBackend,
        codex_home: AbsolutePathBuf,
        thread_id: String,
    ) -> Self {
        Self {
            backend,
            codex_home,
            thread_id,
        }
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ImagegenArgs {
    prompt: String,
    action: ImagegenAction,
}

#[derive(Debug, Deserialize, JsonSchema, Default, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum ImagegenAction {
    #[default]
    Generate,
    Edit,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolCall> for ImageGenerationTool {
    fn tool_name(&self) -> ToolName {
        ToolName::namespaced(IMAGE_GEN_NAMESPACE, IMAGEGEN_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        imagegen_tool_spec()
    }

    fn exposure(&self) -> ToolExposure {
        ToolExposure::Direct
    }

    async fn handle(&self, call: ToolCall) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let args = parse_args(&call)?;
        let request = request_for_action(&args, call.conversation_history.items())?;
        call.turn_item_emitter
            .emit_started(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                id: call.call_id.clone(),
                status: "in_progress".to_string(),
                revised_prompt: None,
                result: String::new(),
                saved_path: None,
            }))
            .await;
        let response = match request {
            ImageRequest::Generate(request) => self.backend.generate(request).await,
            ImageRequest::Edit(request) => self.backend.edit(request).await,
        };
        let response = match response {
            Ok(response) => response,
            Err(err) => {
                call.turn_item_emitter
                    .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                        id: call.call_id.clone(),
                        status: "failed".to_string(),
                        revised_prompt: Some(args.prompt),
                        result: String::new(),
                        saved_path: None,
                    }))
                    .await;
                return Err(FunctionCallError::RespondToModel(format!(
                    "image generation failed: {err}"
                )));
            }
        };
        let Some(result) = response.data.into_iter().next().map(|data| data.b64_json) else {
            call.turn_item_emitter
                .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                    id: call.call_id.clone(),
                    status: "failed".to_string(),
                    revised_prompt: Some(args.prompt),
                    result: String::new(),
                    saved_path: None,
                }))
                .await;
            return Err(FunctionCallError::RespondToModel(
                "image generation returned no image data".to_string(),
            ));
        };
        let (preview_b64, preview_mime) = match validate_and_preview_for_model(&result, "image/png")
        {
            Ok(preview) => preview,
            Err(reason) => {
                call.turn_item_emitter
                    .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                        id: call.call_id.clone(),
                        status: "failed".to_string(),
                        revised_prompt: Some(args.prompt),
                        result: String::new(),
                        saved_path: None,
                    }))
                    .await;
                return Err(FunctionCallError::RespondToModel(format!(
                    "image generation returned invalid or truncated image ({reason}); please retry"
                )));
            }
        };
        call.turn_item_emitter
            .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                id: call.call_id.clone(),
                status: "completed".to_string(),
                revised_prompt: Some(args.prompt),
                result,
                saved_path: None,
            }))
            .await;
        let output_path =
            image_generation_artifact_path(&self.codex_home, &self.thread_id, &call.call_id);
        let output_dir = output_path
            .parent()
            .unwrap_or_else(|| self.codex_home.clone());
        let output_hint =
            extension_image_generation_output_hint(output_dir.display(), output_path.display());
        Ok(Box::new(GeneratedImageOutput {
            result: preview_b64,
            mime_type: preview_mime,
            output_hint,
        }))
    }
}

/// 跨协议独立生图工具（`generate_image`），使用用户在设置页选定的生图模型与提供商。
#[derive(Clone)]
pub(crate) struct ConfiguredImageGenerationTool {
    backend: ConfiguredImageBackend,
    codex_home: AbsolutePathBuf,
    thread_id: String,
}

impl ConfiguredImageGenerationTool {
    pub(crate) fn new(
        backend: ConfiguredImageBackend,
        codex_home: AbsolutePathBuf,
        thread_id: String,
    ) -> Self {
        Self {
            backend,
            codex_home,
            thread_id,
        }
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ConfiguredImageArgs {
    /// Detailed description of the image to create or edit (optional only when `task` is `"upscale"`).
    #[serde(default)]
    prompt: String,
    /// `generate` (default) for a new image, or `edit` to modify/segment an existing image.
    #[serde(default)]
    action: ImagegenAction,
    /// Optional aspect ratio: "1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "4:5", "5:4", "21:9", "1:4", "4:1", "1:8", "8:1". Omit when `task` is `"upscale"` (preserves input aspect ratio).
    #[serde(default)]
    aspect_ratio: Option<String>,
    /// Optional resolution: "1K", "2K", "4K", "8K" (Nano Banana) or "WIDTHxHEIGHT" / "auto" (GPT Image).
    #[serde(default)]
    size: Option<String>,
    /// Optional background transparency: "auto" (default), "transparent" (native RGBA PNG), or "opaque".
    #[serde(default)]
    background: Option<String>,
    /// Optional quality tier: "auto", "low", "medium", "high", "xhigh", or "max".
    #[serde(default)]
    quality: Option<String>,
    /// Optional planning/thinking effort: "low", "medium", or "high" (omit to use the model default).
    #[serde(default)]
    complexity: Option<String>,
    /// Optional local file paths or data URIs to reference, edit, segment, or upscale.
    #[serde(default)]
    reference_images: Option<Vec<String>>,
    /// Optional binary PNG mask path (or data URI) constraining edits to the masked region.
    #[serde(default)]
    mask: Option<String>,
    /// Optional specialized image task: "upscale" (composition-preserving upsampling; keeps input aspect ratio, omit `aspect_ratio`).
    #[serde(default)]
    task: Option<String>,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolCall> for ConfiguredImageGenerationTool {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(CONFIGURED_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        configured_tool_spec(&self.backend.model)
    }

    fn exposure(&self) -> ToolExposure {
        ToolExposure::Direct
    }

    async fn handle(&self, call: ToolCall) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let args: ConfiguredImageArgs = serde_json::from_str(call.function_arguments()?)
            .map_err(|err| FunctionCallError::RespondToModel(err.to_string()))?;
        let prompt = args.prompt.trim();
        let is_upscale = args
            .task
            .as_deref()
            .is_some_and(|t| t.trim().eq_ignore_ascii_case("upscale"));
        if prompt.is_empty() && !is_upscale {
            return Err(FunctionCallError::RespondToModel(
                "prompt must not be empty".to_string(),
            ));
        }

        let mask = match args.mask.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => Some(load_inline_or_local_image(raw).await?),
            None => None,
        };
        let needs_base_image = args.action == ImagegenAction::Edit || is_upscale || mask.is_some();
        let effective_action = if needs_base_image {
            ImagegenAction::Edit
        } else {
            ImagegenAction::Generate
        };
        let max_refs = if self.backend.is_google() {
            MAX_GOOGLE_REFERENCE_IMAGES
        } else {
            MAX_OPENAI_REFERENCE_IMAGES
        };
        let reference_images = resolve_reference_images(
            &effective_action,
            args.reference_images.as_deref(),
            call.conversation_history.items(),
            max_refs,
        )
        .await?;

        call.turn_item_emitter
            .emit_started(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                id: call.call_id.clone(),
                status: "in_progress".to_string(),
                revised_prompt: None,
                result: String::new(),
                saved_path: None,
            }))
            .await;

        let options = ImageGenOptions {
            aspect_ratio: args.aspect_ratio.as_deref(),
            size: args.size.as_deref(),
            background: args.background.as_deref(),
            quality: args.quality.as_deref(),
            complexity: args.complexity.as_deref(),
            task: args.task.as_deref(),
            mask: mask.as_ref(),
        };
        let generated = match self
            .backend
            .generate_or_edit(prompt, &reference_images, options)
            .await
        {
            Ok(generated) => generated,
            Err(err) => {
                call.turn_item_emitter
                    .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                        id: call.call_id.clone(),
                        status: "failed".to_string(),
                        revised_prompt: Some(prompt.to_string()),
                        result: String::new(),
                        saved_path: None,
                    }))
                    .await;
                return Err(FunctionCallError::RespondToModel(format!(
                    "image generation failed (model={}): {err}",
                    self.backend.model
                )));
            }
        };

        let (preview_b64, preview_mime) =
            match validate_and_preview_for_model(&generated.b64_json, &generated.mime_type) {
                Ok(preview) => preview,
                Err(reason) => {
                    call.turn_item_emitter
                        .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                            id: call.call_id.clone(),
                            status: "failed".to_string(),
                            revised_prompt: Some(prompt.to_string()),
                            result: String::new(),
                            saved_path: None,
                        }))
                        .await;
                    return Err(FunctionCallError::RespondToModel(format!(
                        "image generation failed (model={}): returned invalid or truncated image ({reason}); please retry",
                        self.backend.model
                    )));
                }
            };

        call.turn_item_emitter
            .emit_completed(ExtensionTurnItem::ImageGeneration(ImageGenerationItem {
                id: call.call_id.clone(),
                status: "completed".to_string(),
                revised_prompt: Some(prompt.to_string()),
                result: generated.b64_json,
                saved_path: None,
            }))
            .await;

        let output_path =
            image_generation_artifact_path(&self.codex_home, &self.thread_id, &call.call_id);
        let output_dir = output_path
            .parent()
            .unwrap_or_else(|| self.codex_home.clone());
        let output_hint =
            extension_image_generation_output_hint(output_dir.display(), output_path.display());

        Ok(Box::new(GeneratedImageOutput {
            result: preview_b64,
            mime_type: preview_mime,
            output_hint,
        }))
    }
}

async fn resolve_reference_images(
    action: &ImagegenAction,
    explicit: Option<&[String]>,
    history: &[ResponseItem],
    max_images: usize,
) -> Result<Vec<InlineImage>, FunctionCallError> {
    let mut images = Vec::new();
    if let Some(paths) = explicit {
        for raw in paths {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            images.push(load_inline_or_local_image(trimmed).await?);
            if images.len() >= max_images {
                break;
            }
        }
    }

    if *action == ImagegenAction::Edit && images.is_empty() {
        let history_urls = edit_images_with_limit(history, max_images);
        for item in history_urls {
            if let Some(inline) = InlineImage::from_data_url(&item.image_url) {
                images.push(inline);
            }
        }
        if images.is_empty() {
            return Err(FunctionCallError::RespondToModel(
                "image edit requested without any usable image in conversation history or reference_images"
                    .to_string(),
            ));
        }
    }

    Ok(images)
}

async fn load_inline_or_local_image(raw: &str) -> Result<InlineImage, FunctionCallError> {
    if let Some(inline) = InlineImage::from_data_url(raw) {
        return Ok(inline);
    }
    load_local_image(raw).await
}

async fn load_local_image(path: &str) -> Result<InlineImage, FunctionCallError> {
    let bytes = tokio::fs::read(path).await.map_err(|err| {
        FunctionCallError::RespondToModel(format!("failed to read reference image `{path}`: {err}"))
    })?;
    if bytes.is_empty() {
        return Err(FunctionCallError::RespondToModel(format!(
            "reference image `{path}` is empty"
        )));
    }
    if bytes.len() > MAX_LOCAL_IMAGE_BYTES {
        return Err(FunctionCallError::RespondToModel(format!(
            "reference image `{path}` exceeds 100 MB limit"
        )));
    }
    let mime_type = infer_mime_type(path, &bytes).to_string();
    Ok(InlineImage {
        mime_type,
        b64_data: BASE64_STANDARD.encode(&bytes),
    })
}

fn infer_mime_type(path: &str, bytes: &[u8]) -> &'static str {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return "image/png";
    }
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return "image/jpeg";
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return "image/webp";
    }
    let lower = path.to_ascii_lowercase();
    if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        "image/jpeg"
    } else if lower.ends_with(".webp") {
        "image/webp"
    } else {
        "image/png"
    }
}

#[derive(Debug, PartialEq)]
enum ImageRequest {
    Generate(ImageGenerationRequest),
    Edit(ImageEditRequest),
}

fn request_for_action(
    args: &ImagegenArgs,
    history: &[ResponseItem],
) -> Result<ImageRequest, FunctionCallError> {
    match args.action {
        ImagegenAction::Generate => Ok(ImageRequest::Generate(ImageGenerationRequest {
            prompt: args.prompt.clone(),
            background: Some(ImageBackground::Auto),
            model: IMAGE_MODEL.to_string(),
            n: None,
            quality: Some(ImageQuality::Auto),
            size: Some("auto".to_string()),
        })),
        ImagegenAction::Edit => {
            let images = edit_images_with_limit(history, MAX_EDIT_IMAGES);
            if images.is_empty() {
                return Err(FunctionCallError::RespondToModel(
                    "image edit requested without any usable image in conversation history"
                        .to_string(),
                ));
            }
            Ok(ImageRequest::Edit(ImageEditRequest {
                images,
                prompt: args.prompt.clone(),
                background: Some(ImageBackground::Auto),
                model: IMAGE_MODEL.to_string(),
                n: None,
                quality: Some(ImageQuality::Auto),
                size: Some("auto".to_string()),
            }))
        }
    }
}

fn edit_images_with_limit(history: &[ResponseItem], max_images: usize) -> Vec<ImageUrl> {
    let latest_uploaded_images = history.iter().enumerate().rev().find_map(|(index, item)| {
        let ResponseItem::Message { role, content, .. } = item else {
            return None;
        };
        if role != "user" {
            return None;
        }
        let images = content
            .iter()
            .filter_map(|item| match item {
                ContentItem::InputImage { image_url, .. } => Some(ImageUrl {
                    image_url: image_url.clone(),
                }),
                ContentItem::InputText { .. } | ContentItem::OutputText { .. } => None,
            })
            .collect::<Vec<_>>();
        (!images.is_empty()).then_some((index, images))
    });
    let (user_images, follow_up_start) = latest_uploaded_images
        .map_or_else(|| (Vec::new(), 0), |(index, images)| (images, index + 1));
    let mut generated_images = Vec::new();
    for item in &history[follow_up_start..] {
        match item {
            ResponseItem::ImageGenerationCall { result, .. } if !result.is_empty() => {
                generated_images.push(ImageUrl {
                    image_url: format!("data:image/png;base64,{result}"),
                });
            }
            ResponseItem::FunctionCallOutput { call_id, output }
                if history.iter().any(|item| {
                    matches!(
                        item,
                        ResponseItem::FunctionCall {
                            name,
                            namespace,
                            call_id: function_call_id,
                            ..
                        } if function_call_id == call_id
                            && ((name == IMAGEGEN_TOOL_NAME
                                && namespace.as_deref() == Some(IMAGE_GEN_NAMESPACE))
                                || (namespace.is_none()
                                    && matches!(
                                        name.as_str(),
                                        CONFIGURED_TOOL_NAME | "view_image"
                                    )))
                    )
                }) =>
            {
                generated_images.extend(output.content_items().into_iter().flatten().filter_map(
                    |item| match item {
                        FunctionCallOutputContentItem::InputImage { image_url, .. } => {
                            Some(ImageUrl {
                                image_url: image_url.clone(),
                            })
                        }
                        FunctionCallOutputContentItem::InputText { .. }
                        | FunctionCallOutputContentItem::EncryptedContent { .. } => None,
                    },
                ));
            }
            ResponseItem::Message { .. }
            | ResponseItem::AgentMessage { .. }
            | ResponseItem::Reasoning { .. }
            | ResponseItem::LocalShellCall { .. }
            | ResponseItem::FunctionCall { .. }
            | ResponseItem::ToolSearchCall { .. }
            | ResponseItem::FunctionCallOutput { .. }
            | ResponseItem::CustomToolCall { .. }
            | ResponseItem::CustomToolCallOutput { .. }
            | ResponseItem::ToolSearchOutput { .. }
            | ResponseItem::WebSearchCall { .. }
            | ResponseItem::ImageGenerationCall { .. }
            | ResponseItem::Compaction { .. }
            | ResponseItem::CompactionTrigger
            | ResponseItem::ContextCompaction { .. }
            | ResponseItem::Other => {}
        }
    }
    truncate_images(user_images, generated_images, max_images)
}

fn truncate_images(
    mut user_images: Vec<ImageUrl>,
    mut generated_images: Vec<ImageUrl>,
    max_images: usize,
) -> Vec<ImageUrl> {
    let mut excess = (user_images.len() + generated_images.len()).saturating_sub(max_images);
    let drop_generated = excess.min(generated_images.len().saturating_sub(1));
    generated_images.drain(..drop_generated);
    excess -= drop_generated;
    let drop_user = excess.min(user_images.len());
    user_images.drain(..drop_user);
    excess -= drop_user;
    generated_images.drain(..excess);

    user_images.extend(generated_images);
    user_images
}

fn parse_args(call: &ToolCall) -> Result<ImagegenArgs, FunctionCallError> {
    serde_json::from_str(call.function_arguments()?)
        .map_err(|err| FunctionCallError::RespondToModel(err.to_string()))
}

fn root_object_schema<T: JsonSchema>() -> Value {
    let mut schema_value = serde_json::to_value(
        SchemaSettings::draft2019_09()
            .with(|settings| settings.inline_subschemas = true)
            .into_generator()
            .into_root_schema_for::<T>(),
    )
    .unwrap_or_else(|err| panic!("imagegen schema should serialize: {err}"));
    let Value::Object(ref mut schema) = schema_value else {
        unreachable!("imagegen root schema must be an object");
    };
    let mut input_schema = Map::new();
    for key in ["properties", "required", "type", "additionalProperties"] {
        if let Some(value) = schema.remove(key) {
            input_schema.insert(key.to_string(), value);
        }
    }
    Value::Object(input_schema)
}

fn imagegen_tool_spec() -> ToolSpec {
    ToolSpec::Namespace(ResponsesApiNamespace {
        name: IMAGE_GEN_NAMESPACE.to_string(),
        description: default_namespace_description(IMAGE_GEN_NAMESPACE),
        tools: vec![ResponsesApiNamespaceTool::Function(ResponsesApiTool {
            name: IMAGEGEN_TOOL_NAME.to_string(),
            description: IMAGEGEN_DESCRIPTION.to_string(),
            strict: false,
            parameters: parse_tool_input_schema(&root_object_schema::<ImagegenArgs>())
                .unwrap_or_else(|err| panic!("imagegen input schema should parse: {err}")),
            output_schema: None,
            defer_loading: None,
        })],
    })
}

fn configured_tool_spec(model: &str) -> ToolSpec {
    let description = format!(
        "Generate, edit, segment, or upscale raster images using the user's configured image model (`{model}`).\n\
        Use `action: \"generate\"` (default) for new images and `action: \"edit\"` to modify or cut out attached, viewed, or previously generated images.\n\
        Supports native `background: \"transparent\" | \"opaque\" | \"auto\"`, `aspect_ratio`, `size` (1K/2K/4K/8K or WIDTHxHEIGHT), `quality`, `complexity` (omit for model default), `reference_images`, binary `mask`, and `task: \"upscale\"` (keeps input aspect ratio; omit `aspect_ratio`).\n\
        For 8K deliverables, drafting at 2K/4K and then running `task: \"upscale\"` to `8K` is faster and more reliable than direct 8K with high thinking.\n\
        In code mode (`exec`), pass the returned object directly to `generatedImage(result)`; never `JSON.stringify` or `.slice(...)` the result.\n\
        Full-resolution images are saved automatically and displayed inline in the chat."
    );
    ToolSpec::Function(ResponsesApiTool {
        name: CONFIGURED_TOOL_NAME.to_string(),
        description,
        strict: false,
        parameters: parse_tool_input_schema(&root_object_schema::<ConfiguredImageArgs>())
            .unwrap_or_else(|err| panic!("generate_image input schema should parse: {err}")),
        output_schema: None,
        defer_loading: None,
    })
}

struct GeneratedImageOutput {
    result: String,
    mime_type: String,
    output_hint: Option<String>,
}

impl ToolOutput for GeneratedImageOutput {
    fn success_for_logging(&self) -> bool {
        true
    }

    fn code_mode_result(&self, _payload: &ToolPayload) -> Value {
        let mut result = Map::from_iter([(
            "image_url".to_string(),
            Value::String(format!("data:{};base64,{}", self.mime_type, self.result)),
        )]);
        if let Some(output_hint) = &self.output_hint {
            result.insert(
                "output_hint".to_string(),
                Value::String(output_hint.clone()),
            );
        }
        Value::Object(result)
    }

    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        let mut content = vec![FunctionCallOutputContentItem::InputImage {
            image_url: format!("data:{};base64,{}", self.mime_type, self.result),
            detail: Some(DEFAULT_IMAGE_DETAIL),
        }];
        if let Some(output_hint) = &self.output_hint {
            content.push(FunctionCallOutputContentItem::InputText {
                text: output_hint.clone(),
            });
        }
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::ContentItems(content),
                success: Some(true),
            },
        }
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
