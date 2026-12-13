//! 图片来源规范化（anthropic / chat 转换器共用）。
//!
//! wai 内部把图片统一表示为 `image_url` 字符串（多为 view_image 产出的
//! `data:image/jpeg;base64,…`，也可能是远程 http URL）。各上游协议的图块形态不同，
//! 但「如何安全地解析 image_url」是共性，集中在此一处处理，避免三处各写一遍、各有缺陷：
//!
//! - **data URL 宽容解析**：定位 `base64,` 标记，容忍 `;charset=…` 等夹带参数，
//!   不再硬依赖恰好 `;base64,` 的写法（旧实现遇到变体会整张图静默丢弃）。
//! - **media_type 归一**：`jpg`→`jpeg`、统一小写、缺失兜底 `image/png`；
//!   修掉"网关/前端给了非法 media_type 导致上游 400"的隐患。
//! - **来源分类**：`http(s)://` → 远程 URL；**其余（本地文件路径、无法解析）→ None**，
//!   绝不把本地路径当作 url 误发给上游（旧实现的脚枪）。

/// 规范化后的图片来源中间表示。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum NormalizedImageSource {
    /// 内联 base64（`media_type` 已归一为合法 MIME）。
    Base64 { media_type: String, data: String },
    /// 远程 http(s) URL（由上游自行抓取）。
    Remote { url: String },
}

/// 解析 image_url 为 [`NormalizedImageSource`]；无法识别（本地路径、空数据、
/// 非 base64 的 data URL 等）一律返回 `None`，调用方据此跳过该图而非误发。
pub(crate) fn normalize_image_source(image_url: &str) -> Option<NormalizedImageSource> {
    let trimmed = image_url.trim();

    if let Some(rest) = trimmed.strip_prefix("data:") {
        // 宽容定位 base64 数据：允许 `image/png;charset=utf-8;base64,…` 这类夹带参数。
        let marker = rest.find("base64,")?;
        let data = rest[marker + "base64,".len()..].trim();
        if data.is_empty() {
            return None;
        }
        // media_type = `data:` 与第一个 `;` 之间的部分。
        let raw_media_type = rest[..marker].split(';').next().unwrap_or("").trim();
        Some(NormalizedImageSource::Base64 {
            media_type: normalize_media_type(raw_media_type),
            data: data.to_string(),
        })
    } else if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        Some(NormalizedImageSource::Remote {
            url: trimmed.to_string(),
        })
    } else {
        // 本地文件路径或无法识别 → 不当作图块发出（避免上游 400 / 抓取失败）。
        None
    }
}

/// 归一 media_type 到上游都认的 MIME：修正 `jpg` 别名、统一小写、缺失兜底 `image/png`。
/// 未知类型原样小写返回（让上游给出明确错误，而非在此静默改写真实字节的标签）。
fn normalize_media_type(media_type: &str) -> String {
    match media_type.to_ascii_lowercase().as_str() {
        "image/jpeg" | "image/jpg" | "jpeg" | "jpg" => "image/jpeg".to_string(),
        "image/png" | "png" => "image/png".to_string(),
        "image/gif" | "gif" => "image/gif".to_string(),
        "image/webp" | "webp" => "image/webp".to_string(),
        "" => "image/png".to_string(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_standard_base64_data_url() {
        let got = normalize_image_source("data:image/jpeg;base64,/9j/AAA");
        assert_eq!(
            got,
            Some(NormalizedImageSource::Base64 {
                media_type: "image/jpeg".to_string(),
                data: "/9j/AAA".to_string(),
            })
        );
    }

    #[test]
    fn classifies_http_as_remote() {
        assert_eq!(
            normalize_image_source("https://example.com/a.png"),
            Some(NormalizedImageSource::Remote {
                url: "https://example.com/a.png".to_string()
            })
        );
    }

    #[test]
    fn local_path_and_garbage_are_dropped() {
        // 本地路径绝不当 url 误发
        assert_eq!(normalize_image_source("/var/folders/x/wai-appshot.png"), None);
        assert_eq!(normalize_image_source("data:image/png;base64,"), None); // 空数据
        assert_eq!(normalize_image_source("not a url"), None);
    }
}
