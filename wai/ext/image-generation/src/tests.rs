use wai_api::ImageBackground;
use wai_api::ImageEditRequest;
use wai_api::ImageQuality;
use wai_api::ImageUrl;
use wai_core::context::extension_image_generation_output_hint;
use wai_extension_api::ToolOutput;
use wai_extension_api::ToolPayload;
use wai_protocol::models::ContentItem;
use wai_protocol::models::DEFAULT_IMAGE_DETAIL;
use wai_protocol::models::FunctionCallOutputBody;
use wai_protocol::models::FunctionCallOutputContentItem;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_protocol::models::ResponseInputItem;
use wai_protocol::models::ResponseItem;
use pretty_assertions::assert_eq;

use super::GeneratedImageOutput;
use super::ImageRequest;
use super::ImagegenAction;
use super::ImagegenArgs;
use super::request_for_action;
use crate::IMAGE_GEN_NAMESPACE;
use crate::IMAGEGEN_TOOL_NAME;

const RESULT: &str = "cG5n";

#[test]
fn generated_output_returns_image_input_and_output_hint() {
    let output_hint =
        extension_image_generation_output_hint("/tmp", "/tmp/call-1.png").expect("hint should fit");
    let output = GeneratedImageOutput {
        result: RESULT.to_string(),
        mime_type: "image/png".to_string(),
        output_hint: Some(output_hint.clone()),
    };

    let ResponseInputItem::FunctionCallOutput {
        output: response_output,
        ..
    } = output.to_response_item("call-1", &function_payload())
    else {
        panic!("imagegen should return function tool output");
    };
    let FunctionCallOutputBody::ContentItems(content_items) = response_output.body else {
        panic!("imagegen output should contain generated image bytes");
    };
    assert_eq!(
        content_items,
        vec![
            FunctionCallOutputContentItem::InputImage {
                image_url: format!("data:image/png;base64,{RESULT}"),
                detail: Some(DEFAULT_IMAGE_DETAIL),
            },
            FunctionCallOutputContentItem::InputText { text: output_hint },
        ]
    );
}

#[test]
fn generated_output_returns_generated_image_helper_input_in_code_mode() {
    let output = GeneratedImageOutput {
        result: RESULT.to_string(),
        mime_type: "image/png".to_string(),
        output_hint: Some("generated image save hint".to_string()),
    };

    assert_eq!(
        output.code_mode_result(&function_payload()),
        serde_json::json!({
            "image_url": format!("data:image/png;base64,{RESULT}"),
            "output_hint": "generated image save hint",
        })
    );
}

#[test]
fn generated_output_omits_oversized_output_hint() {
    let long_path = "x".repeat(1024);
    let output = GeneratedImageOutput {
        result: RESULT.to_string(),
        mime_type: "image/png".to_string(),
        output_hint: extension_image_generation_output_hint("/tmp", long_path),
    };

    let ResponseInputItem::FunctionCallOutput {
        output: response_output,
        ..
    } = output.to_response_item("call-1", &function_payload())
    else {
        panic!("imagegen should return function tool output");
    };
    let FunctionCallOutputBody::ContentItems(content_items) = response_output.body else {
        panic!("imagegen output should contain generated image bytes");
    };
    assert_eq!(
        content_items,
        vec![FunctionCallOutputContentItem::InputImage {
            image_url: format!("data:image/png;base64,{RESULT}"),
            detail: Some(DEFAULT_IMAGE_DETAIL),
        }]
    );
}

#[test]
fn edit_matches_context_selector_for_generated_images_after_latest_user_anchor() {
    let history = vec![
        generated_item("g1"),
        generated_item("g2"),
        generated_item("g3"),
        ResponseItem::Message {
            id: None,
            role: "user".to_string(),
            content: vec![
                ContentItem::InputImage {
                    image_url: "data:image/png;base64,u1".to_string(),
                    detail: None,
                },
                ContentItem::InputImage {
                    image_url: "data:image/png;base64,u2".to_string(),
                    detail: None,
                },
            ],
            phase: None,
        },
        generated_item("g4"),
        generated_item("g5"),
        generated_item("g6"),
        generated_item("g7"),
    ];

    assert_eq!(
        edit_request("change the lighting", &history),
        expected_edit_request(
            "change the lighting",
            &[
                "data:image/png;base64,u1",
                "data:image/png;base64,u2",
                "data:image/png;base64,g5",
                "data:image/png;base64,g6",
                "data:image/png;base64,g7",
            ]
        )
    );
}

#[test]
fn edit_preserves_a_generated_image_when_user_anchor_fills_the_limit() {
    let history = vec![
        ResponseItem::Message {
            id: None,
            role: "user".to_string(),
            content: ["a", "b", "c", "d", "e"]
                .into_iter()
                .map(|image| ContentItem::InputImage {
                    image_url: format!("data:image/png;base64,{image}"),
                    detail: None,
                })
                .collect(),
            phase: None,
        },
        generated_item("generated"),
    ];

    assert_eq!(
        edit_request("edit the last generated image", &history),
        expected_edit_request(
            "edit the last generated image",
            &[
                "data:image/png;base64,b",
                "data:image/png;base64,c",
                "data:image/png;base64,d",
                "data:image/png;base64,e",
                "data:image/png;base64,generated",
            ]
        )
    );
}

#[test]
fn edit_uses_latest_user_upload_before_a_text_only_follow_up() {
    let history = vec![
        ResponseItem::Message {
            id: None,
            role: "user".to_string(),
            content: vec![ContentItem::InputImage {
                image_url: "data:image/png;base64,user".to_string(),
                detail: None,
            }],
            phase: None,
        },
        ResponseItem::Message {
            id: None,
            role: "user".to_string(),
            content: vec![ContentItem::InputText {
                text: "edit this image".to_string(),
            }],
            phase: None,
        },
    ];

    assert_eq!(
        edit_request("change the lighting", &history),
        expected_edit_request("change the lighting", &["data:image/png;base64,user"])
    );
}

#[test]
fn edit_reuses_images_from_prior_standalone_imagegen_calls() {
    let history = vec![
        ResponseItem::FunctionCall {
            id: None,
            name: IMAGEGEN_TOOL_NAME.to_string(),
            namespace: Some(IMAGE_GEN_NAMESPACE.to_string()),
            arguments: "{}".to_string(),
            call_id: "imagegen-1".to_string(),
        },
        generated_function_output("imagegen-1", "standalone"),
    ];

    assert_eq!(
        edit_request("change the lighting", &history),
        expected_edit_request("change the lighting", &["data:image/png;base64,standalone"])
    );
}

#[test]
fn edit_keeps_newest_standalone_generated_images_when_over_limit() {
    let history = (1..=6)
        .flat_map(|index| {
            let call_id = format!("imagegen-{index}");
            vec![
                ResponseItem::FunctionCall {
                    id: None,
                    name: IMAGEGEN_TOOL_NAME.to_string(),
                    namespace: Some(IMAGE_GEN_NAMESPACE.to_string()),
                    arguments: "{}".to_string(),
                    call_id: call_id.clone(),
                },
                generated_function_output(&call_id, &index.to_string()),
            ]
        })
        .collect::<Vec<_>>();

    assert_eq!(
        edit_request("change the lighting", &history),
        expected_edit_request(
            "change the lighting",
            &[
                "data:image/png;base64,2",
                "data:image/png;base64,3",
                "data:image/png;base64,4",
                "data:image/png;base64,5",
                "data:image/png;base64,6",
            ]
        )
    );
}

#[test]
fn edit_without_image_history_returns_tool_error() {
    let error = request_for_action(&args(ImagegenAction::Edit, "change the lighting"), &[])
        .expect_err("edit should require image context");

    assert_eq!(
        error.to_string(),
        "image edit requested without any usable image in conversation history"
    );
}

fn args(action: ImagegenAction, prompt: &str) -> ImagegenArgs {
    ImagegenArgs {
        prompt: prompt.to_string(),
        action,
    }
}

fn edit_request(prompt: &str, history: &[ResponseItem]) -> ImageEditRequest {
    let ImageRequest::Edit(request) =
        request_for_action(&args(ImagegenAction::Edit, prompt), history)
            .expect("edit request should build")
    else {
        panic!("expected edit request");
    };
    request
}

fn expected_edit_request(prompt: &str, images: &[&str]) -> ImageEditRequest {
    ImageEditRequest {
        images: images
            .iter()
            .map(|image_url| ImageUrl {
                image_url: (*image_url).to_string(),
            })
            .collect(),
        prompt: prompt.to_string(),
        background: Some(ImageBackground::Auto),
        model: "gpt-image-2".to_string(),
        n: None,
        quality: Some(ImageQuality::Auto),
        size: Some("auto".to_string()),
    }
}

fn generated_item(result: &str) -> ResponseItem {
    ResponseItem::ImageGenerationCall {
        id: format!("id-{result}"),
        status: "completed".to_string(),
        revised_prompt: None,
        result: result.to_string(),
    }
}

fn generated_function_output(call_id: &str, result: &str) -> ResponseItem {
    ResponseItem::FunctionCallOutput {
        call_id: call_id.to_string(),
        output: FunctionCallOutputPayload {
            body: FunctionCallOutputBody::ContentItems(vec![
                FunctionCallOutputContentItem::InputImage {
                    image_url: format!("data:image/png;base64,{result}"),
                    detail: Some(DEFAULT_IMAGE_DETAIL),
                },
                FunctionCallOutputContentItem::InputText {
                    text: "generated image save hint".to_string(),
                },
            ]),
            success: Some(true),
        },
    }
}

fn function_payload() -> ToolPayload {
    ToolPayload::Function {
        arguments: "{}".to_string(),
    }
}

#[test]
fn google_url_normalization_handles_openai_and_interactions_paths() {
    assert_eq!(
        crate::gemini::interactions_url("https://generativelanguage.googleapis.com/v1beta/openai")
            .unwrap(),
        "https://generativelanguage.googleapis.com/v1beta/interactions"
    );
    assert_eq!(
        crate::gemini::interactions_url(
            "https://generativelanguage.googleapis.com/v1beta/interactions/"
        )
        .unwrap(),
        "https://generativelanguage.googleapis.com/v1beta/interactions"
    );
    assert_eq!(
        crate::gemini::generate_content_url("https://cpa.example/v1", "gemini-nano-banana-2.1")
            .unwrap(),
        "https://cpa.example/v1beta/models/gemini-nano-banana-2.1:generateContent"
    );
    assert_eq!(
        crate::gemini::generate_content_url(
            "https://generativelanguage.googleapis.com/v1beta/openai",
            "models/gemini-3.1-flash-image"
        )
        .unwrap(),
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent"
    );
}

#[test]
fn parses_google_interactions_and_generate_content_responses() {
    let interactions_json = serde_json::json!({
        "id": "int_1",
        "steps": [
            {
                "type": "model_output",
                "content": [
                    { "type": "text", "text": "Here is your image." },
                    { "type": "image", "mime_type": "image/png", "data": "QUJD" }
                ]
            }
        ]
    })
    .to_string();
    let parsed = crate::gemini::parse_interactions_response(&interactions_json).unwrap();
    assert_eq!(parsed.b64_json, "QUJD");
    assert_eq!(parsed.mime_type, "image/png");

    let gc_json = serde_json::json!({
        "candidates": [{
            "content": {
                "parts": [
                    { "thought": true, "inlineData": { "mimeType": "image/png", "data": "VEhPVUdIVA==" } },
                    { "inlineData": { "mimeType": "image/jpeg", "data": "Rk9P" } }
                ]
            }
        }]
    })
    .to_string();
    let parsed_gc = crate::gemini::parse_generate_content_response(&gc_json).unwrap();
    assert_eq!(parsed_gc.b64_json, "Rk9P");
    assert_eq!(parsed_gc.mime_type, "image/jpeg");
}

#[test]
fn openai_size_mapping_respects_explicit_size_and_aspect_ratio() {
    assert_eq!(
        crate::backend::resolve_openai_size(Some("16:9"), None),
        "1536x864"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("9:16"), None),
        "864x1536"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("3:2"), None),
        "1536x1024"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("1:1"), None),
        "1024x1024"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("16:9"), Some("2048x1024")),
        "2048x1024"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("16:9"), Some("2K")),
        "2048x1152"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(Some("16:9"), Some("4K")),
        "3840x2160"
    );
    assert_eq!(
        crate::backend::resolve_openai_size(None, Some("2K")),
        "2048x2048"
    );
}

#[test]
fn google_interactions_body_supports_transparent_8k_upscale_and_hard_mask() {
    let base = crate::backend::InlineImage {
        mime_type: "image/png".to_string(),
        b64_data: "QkFTRQ==".to_string(),
    };
    let mask = crate::backend::InlineImage {
        mime_type: "image/png".to_string(),
        b64_data: "TUFTSw==".to_string(),
    };

    let body = crate::gemini::build_interactions_body(
        "gemini-nano-banana-3",
        "replace mug",
        std::slice::from_ref(&base),
        crate::backend::ImageGenOptions {
            aspect_ratio: Some("3:4"),
            size: Some("8K"),
            background: Some("transparent"),
            quality: None,
            complexity: Some("high"),
            task: None,
            mask: Some(&mask),
        },
    );
    assert_eq!(body["response_format"]["background"], "transparent");
    assert_eq!(body["response_format"]["image_size"], "8K");
    assert_eq!(body["response_format"]["aspect_ratio"], "3:4");
    assert_eq!(body["generation_config"]["thinking_level"], "high");
    assert_eq!(
        body["input"][0]["annotations"][0]["reference_type"],
        "base_image"
    );
    assert_eq!(
        body["input"][1]["annotations"][0]["reference_type"],
        "mask"
    );
    assert_eq!(body["input"][2]["text"], "replace mug");

    // 纯图像直接超分（无文本提示）：即使误传 aspect_ratio / complexity 也自动剥离。
    let upscale = crate::gemini::build_interactions_body(
        "gemini-nano-banana-3",
        "",
        std::slice::from_ref(&base),
        crate::backend::ImageGenOptions {
            aspect_ratio: Some("21:9"),
            size: Some("8K"),
            complexity: Some("high"),
            task: Some("upscale"),
            ..Default::default()
        },
    );
    assert_eq!(upscale["generation_config"]["image_config"]["task"], "upscale");
    assert_eq!(upscale["response_format"]["image_size"], "8K");
    assert!(upscale["response_format"].get("aspect_ratio").is_none());
    assert!(upscale["generation_config"].get("thinking_level").is_none());
    assert_eq!(upscale["input"].as_array().unwrap().len(), 1);
}

#[test]
fn google_thinking_level_maps_low_to_minimal_decouples_quality_and_guards_flash() {
    let low_body = crate::gemini::build_interactions_body(
        "gemini-nano-banana-3",
        "ocean",
        &[],
        crate::backend::ImageGenOptions {
            complexity: Some("low"),
            ..Default::default()
        },
    );
    assert_eq!(low_body["generation_config"]["thinking_level"], "minimal");

    // 省略 complexity 时不因 quality=high 强行注入 thinking_level。
    let default_body = crate::gemini::build_interactions_body(
        "gemini-nano-banana-3",
        "ocean",
        &[],
        crate::backend::ImageGenOptions {
            quality: Some("high"),
            ..Default::default()
        },
    );
    assert!(default_body.get("generation_config").is_none());

    // flash-image 系列仅支持 minimal / high，传 medium 时省略走默认档。
    let flash_medium = crate::gemini::build_interactions_body(
        "gemini-3.1-flash-image",
        "ocean",
        &[],
        crate::backend::ImageGenOptions {
            complexity: Some("medium"),
            ..Default::default()
        },
    );
    assert!(flash_medium.get("generation_config").is_none());

    let flash_low = crate::gemini::build_interactions_body(
        "gemini-3.1-flash-image",
        "ocean",
        &[],
        crate::backend::ImageGenOptions {
            complexity: Some("low"),
            ..Default::default()
        },
    );
    assert_eq!(flash_low["generation_config"]["thinking_level"], "minimal");
}

#[test]
fn configured_tool_edit_reuses_view_image_and_generate_image_history() {
    let history = vec![
        ResponseItem::FunctionCall {
            id: None,
            name: "view_image".to_string(),
            namespace: None,
            arguments: "{}".to_string(),
            call_id: "view-1".to_string(),
        },
        generated_function_output("view-1", "viewed"),
        ResponseItem::FunctionCall {
            id: None,
            name: crate::CONFIGURED_TOOL_NAME.to_string(),
            namespace: None,
            arguments: "{}".to_string(),
            call_id: "gen-1".to_string(),
        },
        generated_function_output("gen-1", "generated"),
    ];
    let urls = super::edit_images_with_limit(&history, 14);
    assert_eq!(
        urls,
        vec![
            ImageUrl {
                image_url: "data:image/png;base64,viewed".to_string()
            },
            ImageUrl {
                image_url: "data:image/png;base64,generated".to_string()
            }
        ]
    );
}

#[tokio::test]
async fn configured_backend_routes_google_gateway_to_generate_content_and_openai_to_images() {
    use wiremock::Mock;
    use wiremock::MockServer;
    use wiremock::ResponseTemplate;
    use wiremock::matchers::header;
    use wiremock::matchers::method;
    use wiremock::matchers::path;

    let server = MockServer::start().await;

    Mock::given(method("POST"))
        .and(path("/v1beta/models/gemini-nano-banana-3:generateContent"))
        .and(header("x-goog-api-key", "test-key"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "candidates": [{
                "content": {
                    "parts": [{ "inlineData": { "mimeType": "image/png", "data": "R09PR0xF" } }]
                }
            }]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let google_backend = crate::backend::ConfiguredImageBackend::new(
        "gemini-nano-banana-3".to_string(),
        format!("{}/v1", server.uri()),
        "test-key".to_string(),
    );
    let google_res = google_backend
        .generate_or_edit(
            "a cute whale",
            &[],
            crate::backend::ImageGenOptions {
                aspect_ratio: Some("16:9"),
                size: Some("2K"),
                ..Default::default()
            },
        )
        .await
        .expect("google gateway generation should succeed");
    assert_eq!(google_res.b64_json, "R09PR0xF");

    Mock::given(method("POST"))
        .and(path("/v1/images/generations"))
        .and(header("authorization", "Bearer openai-key"))
        .and(wiremock::matchers::body_partial_json(serde_json::json!({
            "model": "gpt-image-2.6-sunburst",
            "background": "transparent",
            "output_format": "png",
            "quality": "xhigh",
            "complexity": "high"
        })))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "created": 1,
            "data": [{ "b64_json": "T1BFTkFJ" }]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let openai_backend = crate::backend::ConfiguredImageBackend::new(
        "gpt-image-2.6-sunburst".to_string(),
        format!("{}/v1", server.uri()),
        "openai-key".to_string(),
    );
    let openai_res = openai_backend
        .generate_or_edit(
            "a cute whale",
            &[],
            crate::backend::ImageGenOptions {
                aspect_ratio: Some("1:1"),
                background: Some("transparent"),
                quality: Some("xhigh"),
                complexity: Some("high"),
                ..Default::default()
            },
        )
        .await
        .expect("openai generation should succeed");
    assert_eq!(openai_res.b64_json, "T1BFTkFJ");
}

#[tokio::test]
async fn configured_google_gateway_falls_back_to_openai_images_when_v1beta_404() {
    use wiremock::Mock;
    use wiremock::MockServer;
    use wiremock::ResponseTemplate;
    use wiremock::matchers::method;
    use wiremock::matchers::path;

    let server = MockServer::start().await;

    Mock::given(method("POST"))
        .and(path("/v1beta/models/gemini-3.1-flash-image:generateContent"))
        .respond_with(ResponseTemplate::new(404).set_body_string("not found"))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/images/generations"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "created": 1,
            "data": [{ "b64_json": "RkFMTEJBQ0s=" }]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let backend = crate::backend::ConfiguredImageBackend::new(
        "gemini-3.1-flash-image".to_string(),
        format!("{}/v1", server.uri()),
        "gw-key".to_string(),
    );
    let res = backend
        .generate_or_edit("fallback test", &[], crate::backend::ImageGenOptions::default())
        .await
        .expect("should fall back to /v1/images/generations");
    assert_eq!(res.b64_json, "RkFMTEJBQ0s=");
}

#[test]
fn configured_tool_spec_documents_code_mode_generated_image_helper() {
    let super::ToolSpec::Function(spec) = super::configured_tool_spec("gemini-nano-banana-3")
    else {
        panic!("expected plain function spec");
    };
    assert!(spec.description.contains("generatedImage(result)"));
    assert!(spec.description.contains("never `JSON.stringify`"));
    assert!(spec.description.contains("background: \"transparent\""));
}

#[test]
fn validate_and_preview_rejects_corrupt_payload_and_compresses_large_png() {
    use base64::Engine as _;

    assert!(super::validate_and_preview_for_model("synthetic-test-data", "image/png").is_err());

    // 构造 2000x1200 的复杂 PNG（远超 1568px），应校验通过并压缩为 JPEG 75% 预览图。
    let mut img = image::RgbImage::new(2000, 1200);
    for (x, y, px) in img.enumerate_pixels_mut() {
        *px = image::Rgb([
            ((x * 19) ^ (y * 37)) as u8,
            ((x + y) * 13) as u8,
            (y * 23) as u8,
        ]);
    }
    let mut png_bytes = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(img)
        .write_to(&mut png_bytes, image::ImageFormat::Png)
        .expect("encode png");
    let png_bytes = png_bytes.into_inner();

    // 截断尾部 IEND 块的残图必须被拦截。
    let truncated_b64 = super::BASE64_STANDARD.encode(&png_bytes[..png_bytes.len() - 16]);
    assert!(super::validate_and_preview_for_model(&truncated_b64, "image/png").is_err());

    let raw_b64 = super::BASE64_STANDARD.encode(&png_bytes);
    let (preview_b64, preview_mime) = super::validate_and_preview_for_model(&raw_b64, "image/png")
        .expect("valid large png should pass and compress");
    assert_eq!(preview_mime, "image/jpeg");
    let decoded = super::BASE64_STANDARD
        .decode(&preview_b64)
        .expect("valid b64");
    assert!(decoded.len() < png_bytes.len());
    assert!(
        wai_utils_image::validate_image_data_url(&format!(
            "data:{preview_mime};base64,{preview_b64}"
        ))
        .is_ok()
    );
}
