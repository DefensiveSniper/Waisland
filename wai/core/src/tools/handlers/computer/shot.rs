//! 截图管线(从 computer.rs 平移,纯代码搬家):capture(SCK 优先/CLI 回退)、
//! Set-of-Marks 标注、JPEG 字节预算编码。会话/坐标映射(ViewMap)仍在 computer.rs。

use base64::Engine;
use image::Rgba;
use image::imageops::FilterType;

// MARK: - Screenshot + Set-of-Marks overlay

/// 截图产物:SCK 进程内路径直接给两份已解码 RGBA(视图 + zoom 原图),CLI 回退路径
/// 给原始 PNG(沿用旧管线解码/缩放)。
pub(crate) enum Captured {
    Frames {
        view: image::RgbaImage,
        full: image::RgbaImage,
    },
    Png(Vec<u8>),
}

/// 捕获面与 region 的纵横比容差(相对比值,1.0 = 完全一致)。
const SHAPE_TOLERANCE: f64 = 0.25;

impl Captured {
    /// 捕获结果的原生像素尺寸(PNG 只读 IHDR 的宽高,不解码)。
    pub(crate) fn pixel_size(&self) -> Option<(u32, u32)> {
        match self {
            Captured::Frames { full, .. } => Some((full.width(), full.height())),
            Captured::Png(png) => {
                let head = png.get(16..24)?;
                Some((
                    u32::from_be_bytes([head[0], head[1], head[2], head[3]]),
                    u32::from_be_bytes([head[4], head[5], head[6], head[7]]),
                ))
            }
        }
    }

    /// 像素宽不到窗口逻辑宽的一半:拍到的是台前调度的侧边缩略图,读不出内容。
    pub(crate) fn is_thumbnail_of(&self, logical_width: f64) -> bool {
        self.pixel_size()
            .is_some_and(|(px, _)| logical_width > 1.0 && f64::from(px) < logical_width * 0.5)
    }

    /// 这张图的形状是否对得上 region(纵横比同到容差内)。
    ///
    /// `annotate` 与 `PixelMap` 都假定「图正好覆盖 region」,靠线性比例在图上坐标与屏幕
    /// 坐标之间换算。一旦捕获面**大于** region,假设就不成立,而且失败是**静默**的:图看着
    /// 正常,坐标却被整体拉歪。`is_thumbnail_of` 只守住「捕获面偏小」那一侧,这里补上偏大
    /// 的一侧(2026-09-22 网易云音乐实录:CU 期间 macOS 把自己的「屏幕共享」指示器窗口
    /// 挂到目标窗口上,窗口捕获面高了一倍、上半全黑,所有点击纵向偏约 340pt,整轮落空)。
    ///
    /// 宽进严出:读不到尺寸、region 无效 → 一律放行(与旧行为一致),只拦形状明显不符的。
    pub(crate) fn matches_shape_of(&self, logical_w: f64, logical_h: f64) -> bool {
        if logical_w <= 1.0 || logical_h <= 1.0 {
            return true;
        }
        let Some((pw, ph)) = self.pixel_size() else {
            return true;
        };
        if pw < 2 || ph < 2 {
            return true;
        }
        let ratio = (f64::from(pw) / f64::from(ph)) / (logical_w / logical_h);
        ((1.0 - SHAPE_TOLERANCE)..=(1.0 + SHAPE_TOLERANCE)).contains(&ratio)
    }
}

/// 把一张 RGBA 图编码成 PNG 字节 —— 视觉兜底(OmniParser)要把「模型将看到的那张干净
/// 窗口截图」发给本地 sidecar 解析。失败返回 None(调用方据此回退到不注入视觉元素)。
/// 只在无 AX 的稀疏场景偶发调用,clone 成本可接受。
pub(crate) fn rgba_to_png(img: &image::RgbaImage) -> Option<Vec<u8>> {
    let mut buf = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgba8(img.clone())
        .write_to(&mut buf, image::ImageFormat::Png)
        .ok()?;
    Some(buf.into_inner())
}

/// 截图入口。**按窗口截图(`window_id` 有值)一律走稳定的 CLI**,不走 SCK:SCK 的
/// `-[SCContentFilter initWithDesktopIndependentWindow:]` 在拿到离屏/无效/陈旧窗口时,
/// 会在 SkyLight 的 `SLSGetDisplaysWithRect` 里 `__assert_rtn` → `abort()`(SIGABRT)——
/// 这是 **ObjC 层的 abort,Rust 完全无法 catch**,原来的「失败回退」根本没机会执行,
/// 整个内核进程被直接杀掉(2026-07-06 VS Code 实录崩溃)。CLI `screencapture -l<id>`
/// 对遮挡/离屏窗口本就稳定可靠(崩溃前一直在用),故窗口路径回退它,零功能损失。
///
/// SCK 只用于**无特定窗口的整屏/区域**截图(`initWithDisplay`,不触发
/// `SLSGetDisplaysWithRect`,安全),仍享受进程内免 fork/exec 的提速。
pub(crate) fn capture(
    region: Option<(f64, f64, f64, f64)>,
    window_id: Option<u32>,
) -> Result<Captured, String> {
    if window_id.is_none() && super::capture_sck::enabled() {
        match super::capture_sck::capture(region, None) {
            Ok(f) => {
                return Ok(Captured::Frames {
                    view: f.view,
                    full: f.full,
                });
            }
            Err(e) => super::capture_sck::warn_once(&e),
        }
    }
    capture_raw(region, window_id).map(Captured::Png)
}

/// Raw PNG bytes of the window region (or full screen if no region). We do
/// NOT gate on CGPreflightScreenCaptureAccess() — it reports the helper's own
/// identity (false negative); the `screencapture` child is attributed to the
/// responsible process (Waisland) which holds the Screen Recording grant.
fn capture_raw(
    region: Option<(f64, f64, f64, f64)>,
    window_id: Option<u32>,
) -> Result<Vec<u8>, String> {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or_default();
    let path = std::env::temp_dir().join(format!(
        "wai_computer_shot_{}_{}.png",
        std::process::id(),
        stamp
    ));
    let mut cmd = std::process::Command::new("screencapture");
    cmd.arg("-x");
    match window_id {
        // Capture THIS window's content from the window server even if it's
        // occluded / behind the user's foreground app (-o drops the shadow).
        Some(id) => {
            cmd.arg("-o").arg(format!("-l{id}"));
        }
        None => {
            if let Some((x, y, w, h)) = region {
                if w > 1.0 && h > 1.0 {
                    cmd.arg(format!(
                        "-R{},{},{},{}",
                        x.round() as i64,
                        y.round() as i64,
                        w.round() as i64,
                        h.round() as i64
                    ));
                }
            }
        }
    }
    let status = cmd
        .arg(&path)
        .status()
        .map_err(|e| format!("screencapture failed: {e}"))?;
    if !status.success() {
        let _ = std::fs::remove_file(&path);
        return Err(
            "screencapture failed — is Screen Recording permission granted?".to_string(),
        );
    }
    let bytes = std::fs::read(&path).map_err(|e| format!("reading screenshot failed: {e}"))?;
    let _ = std::fs::remove_file(&path);
    Ok(bytes)
}

pub(crate) const MARK_MAX_DIM: u32 = 1100;
/// 截图（get_app_state）的 JPEG 字节预算 —— 均衡档，配合 MARK_MAX_DIM 限尺寸。
/// 改用 JPEG 而非无损 PNG：屏幕图无需无损，体积通常小 5-10×，直接削减
/// 按文本对图片 base64 计 token 的网关上的图片膨胀（见 wai_utils_image::PromptImageBudget）。
const SHOT_TARGET_BYTES: usize = 35 * 1024;
/// zoom 放大读细节，质量优先：更宽松的字节预算。
pub(crate) const ZOOM_TARGET_BYTES: usize = 96 * 1024;

/// Decode the screenshot, resize to a sane size, stamp each actionable
/// element's `element_index` onto it at its mapped position (Set-of-Marks),
/// and return (data-url, width_px, height_px). `marks` are (index, screen
/// point); `region` is the window's screen rect used to map points → pixels.
pub(crate) fn annotate(
    png: &[u8],
    region: Option<(f64, f64, f64, f64)>,
    marks: &[(usize, (f64, f64))],
) -> Result<(String, u32, u32), String> {
    let img = {
        let _t = super::timing::start("decode_ms");
        let decoded =
            image::load_from_memory(&png).map_err(|e| format!("decode screenshot failed: {e}"))?;
        let (w0, h0) = (decoded.width(), decoded.height());
        if w0.max(h0) > MARK_MAX_DIM {
            decoded
                .resize(MARK_MAX_DIM, MARK_MAX_DIM, FilterType::Triangle)
                .to_rgba8()
        } else {
            decoded.to_rgba8()
        }
    };
    annotate_rgba(img, region, marks)
}

/// annotate 的共用后半程:已按 MARK_MAX_DIM 收好尺寸的 RGBA → 打 Set-of-Marks →
/// 按字节预算编 JPEG。SCK 路径(CG 侧已缩放)直接从这里进,跳过 PNG 解码与缩放。
pub(crate) fn annotate_rgba(
    mut img: image::RgbaImage,
    region: Option<(f64, f64, f64, f64)>,
    marks: &[(usize, (f64, f64))],
) -> Result<(String, u32, u32), String> {
    let (fw, fh) = (img.width(), img.height());

    if let Some((rx, ry, rw, rh)) = region {
        if rw > 1.0 && rh > 1.0 {
            for (idx, (cx, cy)) in marks {
                let px = ((cx - rx) * fw as f64 / rw).round() as i64;
                let py = ((cy - ry) * fh as f64 / rh).round() as i64;
                draw_label(&mut img, px, py, *idx, fw, fh);
            }
        }
    }

    // 编码为 JPEG（按字节预算逐级降质量）而非无损 PNG：屏幕图无需无损，体积通常
    // 小 5-10×，直接削减按文本计 token 的网关上的图片膨胀。尺寸已被 MARK_MAX_DIM
    // 限定，此处不再缩放，故 fw/fh 仍准确。
    let buf = {
        let _t = super::timing::start("encode_ms");
        wai_utils_image::encode_jpeg_within_budget(
            &image::DynamicImage::ImageRgba8(img),
            SHOT_TARGET_BYTES,
            75,
            40,
        )
        .map_err(|e| format!("encode screenshot failed: {e}"))?
    };
    let url = {
        let _t = super::timing::start("b64_ms");
        format!(
            "data:image/jpeg;base64,{}",
            base64::engine::general_purpose::STANDARD.encode(&buf)
        )
    };
    // 上行载荷大小:>3s 若不落在本地各段,这个数就是唯一的优化杠杆。
    super::timing::note("payload_kb", (url.len() / 1024) as u64);
    Ok((url, fw, fh))
}

// 5x7 bitmap font, digits 0-9 (each row = low 5 bits, MSB = leftmost column).
const DIGITS: [[u8; 7]; 10] = [
    [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E], // 0
    [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E], // 1
    [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F], // 2
    [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E], // 3
    [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02], // 4
    [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E], // 5
    [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E], // 6
    [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08], // 7
    [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E], // 8
    [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C], // 9
];

/// Draw the index number with a small filled background box at (px,py).
fn draw_label(img: &mut image::RgbaImage, px: i64, py: i64, idx: usize, fw: u32, fh: u32) {
    const S: i64 = 2; // pixel scale of the bitmap font
    const PAD: i64 = 2;
    let digits: Vec<u32> = idx.to_string().bytes().map(|b| (b - b'0') as u32).collect();
    let glyph_w = 5 * S + 1; // per digit incl. 1px gap
    let box_w = digits.len() as i64 * glyph_w + 2 * PAD;
    let box_h = 7 * S + 2 * PAD;
    // Anchor at the element's top-left-ish; clamp inside the image.
    let x0 = (px - box_w / 2).clamp(0, fw as i64 - box_w).max(0);
    let y0 = (py - box_h / 2).clamp(0, fh as i64 - box_h).max(0);
    let bg = Rgba([255u8, 45, 85, 230]); // vivid pink-red, semi-opaque
    let fg = Rgba([255u8, 255, 255, 255]);
    // background box
    for yy in 0..box_h {
        for xx in 0..box_w {
            put(img, x0 + xx, y0 + yy, bg, fw, fh);
        }
    }
    // digits
    let mut cx = x0 + PAD;
    for d in digits {
        let glyph = &DIGITS[d as usize];
        for (row, bits) in glyph.iter().enumerate() {
            for col in 0..5 {
                if (bits >> (4 - col)) & 1 == 1 {
                    for sy in 0..S {
                        for sx in 0..S {
                            put(
                                img,
                                cx + col * S + sx,
                                y0 + PAD + row as i64 * S + sy,
                                fg,
                                fw,
                                fh,
                            );
                        }
                    }
                }
            }
        }
        cx += glyph_w;
    }
}

#[inline]
fn put(img: &mut image::RgbaImage, x: i64, y: i64, c: Rgba<u8>, fw: u32, fh: u32) {
    if x >= 0 && y >= 0 && (x as u32) < fw && (y as u32) < fh {
        img.put_pixel(x as u32, y as u32, c);
    }
}

#[cfg(test)]
mod tests {
    use super::Captured;

    fn frames(width: u32) -> Captured {
        Captured::Frames {
            view: image::RgbaImage::new(1, 1),
            full: image::RgbaImage::new(width, 4),
        }
    }

    fn sized(width: u32, height: u32) -> Captured {
        Captured::Frames {
            view: image::RgbaImage::new(1, 1),
            full: image::RgbaImage::new(width, height),
        }
    }

    #[test]
    fn strip_thumbnail_is_detected_against_the_logical_width() {
        assert!(frames(96).is_thumbnail_of(460.0));
        assert!(!frames(920).is_thumbnail_of(460.0));
        assert!(!frames(460).is_thumbnail_of(460.0));
        assert!(!frames(96).is_thumbnail_of(0.0));
    }

    #[test]
    fn png_width_comes_from_the_header() {
        let mut png = vec![0u8; 24];
        png[16..20].copy_from_slice(&96u32.to_be_bytes());
        assert!(Captured::Png(png).is_thumbnail_of(460.0));
        assert!(!Captured::Png(vec![0u8; 8]).is_thumbnail_of(460.0));
    }

    #[test]
    fn a_capture_taller_than_the_region_is_rejected() {
        // 实录形状:region 1060×752,捕获面 1060×1504(共享指示器把窗口捕获面撑高一倍)。
        assert!(!sized(1060, 1504).matches_shape_of(1060.0, 752.0));
        // 正常窗口截图(2× retina)形状一致 —— 放行。
        assert!(sized(2120, 1504).matches_shape_of(1060.0, 752.0));
        // 缩放/取整带来的零点几个像素偏差不该误杀。
        assert!(sized(777, 551).matches_shape_of(1060.0, 752.0));
    }
}
