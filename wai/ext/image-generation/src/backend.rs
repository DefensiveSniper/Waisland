use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use http::HeaderMap;
use http::HeaderValue;
use http::StatusCode;
use serde_json::Map;
use serde_json::Value;
use wai_api::ImageEditRequest;
use wai_api::ImageGenerationRequest;
use wai_api::ImageResponse;
use wai_api::ImagesClient;
use wai_api::ReqwestTransport;
use wai_login::default_client::build_reqwest_client;
use wai_model_provider::SharedModelProvider;

use crate::ENV_API_KEY;
use crate::ENV_BASE_URL;
use crate::ENV_MODEL;
use crate::gemini;
use crate::gemini::GeminiImageError;
use crate::gemini::redact_secret;

const OPENAI_IMAGE_TIMEOUT: Duration = Duration::from_secs(600);
const MAX_RESPONSE_BYTES: usize = 256 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct ImageGenOptions<'a> {
    pub(crate) aspect_ratio: Option<&'a str>,
    pub(crate) size: Option<&'a str>,
    pub(crate) background: Option<&'a str>,
    pub(crate) quality: Option<&'a str>,
    pub(crate) complexity: Option<&'a str>,
    pub(crate) task: Option<&'a str>,
    pub(crate) mask: Option<&'a InlineImage>,
}

impl<'a> ImageGenOptions<'a> {
    pub(crate) fn normalized_background(&self) -> Option<&'static str> {
        let raw = self.background?.trim().to_ascii_lowercase();
        match raw.as_str() {
            "auto" => Some("auto"),
            "transparent" => Some("transparent"),
            "opaque" => Some("opaque"),
            _ => None,
        }
    }

    pub(crate) fn normalized_quality(&self) -> Option<&'static str> {
        let raw = self.quality?.trim().to_ascii_lowercase();
        match raw.as_str() {
            "auto" => Some("auto"),
            "low" => Some("low"),
            "medium" => Some("medium"),
            "high" => Some("high"),
            "xhigh" => Some("xhigh"),
            "max" => Some("max"),
            _ => None,
        }
    }

    pub(crate) fn normalized_complexity(&self) -> Option<&'static str> {
        let raw = self.complexity?.trim().to_ascii_lowercase();
        match raw.as_str() {
            "low" => Some("low"),
            "medium" => Some("medium"),
            "high" => Some("high"),
            _ => None,
        }
    }

    pub(crate) fn normalized_task(&self) -> Option<&'static str> {
        let raw = self.task?.trim().to_ascii_lowercase();
        match raw.as_str() {
            "upscale" => Some("upscale"),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InlineImage {
    pub(crate) mime_type: String,
    pub(crate) b64_data: String,
}

impl InlineImage {
    pub(crate) fn from_data_url(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let rest = trimmed.strip_prefix("data:")?;
        let (meta, data) = rest.split_once(',')?;
        if !meta.ends_with(";base64") || data.trim().is_empty() {
            return None;
        }
        let mime = meta.strip_suffix(";base64")?.trim();
        let mime_type = if mime.is_empty() { "image/png" } else { mime };
        Some(Self {
            mime_type: mime_type.to_string(),
            b64_data: data.trim().to_string(),
        })
    }

    pub(crate) fn to_data_url(&self) -> String {
        format!("data:{};base64,{}", self.mime_type, self.b64_data)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct GeneratedImageResult {
    pub(crate) b64_json: String,
    pub(crate) mime_type: String,
}

#[derive(Clone)]
pub(crate) struct CodexImagesBackend {
    provider: SharedModelProvider,
}

impl CodexImagesBackend {
    pub(crate) fn new(provider: SharedModelProvider) -> Self {
        Self { provider }
    }

    async fn client(&self) -> Result<ImagesClient<ReqwestTransport>, String> {
        let provider = self
            .provider
            .api_provider()
            .await
            .map_err(|err| err.to_string())?;
        let auth = self
            .provider
            .api_auth()
            .await
            .map_err(|err| err.to_string())?;
        Ok(ImagesClient::new(
            ReqwestTransport::new(build_reqwest_client()),
            provider,
            auth,
        ))
    }

    pub(crate) async fn generate(
        &self,
        request: ImageGenerationRequest,
    ) -> Result<ImageResponse, String> {
        self.client()
            .await?
            .generate(&request, HeaderMap::new())
            .await
            .map_err(|err| err.to_string())
    }

    pub(crate) async fn edit(&self, request: ImageEditRequest) -> Result<ImageResponse, String> {
        self.client()
            .await?
            .edit(&request, HeaderMap::new())
            .await
            .map_err(|err| err.to_string())
    }
}

/// 用户在设置页选定的独立生图后端：按模型族自动路由 Google (Nano Banana / Gemini)
/// 与 OpenAI 兼容 (GPT Image) 协议。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ConfiguredImageBackend {
    pub(crate) model: String,
    pub(crate) base_url: String,
    pub(crate) api_key: String,
}

impl ConfiguredImageBackend {
    #[cfg(test)]
    pub(crate) fn new(model: String, base_url: String, api_key: String) -> Self {
        Self {
            model,
            base_url,
            api_key,
        }
    }

    pub(crate) fn from_env() -> Option<Self> {
        let model = std::env::var(ENV_MODEL).ok()?;
        let base_url = std::env::var(ENV_BASE_URL).ok()?;
        let model = model.trim().to_string();
        let base_url = base_url.trim().to_string();
        if model.is_empty() || base_url.is_empty() {
            return None;
        }
        let api_key = std::env::var(ENV_API_KEY)
            .ok()
            .map(|v| v.trim().to_string())
            .unwrap_or_default();
        Some(Self {
            model,
            base_url,
            api_key,
        })
    }

    pub(crate) fn is_google(&self) -> bool {
        gemini::is_google_image_model(&self.model)
    }

    pub(crate) async fn generate_or_edit(
        &self,
        prompt: &str,
        reference_images: &[InlineImage],
        options: ImageGenOptions<'_>,
    ) -> Result<GeneratedImageResult, String> {
        if self.is_google() {
            match gemini::generate_or_edit(
                &self.base_url,
                &self.api_key,
                &self.model,
                prompt,
                reference_images,
                options,
            )
            .await
            {
                Ok(result) => return Ok(result),
                Err(GeminiImageError::EndpointUnsupported(_))
                    if !gemini::is_google_official_endpoint(&self.base_url) => {}
                Err(err) => return Err(err.into_message()),
            }
        }

        self.call_openai_images(prompt, reference_images, options)
            .await
    }

    async fn call_openai_images(
        &self,
        prompt: &str,
        reference_images: &[InlineImage],
        options: ImageGenOptions<'_>,
    ) -> Result<GeneratedImageResult, String> {
        let base = self.base_url.trim_end_matches('/');
        let resolved_size = resolve_openai_size(options.aspect_ratio, options.size);
        let quality = options.normalized_quality().unwrap_or("auto");
        let background = options.normalized_background();
        let complexity = options.normalized_complexity();
        let is_edit = !reference_images.is_empty();
        let url = if is_edit {
            format!("{base}/images/edits")
        } else {
            format!("{base}/images/generations")
        };

        let mut body = Map::new();
        body.insert("model".to_string(), Value::String(self.model.clone()));
        body.insert("prompt".to_string(), Value::String(prompt.to_string()));
        body.insert("quality".to_string(), Value::String(quality.to_string()));
        body.insert("size".to_string(), Value::String(resolved_size.clone()));
        if let Some(bg) = background {
            body.insert("background".to_string(), Value::String(bg.to_string()));
            if bg == "transparent" {
                body.insert("output_format".to_string(), Value::String("png".to_string()));
            }
        }
        if let Some(cx) = complexity {
            body.insert("complexity".to_string(), Value::String(cx.to_string()));
        }
        if is_edit {
            let images: Vec<Value> = reference_images
                .iter()
                .map(|img| serde_json::json!({ "image_url": img.to_data_url() }))
                .collect();
            body.insert("images".to_string(), Value::Array(images));
            if let Some(mask) = options.mask {
                body.insert(
                    "mask".to_string(),
                    serde_json::json!({ "image_url": mask.to_data_url() }),
                );
            }
        }

        let (status, raw) = post_openai_json(&url, &self.api_key, &Value::Object(body)).await?;
        if is_edit
            && matches!(status, StatusCode::BAD_REQUEST | StatusCode::UNSUPPORTED_MEDIA_TYPE)
            && looks_like_multipart_required(&raw)
        {
            let (mp_status, mp_raw) = post_openai_edit_multipart(
                &url,
                &self.api_key,
                &self.model,
                prompt,
                &resolved_size,
                quality,
                background,
                complexity,
                reference_images,
                options.mask,
            )
            .await?;
            if !mp_status.is_success() {
                return Err(format_openai_http_error(mp_status, &mp_raw, &self.api_key));
            }
            return parse_openai_image_response(&mp_raw, &self.api_key).await;
        }

        if !status.is_success() {
            return Err(format_openai_http_error(status, &raw, &self.api_key));
        }
        parse_openai_image_response(&raw, &self.api_key).await
    }
}

pub(crate) fn resolve_openai_size(aspect_ratio: Option<&str>, size: Option<&str>) -> String {
    let ratio = aspect_ratio.map(str::trim).filter(|r| !r.is_empty());
    if let Some(raw) = size.map(str::trim).filter(|s| !s.is_empty()) {
        let lower = raw.to_ascii_lowercase();
        if lower == "auto" || is_wxh_size(&lower) {
            return lower;
        }
        match lower.as_str() {
            "2k" => {
                return match ratio {
                    Some("16:9" | "21:9" | "4:1" | "8:1") => "2048x1152",
                    Some("9:16" | "1:4" | "1:8") => "1152x2048",
                    Some("3:2" | "4:3" | "5:4") => "2304x1536",
                    Some("2:3" | "3:4" | "4:5") => "1536x2304",
                    _ => "2048x2048",
                }
                .to_string();
            }
            "4k" | "8k" => {
                return match ratio {
                    Some("16:9" | "21:9" | "3:2" | "4:3" | "5:4" | "4:1" | "8:1") => "3840x2160",
                    Some("9:16" | "2:3" | "3:4" | "4:5" | "1:4" | "1:8") => "2160x3840",
                    _ => "2880x2880",
                }
                .to_string();
            }
            _ => {}
        }
    }
    if let Some(ratio) = ratio {
        match ratio {
            "1:1" => return "1024x1024".to_string(),
            "3:2" => return "1536x1024".to_string(),
            "2:3" => return "1024x1536".to_string(),
            "16:9" => return "1536x864".to_string(),
            "9:16" => return "864x1536".to_string(),
            "4:3" => return "1408x1056".to_string(),
            "3:4" => return "1056x1408".to_string(),
            "5:4" => return "1280x1024".to_string(),
            "4:5" => return "1024x1280".to_string(),
            "21:9" | "4:1" | "8:1" => return "1680x720".to_string(),
            "1:4" | "1:8" => return "720x1680".to_string(),
            _ => {}
        }
    }
    "auto".to_string()
}

fn is_wxh_size(value: &str) -> bool {
    let Some((w, h)) = value.split_once('x') else {
        return false;
    };
    !w.is_empty()
        && !h.is_empty()
        && w.chars().all(|c| c.is_ascii_digit())
        && h.chars().all(|c| c.is_ascii_digit())
}

fn looks_like_multipart_required(body: &str) -> bool {
    let lower = body.to_ascii_lowercase();
    lower.contains("multipart")
        || lower.contains("content-type")
        || lower.contains("boundary")
        || lower.contains("image file")
}

async fn post_openai_json(
    url: &str,
    api_key: &str,
    body: &Value,
) -> Result<(StatusCode, String), String> {
    let client = build_reqwest_client();
    let mut headers = HeaderMap::new();
    let trimmed = api_key.trim();
    if !trimmed.is_empty()
        && let Ok(val) = HeaderValue::from_str(&format!("Bearer {trimmed}"))
    {
        headers.insert(http::header::AUTHORIZATION, val);
    }

    tokio::time::timeout(OPENAI_IMAGE_TIMEOUT, async {
        let mut response = client
            .post(url)
            .headers(headers)
            .header(http::header::ACCEPT, "application/json")
            .json(body)
            .timeout(OPENAI_IMAGE_TIMEOUT)
            .send()
            .await
            .map_err(|err| {
                if err.is_timeout() {
                    format!("生图请求超时（>{}s）", OPENAI_IMAGE_TIMEOUT.as_secs())
                } else {
                    format!(
                        "生图请求失败: {}",
                        redact_secret(&err.without_url().to_string(), api_key)
                    )
                }
            })?;
        read_bounded_text(&mut response, api_key).await
    })
    .await
    .map_err(|_| format!("生图请求超时（>{}s）", OPENAI_IMAGE_TIMEOUT.as_secs()))?
}

// 兼容只接受 multipart/form-data 的 OpenAI /images/edits 网关，避免引入额外依赖。
#[allow(clippy::too_many_arguments)]
async fn post_openai_edit_multipart(
    url: &str,
    api_key: &str,
    model: &str,
    prompt: &str,
    size: &str,
    quality: &str,
    background: Option<&str>,
    complexity: Option<&str>,
    reference_images: &[InlineImage],
    mask: Option<&InlineImage>,
) -> Result<(StatusCode, String), String> {
    let boundary = "----WaiImageEditBoundary9f8a7b6c";
    let mut body = Vec::new();
    let mut push_field = |name: &str, value: &str| {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            format!("Content-Disposition: form-data; name=\"{name}\"\r\n\r\n").as_bytes(),
        );
        body.extend_from_slice(value.as_bytes());
        body.extend_from_slice(b"\r\n");
    };
    push_field("model", model);
    push_field("prompt", prompt);
    push_field("quality", quality);
    push_field("size", size);
    if let Some(bg) = background {
        push_field("background", bg);
        if bg == "transparent" {
            push_field("output_format", "png");
        }
    }
    if let Some(cx) = complexity {
        push_field("complexity", cx);
    }

    let field_name = if reference_images.len() == 1 {
        "image"
    } else {
        "image[]"
    };
    for (idx, img) in reference_images.iter().enumerate() {
        let bytes = BASE64_STANDARD
            .decode(img.b64_data.trim().as_bytes())
            .map_err(|err| format!("参考图 base64 解码失败: {err}"))?;
        let ext = match img.mime_type.as_str() {
            "image/jpeg" | "image/jpg" => "jpg",
            "image/webp" => "webp",
            _ => "png",
        };
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            format!(
                "Content-Disposition: form-data; name=\"{field_name}\"; filename=\"ref_{idx}.{ext}\"\r\nContent-Type: {}\r\n\r\n",
                img.mime_type
            )
            .as_bytes(),
        );
        body.extend_from_slice(&bytes);
        body.extend_from_slice(b"\r\n");
    }
    if let Some(mask_img) = mask {
        let bytes = BASE64_STANDARD
            .decode(mask_img.b64_data.trim().as_bytes())
            .map_err(|err| format!("掩码图 base64 解码失败: {err}"))?;
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            format!(
                "Content-Disposition: form-data; name=\"mask\"; filename=\"mask.png\"\r\nContent-Type: {}\r\n\r\n",
                mask_img.mime_type
            )
            .as_bytes(),
        );
        body.extend_from_slice(&bytes);
        body.extend_from_slice(b"\r\n");
    }
    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());

    let client = build_reqwest_client();
    let mut headers = HeaderMap::new();
    let trimmed = api_key.trim();
    if !trimmed.is_empty()
        && let Ok(val) = HeaderValue::from_str(&format!("Bearer {trimmed}"))
    {
        headers.insert(http::header::AUTHORIZATION, val);
    }

    tokio::time::timeout(OPENAI_IMAGE_TIMEOUT, async {
        let mut response = client
            .post(url)
            .headers(headers)
            .header(
                http::header::CONTENT_TYPE,
                format!("multipart/form-data; boundary={boundary}"),
            )
            .header(http::header::ACCEPT, "application/json")
            .body(body)
            .timeout(OPENAI_IMAGE_TIMEOUT)
            .send()
            .await
            .map_err(|err| {
                format!(
                    "生图编辑请求失败: {}",
                    redact_secret(&err.without_url().to_string(), api_key)
                )
            })?;
        read_bounded_text(&mut response, api_key).await
    })
    .await
    .map_err(|_| format!("生图编辑请求超时（>{}s）", OPENAI_IMAGE_TIMEOUT.as_secs()))?
}

async fn read_bounded_text(
    response: &mut reqwest::Response,
    api_key: &str,
) -> Result<(StatusCode, String), String> {
    let status = response.status();
    let mut buf = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|err| {
        format!(
            "HTTP {status} 读取响应失败: {}",
            redact_secret(&err.without_url().to_string(), api_key)
        )
    })? {
        if buf.len() + chunk.len() > MAX_RESPONSE_BYTES {
            return Err("生图响应超出大小上限".to_string());
        }
        buf.extend_from_slice(&chunk);
    }
    Ok((status, String::from_utf8_lossy(&buf).into_owned()))
}

async fn parse_openai_image_response(
    raw: &str,
    api_key: &str,
) -> Result<GeneratedImageResult, String> {
    let value: Value =
        serde_json::from_str(raw).map_err(|err| format!("解析生图响应失败: {err}"))?;
    let first = value
        .get("data")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
        .ok_or_else(|| "生图接口未返回 data 图片数据".to_string())?;

    if let Some(b64) = first
        .get("b64_json")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        return Ok(GeneratedImageResult {
            b64_json: b64.to_string(),
            mime_type: "image/png".to_string(),
        });
    }

    if let Some(image_url) = first
        .get("url")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        if let Some(inline) = InlineImage::from_data_url(image_url) {
            return Ok(GeneratedImageResult {
                b64_json: inline.b64_data,
                mime_type: inline.mime_type,
            });
        }
        let client = build_reqwest_client();
        let mut resp = client
            .get(image_url)
            .timeout(Duration::from_secs(60))
            .send()
            .await
            .map_err(|err| {
                format!(
                    "下载返回图片失败: {}",
                    redact_secret(&err.without_url().to_string(), api_key)
                )
            })?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("下载返回图片失败: HTTP {status}"));
        }
        let mime_type = resp
            .headers()
            .get(http::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .map(str::trim)
            .filter(|s| s.starts_with("image/"))
            .unwrap_or("image/png")
            .to_string();
        let mut buf = Vec::new();
        while let Some(chunk) = resp
            .chunk()
            .await
            .map_err(|err| format!("读取下载图片失败: {err}"))?
        {
            if buf.len() + chunk.len() > MAX_RESPONSE_BYTES {
                return Err("下载图片超出大小上限".to_string());
            }
            buf.extend_from_slice(&chunk);
        }
        return Ok(GeneratedImageResult {
            b64_json: BASE64_STANDARD.encode(&buf),
            mime_type,
        });
    }

    Err("生图接口返回的数据不含 b64_json 或 url".to_string())
}

fn format_openai_http_error(status: StatusCode, body: &str, api_key: &str) -> String {
    let detail = serde_json::from_str::<Value>(body)
        .ok()
        .and_then(|v| {
            v.get("error")
                .and_then(|e| e.get("message").and_then(Value::as_str).or_else(|| e.as_str()))
                .or_else(|| v.get("message").and_then(Value::as_str))
                .map(str::to_string)
        })
        .unwrap_or_else(|| body.trim().chars().take(240).collect());
    let safe = redact_secret(&detail, api_key);
    if safe.is_empty() {
        format!("HTTP {status}")
    } else {
        format!("HTTP {status}: {safe}")
    }
}
