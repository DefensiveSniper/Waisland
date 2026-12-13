//! Google Nano Banana / Gemini Image 后端：官方端点优先 Interactions API，
//! 第三方网关或不支持 Interactions 时走原生 `v1beta/models/{model}:generateContent`。

use std::time::Duration;

use http::HeaderMap;
use http::HeaderValue;
use http::StatusCode;
use serde_json::Map;
use serde_json::Value;
use url::Url;
use wai_login::default_client::build_reqwest_client;

use crate::backend::GeneratedImageResult;
use crate::backend::ImageGenOptions;
use crate::backend::InlineImage;

const IMAGE_REQUEST_TIMEOUT: Duration = Duration::from_secs(600);
const MAX_RESPONSE_BYTES: usize = 256 * 1024 * 1024;
const INTERACTIONS_API_REVISION: &str = "2026-05-20";
const GOOGLE_OFFICIAL_HOST: &str = "generativelanguage.googleapis.com";

pub(crate) enum GeminiImageError {
    EndpointUnsupported(String),
    Other(String),
}

impl GeminiImageError {
    pub(crate) fn into_message(self) -> String {
        match self {
            Self::EndpointUnsupported(msg) | Self::Other(msg) => msg,
        }
    }
}

pub(crate) fn is_google_image_model(model: &str) -> bool {
    let lower = model.to_ascii_lowercase();
    lower.contains("nano-banana") || lower.contains("gemini") || lower.contains("imagen")
}

pub(crate) fn is_google_official_endpoint(base_url: &str) -> bool {
    Url::parse(base_url.trim())
        .ok()
        .and_then(|u| u.host_str().map(|h| h.eq_ignore_ascii_case(GOOGLE_OFFICIAL_HOST)))
        .unwrap_or(false)
}

pub(crate) async fn generate_or_edit(
    base_url: &str,
    api_key: &str,
    model: &str,
    prompt: &str,
    reference_images: &[InlineImage],
    options: ImageGenOptions<'_>,
) -> Result<GeneratedImageResult, GeminiImageError> {
    let official = is_google_official_endpoint(base_url);
    let prefers_interactions = official
        || base_url
            .trim()
            .to_ascii_lowercase()
            .contains("/interactions");

    if prefers_interactions {
        match call_interactions(
            base_url,
            api_key,
            model,
            prompt,
            reference_images,
            options,
            official,
        )
        .await
        {
            Ok(result) => return Ok(result),
            Err(GeminiImageError::EndpointUnsupported(_)) => {}
            Err(err) => return Err(err),
        }
    }

    call_generate_content(
        base_url,
        api_key,
        model,
        prompt,
        reference_images,
        options,
        official,
    )
    .await
}

async fn call_interactions(
    base_url: &str,
    api_key: &str,
    model: &str,
    prompt: &str,
    reference_images: &[InlineImage],
    options: ImageGenOptions<'_>,
    official: bool,
) -> Result<GeneratedImageResult, GeminiImageError> {
    let url = interactions_url(base_url).map_err(GeminiImageError::Other)?;
    let clean_model = normalize_gemini_model_id(model).map_err(GeminiImageError::Other)?;
    let body = build_interactions_body(&clean_model, prompt, reference_images, options);
    let mut headers = google_headers(api_key, official);
    headers.insert(
        "Api-Revision",
        HeaderValue::from_static(INTERACTIONS_API_REVISION),
    );

    let (status, raw) = post_json(&url, headers, &body, api_key).await?;
    if matches!(
        status,
        StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED | StatusCode::NOT_IMPLEMENTED
    ) {
        return Err(GeminiImageError::EndpointUnsupported(format_http_error(
            status, &raw, api_key,
        )));
    }
    if !status.is_success() {
        return Err(GeminiImageError::Other(format_http_error(
            status, &raw, api_key,
        )));
    }

    parse_interactions_response(&raw).map_err(GeminiImageError::Other)
}

async fn call_generate_content(
    base_url: &str,
    api_key: &str,
    model: &str,
    prompt: &str,
    reference_images: &[InlineImage],
    options: ImageGenOptions<'_>,
    official: bool,
) -> Result<GeneratedImageResult, GeminiImageError> {
    let url = generate_content_url(base_url, model).map_err(GeminiImageError::Other)?;
    let body = build_generate_content_body(prompt, reference_images, options);
    let headers = google_headers(api_key, official);

    let (status, raw) = post_json(&url, headers, &body, api_key).await?;
    if matches!(
        status,
        StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED | StatusCode::NOT_IMPLEMENTED
    ) {
        return Err(GeminiImageError::EndpointUnsupported(format_http_error(
            status, &raw, api_key,
        )));
    }
    if !status.is_success() {
        return Err(GeminiImageError::Other(format_http_error(
            status, &raw, api_key,
        )));
    }

    parse_generate_content_response(&raw).map_err(GeminiImageError::Other)
}

async fn post_json(
    url: &str,
    headers: HeaderMap,
    body: &Value,
    api_key: &str,
) -> Result<(StatusCode, String), GeminiImageError> {
    let client = build_reqwest_client();
    let outcome = tokio::time::timeout(IMAGE_REQUEST_TIMEOUT, async {
        let mut response = client
            .post(url)
            .headers(headers)
            .header(http::header::ACCEPT, "application/json")
            .json(body)
            .timeout(IMAGE_REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|err| {
                if err.is_timeout() {
                    format!("Google 生图请求超时（>{}s）", IMAGE_REQUEST_TIMEOUT.as_secs())
                } else {
                    format!(
                        "Google 生图请求失败: {}",
                        redact_secret(&err.without_url().to_string(), api_key)
                    )
                }
            })?;
        let status = response.status();
        let mut buf = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|err| {
            format!(
                "HTTP {status} 读取响应失败: {}",
                redact_secret(&err.without_url().to_string(), api_key)
            )
        })? {
            if buf.len() + chunk.len() > MAX_RESPONSE_BYTES {
                return Err("Google 生图响应超出大小上限".to_string());
            }
            buf.extend_from_slice(&chunk);
        }
        Ok((status, String::from_utf8_lossy(&buf).into_owned()))
    })
    .await
    .map_err(|_| {
        GeminiImageError::Other(format!(
            "Google 生图请求超时（>{}s）",
            IMAGE_REQUEST_TIMEOUT.as_secs()
        ))
    })?
    .map_err(GeminiImageError::Other)?;

    Ok(outcome)
}

// 官方 Google 端点带 Bearer 非 OAuth 令牌会 401，只发 x-goog-api-key；第三方网关双发兼容。
fn google_headers(api_key: &str, official: bool) -> HeaderMap {
    let mut headers = HeaderMap::new();
    let trimmed = api_key.trim();
    if trimmed.is_empty() {
        return headers;
    }
    if let Ok(value) = HeaderValue::from_str(trimmed) {
        headers.insert("x-goog-api-key", value);
    }
    if !official && let Ok(bearer) = HeaderValue::from_str(&format!("Bearer {trimmed}")) {
        headers.insert(http::header::AUTHORIZATION, bearer);
    }
    headers
}

pub(crate) fn interactions_url(base_url: &str) -> Result<String, String> {
    let mut url =
        Url::parse(base_url.trim()).map_err(|err| format!("无效的 base_url `{base_url}`: {err}"))?;
    let versioned_base = normalize_v1beta_base_path(url.path());
    url.set_path(&format!("{versioned_base}/interactions"));
    url.set_query(None);
    Ok(url.to_string())
}

pub(crate) fn generate_content_url(base_url: &str, model: &str) -> Result<String, String> {
    let clean_model = normalize_gemini_model_id(model)?;
    let mut url =
        Url::parse(base_url.trim()).map_err(|err| format!("无效的 base_url `{base_url}`: {err}"))?;
    let versioned_base = normalize_v1beta_base_path(url.path());
    url.set_path(&format!(
        "{versioned_base}/models/{clean_model}:generateContent"
    ));
    url.set_query(None);
    Ok(url.to_string())
}

fn normalize_v1beta_base_path(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    let stripped = trimmed
        .strip_suffix("/interactions")
        .or_else(|| trimmed.strip_suffix("/openai"))
        .unwrap_or(trimmed);
    if let Some(prefix) = stripped.strip_suffix("/v1") {
        format!("{prefix}/v1beta")
    } else if stripped.ends_with("/v1beta")
        || stripped.ends_with("/v1alpha")
        || stripped.ends_with("/publishers/google")
    {
        stripped.to_string()
    } else {
        format!("{stripped}/v1beta")
    }
}

fn normalize_gemini_model_id(model: &str) -> Result<String, String> {
    let trimmed = model.trim();
    let stripped = trimmed
        .strip_prefix("models/")
        .or_else(|| trimmed.strip_prefix("google/"))
        .unwrap_or(trimmed);
    if stripped.is_empty() || stripped.contains(['/', '?', '#']) {
        return Err(format!("无效的 Gemini 生图模型名 `{model}`"));
    }
    Ok(stripped.to_string())
}

pub(crate) fn normalize_gemini_image_size(size: Option<&str>) -> Option<&'static str> {
    let raw = size?.trim().to_ascii_uppercase();
    if raw.is_empty() || raw == "AUTO" {
        return None;
    }
    match raw.as_str() {
        "1K" | "1024X1024" | "1536X1024" | "1024X1536" => Some("1K"),
        "2K" | "2048X2048" | "2048X1152" | "1152X2048" => Some("2K"),
        "4K" | "3840X2160" | "2160X3840" | "4096X4096" => Some("4K"),
        "8K" | "8192X8192" | "7680X4320" | "4320X7680" => Some("8K"),
        _ => None,
    }
}

fn is_google_flash_image_model(model: &str) -> bool {
    let lower = model.to_ascii_lowercase();
    lower.contains("flash-image") || lower.contains("flash-lite-image")
}

// Google Interactions API 最低推理档为 minimal（无 low），且 flash-image 系列不支持 medium。
fn normalize_thinking_level(model: &str, complexity: Option<&str>) -> Option<&'static str> {
    let raw = complexity.map(str::trim).filter(|s| !s.is_empty())?;
    match raw.to_ascii_lowercase().as_str() {
        "low" | "minimal" => Some("minimal"),
        "medium" if is_google_flash_image_model(model) => None,
        "medium" => Some("medium"),
        "high" => Some("high"),
        _ => None,
    }
}

pub(crate) fn build_interactions_body(
    model: &str,
    prompt: &str,
    reference_images: &[InlineImage],
    options: ImageGenOptions<'_>,
) -> Value {
    let mut input = Vec::new();
    let has_mask = options.mask.is_some() && !reference_images.is_empty();
    let trimmed_prompt = prompt.trim();
    if !trimmed_prompt.is_empty() && !has_mask {
        input.push(serde_json::json!({
            "type": "text",
            "text": trimmed_prompt,
        }));
    }
    for (idx, img) in reference_images.iter().enumerate() {
        let mut item = serde_json::json!({
            "type": "image",
            "mime_type": img.mime_type,
            "data": img.b64_data,
        });
        if has_mask && idx == 0 {
            item["annotations"] = serde_json::json!([
                { "type": "image_metadata", "reference_type": "base_image" }
            ]);
        }
        input.push(item);
    }
    if let Some(mask) = options.mask
        && !reference_images.is_empty()
    {
        input.push(serde_json::json!({
            "type": "image",
            "mime_type": mask.mime_type,
            "data": mask.b64_data,
            "annotations": [
                { "type": "image_metadata", "reference_type": "mask" }
            ],
        }));
        if !trimmed_prompt.is_empty() {
            input.push(serde_json::json!({
                "type": "text",
                "text": trimmed_prompt,
            }));
        }
    }

    let normalized_task = options.normalized_task();
    let is_upscale = normalized_task == Some("upscale");

    let mut response_format = Map::new();
    response_format.insert("type".to_string(), Value::String("image".to_string()));
    response_format.insert(
        "mime_type".to_string(),
        Value::String("image/png".to_string()),
    );
    if let Some(bg) = options.normalized_background() {
        response_format.insert("background".to_string(), Value::String(bg.to_string()));
    }
    // upscale 强制沿用原图宽高比，携带 aspect_ratio 会被服务端拒绝。
    if !is_upscale
        && let Some(ratio) = options.aspect_ratio.map(str::trim).filter(|r| !r.is_empty())
    {
        response_format.insert("aspect_ratio".to_string(), Value::String(ratio.to_string()));
    }
    if let Some(image_size) = normalize_gemini_image_size(options.size) {
        response_format.insert(
            "image_size".to_string(),
            Value::String(image_size.to_string()),
        );
    }

    let mut generation_config = Map::new();
    if !is_upscale
        && let Some(level) = normalize_thinking_level(model, options.complexity)
    {
        generation_config.insert(
            "thinking_level".to_string(),
            Value::String(level.to_string()),
        );
    }
    if let Some(task) = normalized_task {
        generation_config.insert(
            "image_config".to_string(),
            serde_json::json!({ "task": task }),
        );
    }

    let mut body = Map::new();
    body.insert("model".to_string(), Value::String(model.to_string()));
    body.insert("input".to_string(), Value::Array(input));
    body.insert(
        "response_format".to_string(),
        Value::Object(response_format),
    );
    if !generation_config.is_empty() {
        body.insert(
            "generation_config".to_string(),
            Value::Object(generation_config),
        );
    }
    Value::Object(body)
}

pub(crate) fn build_generate_content_body(
    prompt: &str,
    reference_images: &[InlineImage],
    options: ImageGenOptions<'_>,
) -> Value {
    let mut parts = Vec::new();
    if !prompt.trim().is_empty() {
        parts.push(serde_json::json!({ "text": prompt.trim() }));
    }
    for img in reference_images {
        parts.push(serde_json::json!({
            "inline_data": {
                "mime_type": img.mime_type,
                "data": img.b64_data,
            }
        }));
    }
    if let Some(mask) = options.mask {
        parts.push(serde_json::json!({
            "inline_data": {
                "mime_type": mask.mime_type,
                "data": mask.b64_data,
            }
        }));
    }

    let mut generation_config = Map::new();
    generation_config.insert(
        "responseModalities".to_string(),
        serde_json::json!(["IMAGE", "TEXT"]),
    );

    let is_upscale = options.normalized_task() == Some("upscale");
    let mut image_config = Map::new();
    if !is_upscale
        && let Some(ratio) = options.aspect_ratio.map(str::trim).filter(|r| !r.is_empty())
    {
        image_config.insert("aspectRatio".to_string(), Value::String(ratio.to_string()));
    }
    if let Some(image_size) = normalize_gemini_image_size(options.size) {
        image_config.insert(
            "imageSize".to_string(),
            Value::String(image_size.to_string()),
        );
    }
    if !image_config.is_empty() {
        generation_config.insert("imageConfig".to_string(), Value::Object(image_config));
    }

    serde_json::json!({
        "contents": [{
            "role": "user",
            "parts": parts,
        }],
        "generationConfig": Value::Object(generation_config),
    })
}

pub(crate) fn parse_interactions_response(raw: &str) -> Result<GeneratedImageResult, String> {
    let value: Value =
        serde_json::from_str(raw).map_err(|err| format!("解析 Interactions 响应失败: {err}"))?;

    let mut found: Option<(String, String)> = None;
    let mut text_notes = Vec::new();

    if let Some(steps) = value.get("steps").and_then(Value::as_array) {
        for step in steps {
            if step.get("type").and_then(Value::as_str) != Some("model_output") {
                continue;
            }
            if let Some(content) = step.get("content").and_then(Value::as_array) {
                for block in content {
                    extract_interactions_block(block, &mut found, &mut text_notes);
                }
            }
        }
    }

    if found.is_none()
        && let Some(outputs) = value.get("outputs").and_then(Value::as_array)
    {
        for block in outputs {
            extract_interactions_block(block, &mut found, &mut text_notes);
        }
    }

    if found.is_none()
        && let Some(output_image) = value.get("output_image")
        && let Some(data) = output_image
            .get("data")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
    {
        let mime = output_image
            .get("mime_type")
            .or_else(|| output_image.get("mimeType"))
            .and_then(Value::as_str)
            .unwrap_or("image/png");
        found = Some((data.to_string(), mime.to_string()));
    }

    let Some((b64_json, mime_type)) = found else {
        let note = text_notes.join(" ").trim().to_string();
        if note.is_empty() {
            return Err("Google Interactions 未返回图片数据".to_string());
        }
        return Err(format!("Google Interactions 未返回图片数据（模型回复: {note}）"));
    };

    Ok(GeneratedImageResult {
        b64_json,
        mime_type,
    })
}

fn extract_interactions_block(
    block: &Value,
    found: &mut Option<(String, String)>,
    text_notes: &mut Vec<String>,
) {
    match block.get("type").and_then(Value::as_str) {
        Some("image") => {
            if let Some(data) = block
                .get("data")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                let mime = block
                    .get("mime_type")
                    .or_else(|| block.get("mimeType"))
                    .and_then(Value::as_str)
                    .unwrap_or("image/png");
                *found = Some((data.to_string(), mime.to_string()));
            }
        }
        Some("text") => {
            if let Some(text) = block.get("text").and_then(Value::as_str) {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    text_notes.push(trimmed.to_string());
                }
            }
        }
        _ => {}
    }
}

pub(crate) fn parse_generate_content_response(raw: &str) -> Result<GeneratedImageResult, String> {
    let value: Value =
        serde_json::from_str(raw).map_err(|err| format!("解析 Gemini 响应失败: {err}"))?;

    let mut found: Option<(String, String)> = None;
    let mut text_notes = Vec::new();

    if let Some(candidates) = value.get("candidates").and_then(Value::as_array) {
        for candidate in candidates {
            let Some(parts) = candidate
                .get("content")
                .and_then(|c| c.get("parts"))
                .and_then(Value::as_array)
            else {
                continue;
            };
            for part in parts {
                if part.get("thought").and_then(Value::as_bool) == Some(true) {
                    continue;
                }
                if let Some(inline) = part.get("inlineData").or_else(|| part.get("inline_data"))
                    && let Some(data) = inline
                        .get("data")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                {
                    let mime = inline
                        .get("mimeType")
                        .or_else(|| inline.get("mime_type"))
                        .and_then(Value::as_str)
                        .unwrap_or("image/png");
                    found = Some((data.to_string(), mime.to_string()));
                } else if let Some(text) = part.get("text").and_then(Value::as_str) {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        text_notes.push(trimmed.to_string());
                    }
                }
            }
        }
    }

    let Some((b64_json, mime_type)) = found else {
        let note = text_notes.join(" ").trim().to_string();
        if note.is_empty() {
            return Err("Gemini 未返回图片数据".to_string());
        }
        return Err(format!("Gemini 未返回图片数据（模型回复: {note}）"));
    };

    Ok(GeneratedImageResult {
        b64_json,
        mime_type,
    })
}

fn format_http_error(status: StatusCode, body: &str, api_key: &str) -> String {
    let detail = extract_error_detail(body);
    let safe_detail = redact_secret(&detail, api_key);
    if safe_detail.is_empty() {
        format!("HTTP {status}")
    } else {
        format!("HTTP {status}: {safe_detail}")
    }
}

fn extract_error_detail(body: &str) -> String {
    if let Ok(value) = serde_json::from_str::<Value>(body) {
        if let Some(msg) = value
            .get("error")
            .and_then(|e| e.get("message"))
            .and_then(Value::as_str)
        {
            return msg.trim().to_string();
        }
        if let Some(msg) = value.get("error").and_then(Value::as_str) {
            return msg.trim().to_string();
        }
        if let Some(msg) = value.get("message").and_then(Value::as_str) {
            return msg.trim().to_string();
        }
    }
    body.trim().chars().take(240).collect()
}

pub(crate) fn redact_secret(text: &str, secret: &str) -> String {
    let trimmed = secret.trim();
    if trimmed.is_empty() {
        return text.to_string();
    }
    text.replace(trimmed, "***")
}
