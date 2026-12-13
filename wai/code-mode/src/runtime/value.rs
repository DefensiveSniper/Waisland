use rquickjs::Coerced;
use rquickjs::Ctx;
use rquickjs::Error as JsError;
use rquickjs::FromJs;
use rquickjs::Object;
use rquickjs::Value;
use serde_json::Value as JsonValue;

use crate::response::DEFAULT_IMAGE_DETAIL;
use crate::response::FunctionCallOutputContentItem;
use crate::response::ImageDetail;

const IMAGE_HELPER_EXPECTS_MESSAGE: &str = "image expects a non-empty image URL string, an object with image_url and optional detail, or a raw MCP image block";
const WAI_IMAGE_DETAIL_META_KEY: &str = "codex/imageDetail";

pub(super) fn serialize_output_text<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
) -> Result<String, String> {
    if value.is_undefined()
        || value.is_null()
        || value.is_bool()
        || value.is_number()
        || value.is_big_int()
        || value.is_string()
    {
        return Ok(value_to_rust_string(ctx, &value));
    }

    match ctx.json_stringify(value.clone()) {
        Ok(Some(stringified)) => stringified
            .to_string()
            .map_err(|err| format!("failed to read JSON string: {err}")),
        Ok(None) => Ok(value_to_rust_string(ctx, &value)),
        Err(err) => Err(error_to_text(ctx, err)),
    }
}

/// 占位文案不含引号和反斜杠:替换落在 `JSON.stringify` 产物的字符串值里时,JSON 仍合法。
pub(crate) const INLINE_IMAGE_PLACEHOLDER: &str = "<image attached as a separate image item>";
/// 截断或损坏的内联图片不升级为 `InputImage`，以免上游解码失败中断整轮对话。
pub(crate) const TRUNCATED_INLINE_IMAGE_PLACEHOLDER: &str =
    "<truncated or invalid inline image omitted; pass the full object to generatedImage(result) or image(...)>";

/// 把文本里内联的 `data:image/...;base64,...` 拆出来。
///
/// 模型常写 `text(JSON.stringify(observation))`,观察里的截图 data URL 会整段变成文字:
/// 模型看不到图,还要为几万字符的 base64 付费。这里把每个完整有效的 data URL 换成占位并另发，
/// 截断或损坏的片段直接省略，避免残图进入上游上下文。
pub(super) fn split_inline_images(text: &str) -> (String, Vec<String>) {
    const PREFIX: &str = "data:image/";
    const MARKER: &str = ";base64,";
    let mut kept = String::with_capacity(text.len());
    let mut urls = Vec::new();
    let mut rest = text;
    while let Some(start) = rest.find(PREFIX) {
        let after_prefix = &rest[start + PREFIX.len()..];
        // 媒体子类型:png / jpeg / svg+xml / webp …
        let subtype_len = after_prefix
            .find(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-')))
            .unwrap_or(after_prefix.len());
        let after_subtype = &after_prefix[subtype_len..];
        let payload_len = if subtype_len > 0 && after_subtype.starts_with(MARKER) {
            let payload = &after_subtype[MARKER.len()..];
            payload
                .find(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '=')))
                .unwrap_or(payload.len())
        } else {
            0
        };
        if payload_len == 0 {
            let skip = start + PREFIX.len();
            kept.push_str(&rest[..skip]);
            rest = &rest[skip..];
            continue;
        }
        let end = start + PREFIX.len() + subtype_len + MARKER.len() + payload_len;
        let candidate = &rest[start..end];
        kept.push_str(&rest[..start]);
        if wai_utils_image::validate_image_data_url(candidate).is_ok() {
            kept.push_str(INLINE_IMAGE_PLACEHOLDER);
            urls.push(candidate.to_string());
        } else {
            kept.push_str(TRUNCATED_INLINE_IMAGE_PLACEHOLDER);
        }
        rest = &rest[end..];
    }
    kept.push_str(rest);
    (kept, urls)
}

pub(super) fn normalize_output_image<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
    detail_override: Option<String>,
) -> Result<FunctionCallOutputContentItem, JsError> {
    let result = (|| -> Result<FunctionCallOutputContentItem, String> {
        let (image_url, detail) = if value.is_string() {
            (value_to_rust_string(ctx, &value), None)
        } else if value.is_object() && !value.is_array() {
            let object = value
                .as_object()
                .ok_or_else(|| IMAGE_HELPER_EXPECTS_MESSAGE.to_string())?;
            if let Some(image) = parse_non_mcp_output_image(ctx, object)? {
                image
            } else {
                parse_mcp_output_image(ctx, value)?
            }
        } else {
            return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
        };

        if image_url.is_empty() {
            return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
        }
        let lower = image_url.to_ascii_lowercase();
        // 远程 URL 不抓取也不转发(SSRF 面);只收 base64 data: URL,与上游语义一致。
        if lower.starts_with("http://") || lower.starts_with("https://") {
            return Err(
                "image expects a base64-encoded data: URL; remote http(s) URLs are not supported"
                    .to_string(),
            );
        }
        if !lower.starts_with("data:") {
            return Err("image expects a base64-encoded data: URL".to_string());
        }
        if let Err(reason) = wai_utils_image::validate_image_data_url(&image_url) {
            return Err(format!(
                "image expects a complete valid base64 data:image/... URL ({reason}); do not slice image_url"
            ));
        }

        let detail = detail_override.or(detail);
        let detail = match detail {
            Some(detail) => {
                let normalized = detail.to_ascii_lowercase();
                Some(match normalized.as_str() {
                    "auto" => ImageDetail::Auto,
                    "low" => ImageDetail::Low,
                    "high" => ImageDetail::High,
                    "original" => ImageDetail::Original,
                    _ => {
                        return Err(
                            "image detail must be one of: auto, low, high, original".to_string()
                        );
                    }
                })
            }
            None => Some(DEFAULT_IMAGE_DETAIL),
        };

        Ok(FunctionCallOutputContentItem::InputImage { image_url, detail })
    })();

    match result {
        Ok(item) => Ok(item),
        Err(error_text) => Err(throw_type_error(ctx, &error_text)),
    }
}

fn parse_non_mcp_output_image<'js>(
    ctx: &Ctx<'js>,
    object: &Object<'js>,
) -> Result<Option<(String, Option<String>)>, String> {
    let image_url: Value<'js> = object
        .get("image_url")
        .map_err(|err| error_to_text(ctx, err))?;
    if image_url.is_undefined() {
        return Ok(None);
    }
    if !image_url.is_string() {
        return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
    }
    let detail_val: Value<'js> = object
        .get("detail")
        .map_err(|err| error_to_text(ctx, err))?;
    let detail = parse_image_detail_value(ctx, detail_val)?;
    Ok(Some((value_to_rust_string(ctx, &image_url), detail)))
}

fn parse_mcp_output_image<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
) -> Result<(String, Option<String>), String> {
    let Some(result) = js_value_to_json(ctx, value)? else {
        return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
    };
    let JsonValue::Object(result) = result else {
        return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
    };
    let Some(item_type) = result.get("type").and_then(JsonValue::as_str) else {
        return Err(IMAGE_HELPER_EXPECTS_MESSAGE.to_string());
    };
    if item_type != "image" {
        return Err(format!(
            "image only accepts MCP image blocks, got \"{item_type}\""
        ));
    }
    let data = result
        .get("data")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "image expected MCP image data".to_string())?;
    if data.is_empty() {
        return Err("image expected MCP image data".to_string());
    }

    let image_url = if data.to_ascii_lowercase().starts_with("data:") {
        data.to_string()
    } else {
        let mime_type = result
            .get("mimeType")
            .or_else(|| result.get("mime_type"))
            .and_then(JsonValue::as_str)
            .filter(|mime_type| !mime_type.is_empty())
            .unwrap_or("application/octet-stream");
        format!("data:{mime_type};base64,{data}")
    };
    let detail = result
        .get("_meta")
        .and_then(JsonValue::as_object)
        .and_then(|meta| meta.get(WAI_IMAGE_DETAIL_META_KEY))
        .and_then(JsonValue::as_str)
        .filter(|detail| matches!(*detail, "auto" | "low" | "high" | "original"))
        .map(str::to_string);
    Ok((image_url, detail))
}

fn parse_image_detail_value<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
) -> Result<Option<String>, String> {
    if value.is_string() {
        Ok(Some(value_to_rust_string(ctx, &value)))
    } else if value.is_null() || value.is_undefined() {
        Ok(None)
    } else {
        Err("image detail must be a string when provided".to_string())
    }
}

pub(super) fn js_value_to_json<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
) -> Result<Option<JsonValue>, String> {
    let stringified = match ctx.json_stringify(value) {
        Ok(Some(stringified)) => stringified,
        Ok(None) => return Ok(None),
        Err(err) => return Err(error_to_text(ctx, err)),
    };
    let text = stringified
        .to_string()
        .map_err(|err| format!("failed to read serialized JavaScript value: {err}"))?;
    serde_json::from_str(&text)
        .map(Some)
        .map_err(|err| format!("failed to serialize JavaScript value: {err}"))
}

pub(super) fn json_to_js<'js>(ctx: &Ctx<'js>, value: &JsonValue) -> Option<Value<'js>> {
    let json = serde_json::to_string(value).ok()?;
    match ctx.json_parse(json) {
        Ok(value) => Some(value),
        Err(_) => {
            if ctx.has_exception() {
                let _ = ctx.catch();
            }
            None
        }
    }
}

pub(super) fn value_to_rust_string<'js>(ctx: &Ctx<'js>, value: &Value<'js>) -> String {
    if let Some(js_str) = value.as_string() {
        return js_str.to_string().unwrap_or_default();
    }
    match <Coerced<String> as FromJs>::from_js(ctx, value.clone()) {
        Ok(Coerced(text)) => text,
        Err(_) => {
            if ctx.has_exception() {
                let _ = ctx.catch();
            }
            value.type_name().to_string()
        }
    }
}

pub(super) fn coerce_key_string<'js>(
    ctx: &Ctx<'js>,
    value: Value<'js>,
) -> Option<String> {
    if let Some(js_str) = value.as_string() {
        return js_str.to_string().ok();
    }
    match <Coerced<String> as FromJs>::from_js(ctx, value) {
        Ok(Coerced(text)) => Some(text),
        Err(_) => {
            if ctx.has_exception() {
                let _ = ctx.catch();
            }
            None
        }
    }
}

pub(super) fn value_to_error_text<'js>(ctx: &Ctx<'js>, value: Value<'js>) -> String {
    let header = value_to_rust_string(ctx, &value);
    if let Some(object) = value.as_object()
        && let Ok(stack) = object.get::<_, Value<'js>>("stack")
        && stack.is_string()
    {
        let stack_text = value_to_rust_string(ctx, &stack);
        let stack_trimmed = stack_text.trim_end();
        if !stack_trimmed.is_empty() {
            // QuickJS Error.stack 只含调用栈帧不含错误头，补上 header 保持错误语义完整。
            if stack_trimmed.starts_with(&header) {
                return stack_trimmed.to_string();
            }
            return format!("{header}\n{stack_trimmed}");
        }
    }
    header
}

pub(super) fn take_error_value<'js>(ctx: &Ctx<'js>, err: JsError) -> Option<Value<'js>> {
    if matches!(err, JsError::Exception) || ctx.has_exception() {
        let caught = ctx.catch();
        if !caught.is_null() && !caught.is_undefined() {
            return Some(caught);
        }
    }
    None
}

pub(super) fn error_to_text<'js>(ctx: &Ctx<'js>, err: JsError) -> String {
    if let Some(value) = take_error_value(ctx, err) {
        return value_to_error_text(ctx, value);
    }
    "unknown code mode exception".to_string()
}

pub(super) fn throw_type_error<'js>(ctx: &Ctx<'js>, message: &str) -> JsError {
    match rquickjs::String::from_str(ctx.clone(), message) {
        Ok(message) => ctx.throw(message.into_value()),
        Err(err) => err,
    }
}

#[cfg(test)]
mod tests {
    use super::INLINE_IMAGE_PLACEHOLDER;
    use super::TRUNCATED_INLINE_IMAGE_PLACEHOLDER;
    use super::split_inline_images;
    use pretty_assertions::assert_eq;

    const VALID_1X1_PNG_URL: &str = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";
    const VALID_SVG_URL: &str = "data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=";

    #[test]
    fn splits_every_inline_image_in_order() {
        let text = format!("a {VALID_1X1_PNG_URL} b {VALID_SVG_URL} c");
        let (kept, urls) = split_inline_images(&text);
        assert_eq!(
            kept,
            format!("a {INLINE_IMAGE_PLACEHOLDER} b {INLINE_IMAGE_PLACEHOLDER} c")
        );
        assert_eq!(
            urls,
            vec![VALID_1X1_PNG_URL.to_string(), VALID_SVG_URL.to_string()]
        );
    }

    #[test]
    fn omits_truncated_inline_image_instead_of_emitting_corrupt_item() {
        // 截断至前 56 字符（base64 长度仍为 4 的倍数且含合法 PNG 魔数），不得生成 InputImage。
        let truncated = &VALID_1X1_PNG_URL[..54];
        let text = format!(r#"{{"image_url":"{truncated}"#);
        let (kept, urls) = split_inline_images(&text);
        assert_eq!(
            kept,
            format!(r#"{{"image_url":"{TRUNCATED_INLINE_IMAGE_PLACEHOLDER}"#)
        );
        assert!(urls.is_empty());
    }

    #[test]
    fn leaves_non_base64_and_plain_text_alone() {
        for text in [
            "no images here",
            "data:image/png,not-base64",
            "data:image/;base64,AAA",
            "data:image/png;base64,",
        ] {
            assert_eq!(split_inline_images(text), (text.to_string(), Vec::new()));
        }
    }
}
