use std::num::NonZeroUsize;
use std::path::Path;
use std::sync::LazyLock;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use wai_utils_cache::BlockingLruCache;
use wai_utils_cache::sha1_digest;
use image::ColorType;
use image::DynamicImage;
use image::GenericImageView;
use image::ImageEncoder;
use image::ImageFormat;
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::PngEncoder;
use image::codecs::webp::WebPEncoder;
use image::imageops::FilterType;
/// Maximum width or height used when resizing images before uploading.
pub const MAX_DIMENSION: u32 = 2048;

pub mod error;

pub use crate::error::ImageProcessingError;

#[derive(Debug, Clone)]
pub struct EncodedImage {
    pub bytes: Vec<u8>,
    pub mime: String,
    pub width: u32,
    pub height: u32,
}

impl EncodedImage {
    pub fn into_data_url(self) -> String {
        let encoded = BASE64_STANDARD.encode(&self.bytes);
        format!("data:{};base64,{encoded}", self.mime)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PromptImageMode {
    ResizeToFit,
    Original,
}

/// 提示词图片的体积预算（长边上限 + 目标字节）。
///
/// 背景：部分网关（如经 anthropic-wire 转发的 x666.me）会把 tool_result 里的图片块
/// 当纯文本对其 base64 计 token —— 一张无损 PNG 截图能膨胀到十几万 token 且每轮重发，
/// 迅速吃满上下文窗口。为此在图片进入提示词前按“均衡”档重压为 JPEG
/// （长边 1568px、目标 ~50KB），在常规 UI 文字仍可读的前提下把单图 token 压低一个量级。
/// `PromptImageMode::Original`（view_image detail="original"）不受此预算约束。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PromptImageBudget {
    /// 长边像素上限（仅缩小，不放大）。
    pub max_dimension: u32,
    /// 目标字节上限；超出则逐级下调 JPEG 质量直至达标或触底。
    pub target_bytes: usize,
    /// JPEG 起始质量（0-100）。
    pub start_quality: u8,
    /// JPEG 质量下限；即使仍超预算也不再下调，保底可读。
    pub min_quality: u8,
}

impl Default for PromptImageBudget {
    fn default() -> Self {
        // “均衡”档：长边 1568px、目标 ~50KB、质量 75 → 40。
        Self {
            max_dimension: 1568,
            target_bytes: 50 * 1024,
            start_quality: 75,
            min_quality: 40,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ImageCacheKey {
    digest: [u8; 20],
    mode: PromptImageMode,
}

static IMAGE_CACHE: LazyLock<BlockingLruCache<ImageCacheKey, EncodedImage>> =
    LazyLock::new(|| BlockingLruCache::new(NonZeroUsize::new(32).unwrap_or(NonZeroUsize::MIN)));

pub fn load_for_prompt_bytes(
    path: &Path,
    file_bytes: Vec<u8>,
    mode: PromptImageMode,
) -> Result<EncodedImage, ImageProcessingError> {
    let path_buf = path.to_path_buf();

    let key = ImageCacheKey {
        digest: sha1_digest(&file_bytes),
        mode,
    };

    IMAGE_CACHE.get_or_try_insert_with(key, move || {
        let format = match image::guess_format(&file_bytes) {
            Ok(ImageFormat::Png) => Some(ImageFormat::Png),
            Ok(ImageFormat::Jpeg) => Some(ImageFormat::Jpeg),
            Ok(ImageFormat::Gif) => Some(ImageFormat::Gif),
            Ok(ImageFormat::WebP) => Some(ImageFormat::WebP),
            _ => None,
        };

        let dynamic = image::load_from_memory(&file_bytes)
            .map_err(|source| ImageProcessingError::decode_error(&path_buf, source))?;

        let (width, height) = dynamic.dimensions();

        let encoded = if mode == PromptImageMode::Original
            || (width <= MAX_DIMENSION && height <= MAX_DIMENSION)
        {
            if let Some(format) = format.filter(|format| can_preserve_source_bytes(*format)) {
                let mime = format_to_mime(format);
                EncodedImage {
                    bytes: file_bytes,
                    mime,
                    width,
                    height,
                }
            } else {
                let (bytes, output_format) = encode_image(&dynamic, ImageFormat::Png)?;
                let mime = format_to_mime(output_format);
                EncodedImage {
                    bytes,
                    mime,
                    width,
                    height,
                }
            }
        } else {
            let resized = dynamic.resize(MAX_DIMENSION, MAX_DIMENSION, FilterType::Triangle);
            let target_format = format
                .filter(|format| can_preserve_source_bytes(*format))
                .unwrap_or(ImageFormat::Png);
            let (bytes, output_format) = encode_image(&resized, target_format)?;
            let mime = format_to_mime(output_format);
            EncodedImage {
                bytes,
                mime,
                width: resized.width(),
                height: resized.height(),
            }
        };

        // 仅 ResizeToFit：候选体积超预算时按字节预算重压为 JPEG（详见 PromptImageBudget）。
        // 纯色/小图编码后本就远小于预算，不会触发；只有真实大截图/照片才会被重压。
        // Original 模式保持无损，跳过预算。
        let encoded = if mode == PromptImageMode::ResizeToFit {
            let budget = PromptImageBudget::default();
            if encoded.bytes.len() > budget.target_bytes {
                compress_to_budget(&dynamic, &budget)?
            } else {
                encoded
            }
        } else {
            encoded
        };

        Ok(encoded)
    })
}

/// 把已解码图片按“质量阶梯”编码为 JPEG，尽量落进字节预算（不改变分辨率）。
///
/// 从 `start_quality` 起，每次未达预算就把质量下调 15，直到达标或触及 `min_quality`。
/// 透明通道会被丢弃（JPEG 不支持 alpha），对屏幕/UI 截图无影响。
/// 到 `min_quality` 仍超预算时返回该最低质量结果（保底，不再下调以免文字糊到不可读）。
pub fn encode_jpeg_within_budget(
    image: &DynamicImage,
    target_bytes: usize,
    start_quality: u8,
    min_quality: u8,
) -> Result<Vec<u8>, ImageProcessingError> {
    // 与现有 encode_image 一致：对 DynamicImage 调 JpegEncoder（先转 RGB 去 alpha）。
    let rgb = DynamicImage::ImageRgb8(image.to_rgb8());
    let min_quality = min_quality.clamp(1, 100);
    let mut quality = start_quality.clamp(min_quality, 100);
    loop {
        let mut buffer = Vec::new();
        JpegEncoder::new_with_quality(&mut buffer, quality)
            .encode_image(&rgb)
            .map_err(|source| ImageProcessingError::Encode {
                format: ImageFormat::Jpeg,
                source,
            })?;
        if buffer.len() <= target_bytes || quality <= min_quality {
            return Ok(buffer);
        }
        quality = quality.saturating_sub(15).max(min_quality);
    }
}

/// 按预算重压图片：先把长边缩到 `budget.max_dimension`（仅缩不放），再做 JPEG 质量阶梯。
/// 始终输出 JPEG，并据此把 mime 记为 `image/jpeg`。
pub fn compress_to_budget(
    image: &DynamicImage,
    budget: &PromptImageBudget,
) -> Result<EncodedImage, ImageProcessingError> {
    let (width, height) = image.dimensions();
    let scaled = if width.max(height) > budget.max_dimension {
        image.resize(
            budget.max_dimension,
            budget.max_dimension,
            FilterType::Triangle,
        )
    } else {
        image.clone()
    };
    let bytes = encode_jpeg_within_budget(
        &scaled,
        budget.target_bytes,
        budget.start_quality,
        budget.min_quality,
    )?;
    Ok(EncodedImage {
        bytes,
        mime: "image/jpeg".to_string(),
        width: scaled.width(),
        height: scaled.height(),
    })
}

/// 校验 `data:image/...;base64,...` 完整性，拦截截断或损坏图片进入上游模型上下文。
pub fn validate_image_data_url(data_url: &str) -> Result<(), &'static str> {
    let trimmed = data_url.trim();
    if trimmed.len() < 11 || !trimmed[..5].eq_ignore_ascii_case("data:") {
        return Err("missing data: prefix");
    }
    let rest = &trimmed[5..];
    let marker = ";base64,";
    let Some(marker_pos) = rest.to_ascii_lowercase().find(marker) else {
        return Err("missing ;base64, marker");
    };
    let mime = &rest[..marker_pos];
    let mime_lower = mime.to_ascii_lowercase();
    if !mime_lower.starts_with("image/") || mime_lower.len() <= "image/".len() {
        return Err("unsupported non-image mime type");
    }
    let payload = &rest[marker_pos + marker.len()..];
    if payload.is_empty() {
        return Err("empty base64 payload");
    }
    let bytes = BASE64_STANDARD
        .decode(payload)
        .map_err(|_| "invalid base64 payload")?;
    if bytes.is_empty() {
        return Err("empty image payload");
    }
    if mime_lower == "image/svg+xml" {
        return validate_svg_bytes(&bytes);
    }

    let format = image::guess_format(&bytes).map_err(|_| "unrecognized or truncated image header")?;
    if !has_complete_container(&bytes, format) {
        return Err("truncated image container");
    }
    image::load_from_memory_with_format(&bytes, format)
        .map_err(|_| "corrupt or truncated image stream")?;
    Ok(())
}

/// 校验生图返回的 base64 完整性并按预算生成 JPEG 预览；残图或损坏流直接报错。
pub fn validate_and_compress_generated_preview(
    b64_data: &str,
    mime_type: &str,
    budget: &PromptImageBudget,
) -> Result<(String, String), &'static str> {
    let trimmed = b64_data.trim();
    if trimmed.is_empty() {
        return Err("empty base64 payload");
    }
    let raw_bytes = BASE64_STANDARD
        .decode(trimmed)
        .map_err(|_| "invalid base64 payload")?;
    if raw_bytes.is_empty() {
        return Err("empty image payload");
    }
    let mime_lower = mime_type.trim().to_ascii_lowercase();
    if mime_lower == "image/svg+xml" {
        validate_svg_bytes(&raw_bytes)?;
        return Ok((trimmed.to_string(), "image/svg+xml".to_string()));
    }

    let format =
        image::guess_format(&raw_bytes).map_err(|_| "unrecognized or truncated image header")?;
    if !has_complete_container(&raw_bytes, format) {
        return Err("truncated image container");
    }
    let dynamic = image::load_from_memory_with_format(&raw_bytes, format)
        .map_err(|_| "corrupt or truncated image stream")?;
    let (width, height) = dynamic.dimensions();
    let exceeds_bounds =
        raw_bytes.len() > budget.target_bytes || width.max(height) > budget.max_dimension;
    if let Ok(compressed) = compress_to_budget(&dynamic, budget)
        && (compressed.bytes.len() < raw_bytes.len() || exceeds_bounds)
    {
        return Ok((BASE64_STANDARD.encode(&compressed.bytes), compressed.mime));
    }
    let resolved_mime = if mime_lower.starts_with("image/") {
        mime_lower
    } else {
        format.to_mime_type().to_string()
    };
    Ok((trimmed.to_string(), resolved_mime))
}

fn validate_svg_bytes(bytes: &[u8]) -> Result<(), &'static str> {
    let svg = std::str::from_utf8(bytes).map_err(|_| "invalid utf-8 svg")?;
    let svg_lower = svg.to_ascii_lowercase();
    let Some(open_pos) = svg_lower.find("<svg") else {
        return Err("missing <svg root");
    };
    let after_open = &svg_lower[open_pos..];
    if after_open.contains("</svg>") || after_open.contains("/>") {
        Ok(())
    } else {
        Err("truncated svg payload")
    }
}

/// 面向对话模型回传的生图预览压缩：解码原图后按预算压为 JPEG，原图更小或非位图时原样保留。
pub fn compress_generated_preview(
    b64_data: &str,
    budget: &PromptImageBudget,
) -> Option<(String, String)> {
    let raw_bytes = BASE64_STANDARD.decode(b64_data).ok()?;
    let dynamic = image::load_from_memory(&raw_bytes).ok()?;
    let (width, height) = dynamic.dimensions();
    let compressed = compress_to_budget(&dynamic, budget).ok()?;
    let exceeds_bounds = raw_bytes.len() > budget.target_bytes
        || width.max(height) > budget.max_dimension;
    if compressed.bytes.len() < raw_bytes.len() || exceeds_bounds {
        Some((BASE64_STANDARD.encode(&compressed.bytes), compressed.mime))
    } else {
        None
    }
}

fn has_complete_container(bytes: &[u8], format: ImageFormat) -> bool {
    // 某些位图解码器对尾部截断较宽容，额外核对容器结束标记以防残图通过。
    match format {
        ImageFormat::Png => {
            const IEND_WITH_CRC: [u8; 8] = [b'I', b'E', b'N', b'D', 0xAE, 0x42, 0x60, 0x82];
            bytes.len() >= 12 && bytes.windows(8).rev().take(64).any(|w| w == IEND_WITH_CRC)
        }
        ImageFormat::Jpeg => {
            bytes.starts_with(&[0xFF, 0xD8])
                && bytes.windows(2).rev().take(64).any(|w| w == [0xFF, 0xD9])
        }
        ImageFormat::WebP => {
            if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WEBP" {
                return false;
            }
            let declared = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
            bytes.len() >= declared.saturating_add(8)
        }
        ImageFormat::Gif => {
            let trimmed = bytes.iter().rposition(|&b| b != 0).map_or(&[][..], |i| &bytes[..=i]);
            (trimmed.starts_with(b"GIF87a") || trimmed.starts_with(b"GIF89a"))
                && trimmed.ends_with(&[0x3B])
        }
        _ => true,
    }
}

fn can_preserve_source_bytes(format: ImageFormat) -> bool {
    // Public API docs explicitly call out non-animated GIF support only.
    // Preserve byte-for-byte only for formats we can safely pass through.
    matches!(
        format,
        ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::WebP
    )
}

fn encode_image(
    image: &DynamicImage,
    preferred_format: ImageFormat,
) -> Result<(Vec<u8>, ImageFormat), ImageProcessingError> {
    let target_format = match preferred_format {
        ImageFormat::Jpeg => ImageFormat::Jpeg,
        ImageFormat::WebP => ImageFormat::WebP,
        _ => ImageFormat::Png,
    };

    let mut buffer = Vec::new();

    match target_format {
        ImageFormat::Png => {
            let rgba = image.to_rgba8();
            let encoder = PngEncoder::new(&mut buffer);
            encoder
                .write_image(
                    rgba.as_raw(),
                    image.width(),
                    image.height(),
                    ColorType::Rgba8.into(),
                )
                .map_err(|source| ImageProcessingError::Encode {
                    format: target_format,
                    source,
                })?;
        }
        ImageFormat::Jpeg => {
            let mut encoder = JpegEncoder::new_with_quality(&mut buffer, 85);
            encoder
                .encode_image(image)
                .map_err(|source| ImageProcessingError::Encode {
                    format: target_format,
                    source,
                })?;
        }
        ImageFormat::WebP => {
            let rgba = image.to_rgba8();
            let encoder = WebPEncoder::new_lossless(&mut buffer);
            encoder
                .write_image(
                    rgba.as_raw(),
                    image.width(),
                    image.height(),
                    ColorType::Rgba8.into(),
                )
                .map_err(|source| ImageProcessingError::Encode {
                    format: target_format,
                    source,
                })?;
        }
        _ => unreachable!("unsupported target_format should have been handled earlier"),
    }

    Ok((buffer, target_format))
}

fn format_to_mime(format: ImageFormat) -> String {
    match format {
        ImageFormat::Jpeg => "image/jpeg".to_string(),
        ImageFormat::Gif => "image/gif".to_string(),
        ImageFormat::WebP => "image/webp".to_string(),
        _ => "image/png".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use super::*;
    use image::GenericImageView;
    use image::ImageBuffer;
    use image::Rgba;

    fn image_bytes(image: &ImageBuffer<Rgba<u8>, Vec<u8>>, format: ImageFormat) -> Vec<u8> {
        let mut encoded = Cursor::new(Vec::new());
        DynamicImage::ImageRgba8(image.clone())
            .write_to(&mut encoded, format)
            .expect("encode image to bytes");
        encoded.into_inner()
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn returns_original_image_when_within_bounds() {
        for (format, mime) in [
            (ImageFormat::Png, "image/png"),
            (ImageFormat::WebP, "image/webp"),
        ] {
            let image = ImageBuffer::from_pixel(64, 32, Rgba([10u8, 20, 30, 255]));
            let original_bytes = image_bytes(&image, format);

            let encoded = load_for_prompt_bytes(
                Path::new("in-memory-image"),
                original_bytes.clone(),
                PromptImageMode::ResizeToFit,
            )
            .expect("process image");

            assert_eq!(encoded.width, 64);
            assert_eq!(encoded.height, 32);
            assert_eq!(encoded.mime, mime);
            assert_eq!(encoded.bytes, original_bytes);
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn downscales_large_image() {
        for (format, mime) in [
            (ImageFormat::Png, "image/png"),
            (ImageFormat::WebP, "image/webp"),
        ] {
            let image = ImageBuffer::from_pixel(4096, 2048, Rgba([200u8, 10, 10, 255]));
            let original_bytes = image_bytes(&image, format);

            let processed = load_for_prompt_bytes(
                Path::new("in-memory-image"),
                original_bytes,
                PromptImageMode::ResizeToFit,
            )
            .expect("process image");

            assert!(processed.width <= MAX_DIMENSION);
            assert!(processed.height <= MAX_DIMENSION);
            assert_eq!(processed.mime, mime);

            let detected_format =
                image::guess_format(&processed.bytes).expect("detect resized output format");
            assert_eq!(detected_format, format);

            let loaded = image::load_from_memory(&processed.bytes)
                .expect("read resized bytes back into image");
            assert_eq!(loaded.dimensions(), (processed.width, processed.height));
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn downscales_tall_image_to_fit_square_bounds() {
        let image = ImageBuffer::from_pixel(1024, 4096, Rgba([200u8, 10, 10, 255]));
        let original_bytes = image_bytes(&image, ImageFormat::Png);

        let processed = load_for_prompt_bytes(
            Path::new("in-memory-image"),
            original_bytes,
            PromptImageMode::ResizeToFit,
        )
        .expect("process image");

        assert_eq!(processed.width, 512);
        assert_eq!(processed.height, MAX_DIMENSION);
        assert_eq!(processed.mime, "image/png");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn preserves_large_image_in_original_mode() {
        let image = ImageBuffer::from_pixel(4096, 2048, Rgba([180u8, 30, 30, 255]));
        let original_bytes = image_bytes(&image, ImageFormat::Png);

        let processed = load_for_prompt_bytes(
            Path::new("in-memory-image"),
            original_bytes.clone(),
            PromptImageMode::Original,
        )
        .expect("process image");

        assert_eq!(processed.width, 4096);
        assert_eq!(processed.height, 2048);
        assert_eq!(processed.mime, "image/png");
        assert_eq!(processed.bytes, original_bytes);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn fails_cleanly_for_invalid_images() {
        let err = load_for_prompt_bytes(
            Path::new("in-memory-image"),
            b"not an image".to_vec(),
            PromptImageMode::ResizeToFit,
        )
        .expect_err("invalid image should fail");
        assert!(matches!(
            err,
            ImageProcessingError::Decode { .. }
                | ImageProcessingError::UnsupportedImageFormat { .. }
        ));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn reprocesses_updated_file_contents() {
        {
            IMAGE_CACHE.clear();
        }

        let first_image = ImageBuffer::from_pixel(32, 16, Rgba([20u8, 120, 220, 255]));
        let first_bytes = image_bytes(&first_image, ImageFormat::Png);

        let first = load_for_prompt_bytes(
            Path::new("in-memory-image"),
            first_bytes,
            PromptImageMode::ResizeToFit,
        )
        .expect("process first image");

        let second_image = ImageBuffer::from_pixel(96, 48, Rgba([50u8, 60, 70, 255]));
        let second_bytes = image_bytes(&second_image, ImageFormat::Png);

        let second = load_for_prompt_bytes(
            Path::new("in-memory-image"),
            second_bytes,
            PromptImageMode::ResizeToFit,
        )
        .expect("process updated image");

        assert_eq!(first.width, 32);
        assert_eq!(first.height, 16);
        assert_eq!(second.width, 96);
        assert_eq!(second.height, 48);
        assert_ne!(second.bytes, first.bytes);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn compresses_oversized_image_to_jpeg_budget() {
        // 高熵图（逐像素变化），作为 PNG 体积远超预算 → 触发字节预算重压为 JPEG。
        let mut buf = ImageBuffer::new(1600, 1000);
        for (x, y, px) in buf.enumerate_pixels_mut() {
            let r = ((x.wrapping_mul(31)) ^ (y.wrapping_mul(17))) as u8;
            let g = ((x.wrapping_add(y).wrapping_mul(53)) ^ 0x5a) as u8;
            let b = (x.wrapping_mul(7)).wrapping_sub(y.wrapping_mul(101)) as u8;
            *px = Rgba([r, g, b, 255]);
        }
        let original = image_bytes(&buf, ImageFormat::Png);
        assert!(
            original.len() > 50 * 1024,
            "前提：测试图作为 PNG 须超预算，实际 {} 字节",
            original.len()
        );

        let processed = load_for_prompt_bytes(
            Path::new("oversized.png"),
            original.clone(),
            PromptImageMode::ResizeToFit,
        )
        .expect("process oversized image");

        assert_eq!(processed.mime, "image/jpeg");
        assert!(processed.width <= 1568 && processed.height <= 1568);
        assert_eq!(
            image::guess_format(&processed.bytes).ok(),
            Some(ImageFormat::Jpeg)
        );
        assert!(
            processed.bytes.len() < original.len(),
            "重压后应小于原 PNG：{} vs {}",
            processed.bytes.len(),
            original.len()
        );
    }

    #[test]
    fn encode_jpeg_within_budget_steps_quality_down() {
        let mut buf = ImageBuffer::new(800, 600);
        for (x, y, px) in buf.enumerate_pixels_mut() {
            let v = ((x.wrapping_mul(13)) ^ (y.wrapping_mul(29))) as u8;
            *px = Rgba([v, v.wrapping_add(80), v.wrapping_mul(3), 255]);
        }
        let dynamic = DynamicImage::ImageRgba8(buf);
        // 极小预算迫使质量一路降到下限，仍应成功返回 JPEG。
        let tiny = encode_jpeg_within_budget(&dynamic, 1024, 75, 40).expect("encode tiny");
        assert_eq!(image::guess_format(&tiny).ok(), Some(ImageFormat::Jpeg));
        // 宽松预算保留更高质量 → 体积不小于低质量结果。
        let loose =
            encode_jpeg_within_budget(&dynamic, 10 * 1024 * 1024, 75, 40).expect("encode loose");
        assert!(
            tiny.len() <= loose.len(),
            "低质量应不大于高质量：{} vs {}",
            tiny.len(),
            loose.len()
        );
    }

    #[test]
    fn validate_image_data_url_accepts_complete_images_and_rejects_truncated() {
        let mut buf = ImageBuffer::new(32, 32);
        for (x, y, px) in buf.enumerate_pixels_mut() {
            *px = Rgba([(x * 7) as u8, (y * 9) as u8, ((x + y) * 3) as u8, 255]);
        }
        let png = image_bytes(&buf, ImageFormat::Png);
        let jpeg = {
            let dynamic = DynamicImage::ImageRgba8(buf.clone());
            encode_jpeg_within_budget(&dynamic, 1024 * 1024, 75, 45).expect("encode jpeg")
        };
        let webp = image_bytes(&buf, ImageFormat::WebP);

        let png_url = format!("data:image/png;base64,{}", BASE64_STANDARD.encode(&png));
        let jpeg_url = format!("data:image/jpeg;base64,{}", BASE64_STANDARD.encode(&jpeg));
        let webp_url = format!("data:image/webp;base64,{}", BASE64_STANDARD.encode(&webp));
        let svg_url = format!(
            "data:image/svg+xml;base64,{}",
            BASE64_STANDARD.encode("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>")
        );

        assert!(validate_image_data_url(&png_url).is_ok());
        assert!(validate_image_data_url(&jpeg_url).is_ok());
        assert!(validate_image_data_url(&webp_url).is_ok());
        assert!(validate_image_data_url(&svg_url).is_ok());

        // 模拟 .slice(0, 600)：保留合法 PNG 魔数 + IHDR 且 base64 长度仍为 4 的倍数，必须被拒。
        let mut cut = png.len() / 2;
        cut -= cut % 3;
        let truncated_png = format!("data:image/png;base64,{}", BASE64_STANDARD.encode(&png[..cut]));
        assert!(validate_image_data_url(&truncated_png).is_err());

        // 截断 JPEG（去掉 EOI 0xFFD9），即使 base64 合法也必须被拒。
        let truncated_jpeg = format!(
            "data:image/jpeg;base64,{}",
            BASE64_STANDARD.encode(&jpeg[..jpeg.len() - 4])
        );
        assert!(validate_image_data_url(&truncated_jpeg).is_err());

        // 截断 WebP 与非图片 payload。
        let truncated_webp = format!(
            "data:image/webp;base64,{}",
            BASE64_STANDARD.encode(&webp[..webp.len() - 4])
        );
        assert!(validate_image_data_url(&truncated_webp).is_err());
        assert!(validate_image_data_url("data:image/png;base64,QUJD").is_err());
    }

    #[test]
    fn compress_generated_preview_shrinks_large_png_to_75_percent_jpeg() {
        let mut buf = ImageBuffer::new(2000, 1200);
        for (x, y, px) in buf.enumerate_pixels_mut() {
            let r = ((x.wrapping_mul(31)) ^ (y.wrapping_mul(17))) as u8;
            let g = ((x.wrapping_add(y).wrapping_mul(53)) ^ 0x5a) as u8;
            let b = (x.wrapping_mul(7)).wrapping_sub(y.wrapping_mul(101)) as u8;
            *px = Rgba([r, g, b, 255]);
        }
        let png = image_bytes(&buf, ImageFormat::Png);
        let b64 = BASE64_STANDARD.encode(&png);
        let budget = PromptImageBudget {
            max_dimension: 1568,
            target_bytes: 1024 * 1024,
            start_quality: 75,
            min_quality: 45,
        };
        let (out_b64, out_mime) =
            compress_generated_preview(&b64, &budget).expect("large png should compress");
        assert_eq!(out_mime, "image/jpeg");
        let out_bytes = BASE64_STANDARD.decode(&out_b64).expect("valid b64");
        assert!(out_bytes.len() < png.len());
        let decoded = image::load_from_memory(&out_bytes).expect("valid jpeg");
        assert!(decoded.width() <= 1568 && decoded.height() <= 1568);
        assert!(validate_image_data_url(&format!("data:{out_mime};base64,{out_b64}")).is_ok());

        // 非位图测试占位字符串原样回退（返回 None）。
        assert!(compress_generated_preview("not-an-image", &budget).is_none());

        // 完整校验 + 压缩入口：合法大图正常压成 JPEG，截断残图与非图数据报错拦截。
        let (v_b64, v_mime) = validate_and_compress_generated_preview(&b64, "image/png", &budget)
            .expect("valid png should pass");
        assert_eq!(v_mime, "image/jpeg");
        assert!(!v_b64.is_empty());

        let truncated_b64 = BASE64_STANDARD.encode(&png[..png.len() - 16]);
        assert!(validate_and_compress_generated_preview(&truncated_b64, "image/png", &budget).is_err());
        assert!(validate_and_compress_generated_preview("not-an-image", "image/png", &budget).is_err());
    }
}
