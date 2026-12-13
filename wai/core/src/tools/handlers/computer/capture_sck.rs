//! 进程内 ScreenCaptureKit 截图(替换 `screencapture` CLI 子进程,对齐 Codex Computer
//! Use 的 SCStream/SCShareableContent 路线)。
//!
//! 为什么:每次 get_app_state 都要截图,CLI 路径 = fork/exec + PNG 编码 + 落盘 + 读回 +
//! PNG 解码 + image crate 缩放,是每轮固定的几百毫秒;SCK 在进程内一次捕获拿到 CGImage,
//! 再用 CGBitmapContext 直接吐两份 RGBA(视图 ≤1400 供 Set-of-Marks 标注,原生 ≤2800 供
//! zoom 裁剪——zoom 从此零解码),全程无子进程、无临时文件、无 PNG 往返。
//!
//! TCC:与 CLI 路径同一归因(responsible process = Waisland,持 Screen Recording 授权),
//! SCK 在本进程调用走同一份授权,无新增弹窗。
//!
//! 边界与回退:objc2/block2 只做运行时消息桥(不引生成式框架 crate);SCK 框架经 dlopen
//! 惰性加载,类缺失/权限缺失/超时等一切失败 → 返回 Err,调用方回退 CLI `screencapture`,
//! 行为与旧版完全一致。开关:env `WAI_COMPUTER_SCK=0` 或 flags `[feature] sck_capture=false`。
//!
//! 并发与内存约定:
//!   - 完成回调跑在 SCK 自己的队列上,经 mpsc 回传**已 retain** 的指针包装(Retained/
//!     RetainedImage,Drop 时 release),超时后回调迟到 → send 失败 → 包装被丢弃 → 不泄漏。
//!   - SCShareableContent 短缓存(4s,窗口找不到时强制刷新一次):它是一次窗口服务器
//!     XPC 往返(首跑可达百毫秒级),同一轮 batch 里的连拍不该重复付这个成本。

use std::ffi::CStr;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;

use block2::RcBlock;
use core_foundation_sys::base::CFRelease;
use core_foundation_sys::base::CFRetain;
use core_foundation_sys::base::CFTypeRef;
use core_graphics::color_space::CGColorSpace;
use core_graphics::context::CGContext;
use core_graphics::display::CGDisplay;
use core_graphics::geometry::CGPoint;
use core_graphics::geometry::CGRect;
use core_graphics::geometry::CGSize;
use core_graphics::image::CGImage;
use core_graphics::sys::CGImageRef;
use foreign_types::ForeignType;
use objc2::msg_send;
use objc2::rc::autoreleasepool;
use objc2::runtime::AnyClass;
use objc2::runtime::AnyObject;
use objc2::sel;

/// SCK 捕获产物:两份已解码 RGBA。`view` 给 Set-of-Marks 标注(长边 ≤1400,与旧管线的
/// MARK_MAX_DIM 一致),`full` 给 zoom 裁剪(长边 ≤2800 —— 视图的 2 倍细节,足够 zoom 的
/// 4× 放大读小字,同时给会话内缓存一个内存上界)。
pub(crate) struct Frames {
    pub(crate) view: image::RgbaImage,
    pub(crate) full: image::RgbaImage,
}

/// zoom 缓存的长边上限(像素)。
const FULL_MAX_DIM: u32 = 2800;
/// 视图(标注/发给模型)的长边上限——必须与 computer.rs 的 MARK_MAX_DIM 保持一致。
const VIEW_MAX_DIM: u32 = 1400;

const CONTENT_TIMEOUT: Duration = Duration::from_millis(3000);
const CAPTURE_TIMEOUT: Duration = Duration::from_millis(2500);
/// SCShareableContent 缓存有效期。
const CONTENT_CACHE_TTL: Duration = Duration::from_secs(4);

pub(crate) fn enabled() -> bool {
    if matches!(
        std::env::var("WAI_COMPUTER_SCK").as_deref(),
        Ok("0") | Ok("false")
    ) {
        return false;
    }
    super::flags::feature_enabled("sck_capture", true)
}

/// 失败只在每个进程第一次时报一条(之后静默回退 CLI,避免刷屏)。
pub(crate) fn warn_once(err: &str) {
    static WARNED: OnceLock<()> = OnceLock::new();
    let mut first = false;
    WARNED.get_or_init(|| {
        first = true;
    });
    if first {
        eprintln!("[computer] SCK 截图失败,回退 screencapture CLI: {err}");
    }
}

// ── retained 指针包装:跨线程传递 +1 引用,Drop 即释放 ────────────────────────────

/// 传给 `setSourceRect:` 的 CGRect(core-graphics 的几何类型没实现 objc2 的 Encode,
/// 自备一个 ABI/encoding 等价的镜像)。
#[repr(C)]
#[derive(Clone, Copy)]
struct EncRect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}
unsafe impl objc2::encode::Encode for EncRect {
    const ENCODING: objc2::encode::Encoding = objc2::encode::Encoding::Struct(
        "CGRect",
        &[
            objc2::encode::Encoding::Struct(
                "CGPoint",
                &[
                    objc2::encode::Encoding::Double,
                    objc2::encode::Encoding::Double,
                ],
            ),
            objc2::encode::Encoding::Struct(
                "CGSize",
                &[
                    objc2::encode::Encoding::Double,
                    objc2::encode::Encoding::Double,
                ],
            ),
        ],
    );
}

/// +1 的 ObjC 对象(release 释放)。
struct Retained(*mut AnyObject);
unsafe impl Send for Retained {}
impl Drop for Retained {
    fn drop(&mut self) {
        if !self.0.is_null() {
            let _: () = unsafe { msg_send![self.0, release] };
        }
    }
}

/// +1 的 CGImage(CFRelease 释放)。
struct RetainedImage(CGImageRef);
unsafe impl Send for RetainedImage {}
impl Drop for RetainedImage {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CFRelease(self.0 as CFTypeRef) };
        }
    }
}

// ── 框架加载与类查找 ──────────────────────────────────────────────────────────

/// dlopen ScreenCaptureKit(未链接进二进制,惰性加载一次)。失败 → None。
fn sck_loaded() -> bool {
    static LOADED: OnceLock<bool> = OnceLock::new();
    *LOADED.get_or_init(|| {
        let path = c"/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit";
        let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_LAZY) };
        !handle.is_null()
    })
}

fn class(name: &CStr) -> Result<&'static AnyClass, String> {
    if !sck_loaded() {
        return Err("ScreenCaptureKit framework unavailable".into());
    }
    AnyClass::get(name).ok_or_else(|| format!("class {name:?} not found"))
}

/// NSError → 可读字符串(空指针 → 兜底文案)。仅在回调内调用(对象是回调参数,+0)。
unsafe fn error_string(err: *mut AnyObject) -> String {
    if err.is_null() {
        return "unknown SCK error".into();
    }
    let desc: *mut AnyObject = unsafe { msg_send![err, localizedDescription] };
    if desc.is_null() {
        return "unknown SCK error".into();
    }
    let cstr: *const std::os::raw::c_char = unsafe { msg_send![desc, UTF8String] };
    if cstr.is_null() {
        return "unknown SCK error".into();
    }
    unsafe { CStr::from_ptr(cstr) }.to_string_lossy().into_owned()
}

// ── SCShareableContent(短缓存) ────────────────────────────────────────────────

struct ContentCache {
    fetched_at: Instant,
    content: Retained,
}

fn content_cache() -> &'static Mutex<Option<ContentCache>> {
    static CACHE: OnceLock<Mutex<Option<ContentCache>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

/// 取(可能缓存的)SCShareableContent;`force` 跳过缓存。返回裸指针 + 缓存持有引用,
/// 指针在下一次缓存替换前有效(本工具串行使用,足够)。
fn shareable_content(force: bool) -> Result<*mut AnyObject, String> {
    {
        let guard = content_cache().lock().unwrap();
        if !force
            && let Some(c) = guard.as_ref()
            && c.fetched_at.elapsed() < CONTENT_CACHE_TTL
        {
            return Ok(c.content.0);
        }
    }
    let cls = class(c"SCShareableContent")?;
    let (tx, rx) = std::sync::mpsc::sync_channel::<Result<Retained, String>>(1);
    let block = RcBlock::new(move |content: *mut AnyObject, error: *mut AnyObject| {
        let msg = if content.is_null() {
            Err(unsafe { error_string(error) })
        } else {
            let _: *mut AnyObject = unsafe { msg_send![content, retain] };
            Ok(Retained(content))
        };
        let _ = tx.try_send(msg);
    });
    // 排除桌面元素、包含离屏窗口(被完全遮挡/别的 Space 的窗口也要能拍,对齐 CLI -l)。
    let _: () = unsafe {
        msg_send![cls, getShareableContentExcludingDesktopWindows: true,
                  onScreenWindowsOnly: false,
                  completionHandler: &*block]
    };
    let content = rx
        .recv_timeout(CONTENT_TIMEOUT)
        .map_err(|_| "SCShareableContent timed out".to_string())??;
    let ptr = content.0;
    *content_cache().lock().unwrap() = Some(ContentCache {
        fetched_at: Instant::now(),
        content,
    });
    Ok(ptr)
}

/// 在 content.displays 里找覆盖 `center`(全局屏幕点)的 SCDisplay;找不到给第一个。
/// 返回 (SCDisplay, CGDirectDisplayID)。
unsafe fn find_display(
    content: *mut AnyObject,
    center: Option<(f64, f64)>,
) -> Option<(*mut AnyObject, u32)> {
    let arr: *mut AnyObject = unsafe { msg_send![content, displays] };
    if arr.is_null() {
        return None;
    }
    let n: usize = unsafe { msg_send![arr, count] };
    let mut first: Option<(*mut AnyObject, u32)> = None;
    for i in 0..n {
        let d: *mut AnyObject = unsafe { msg_send![arr, objectAtIndex: i] };
        if d.is_null() {
            continue;
        }
        let did: u32 = unsafe { msg_send![d, displayID] };
        if first.is_none() {
            first = Some((d, did));
        }
        if let Some((cx, cy)) = center {
            let b = CGDisplay::new(did).bounds();
            if cx >= b.origin.x
                && cx < b.origin.x + b.size.width
                && cy >= b.origin.y
                && cy < b.origin.y + b.size.height
            {
                return Some((d, did));
            }
        }
    }
    first
}

// ── 捕获 ─────────────────────────────────────────────────────────────────────

/// 长边收进 `cap`,不放大。
fn fit(w: f64, h: f64, cap: u32) -> (usize, usize) {
    let long = w.max(h).max(1.0);
    let s = (cap as f64 / long).min(1.0);
    (
        ((w * s).round() as usize).max(2),
        ((h * s).round() as usize).max(2),
    )
}

/// 捕获入口:**仅整屏 / 屏幕区域**(display filter)。`region` 单位是全局屏幕点
/// (top-left 原点,None=整个主/命中屏),与 AX/CLI 路径一致。
///
/// **刻意不做按窗口截图**:SCK 的 `initWithDesktopIndependentWindow:` 拿到离屏/无效/
/// 陈旧窗口时,会在 SkyLight `SLSGetDisplaysWithRect` 里 `abort()`(SIGABRT,ObjC 层,
/// Rust 无法 catch,整个进程被杀 —— 2026-07-06 VS Code 实录)。窗口截图统一走 CLI
/// `screencapture -l<id>`(稳定、遮挡也能拍),调用侧 `shot::capture` 已据此分流;这里
/// 再加一道护栏,让 abort 面在任何调用路径下都不可达。
pub(crate) fn capture(
    region: Option<(f64, f64, f64, f64)>,
    window_id: Option<u32>,
) -> Result<Frames, String> {
    if window_id.is_some() {
        return Err("window capture must use the CLI path (SCK window filter can SIGABRT)".into());
    }
    autoreleasepool(|_| {
        let content = shareable_content(false)?;
        let (filter, pt_size, scale) = {
            let center = region.map(|(x, y, w, h)| (x + w / 2.0, y + h / 2.0));
            let (display, did) = unsafe { find_display(content, center) }
                .ok_or_else(|| "no display in shareable content".to_string())?;
            let bounds = CGDisplay::new(did).bounds();
            // 注意:CGDisplayPixelsWide 在 Retina 缩放模式下返回的是**点**,不是像素
            // (真机实测 1800 而非 3600)。正确的像素/点比要用 CGDisplayMode 的
            // pixel_width / width。读不到就按 2x 兜底。
            let scale = CGDisplay::new(did)
                .display_mode()
                .map(|m| {
                    let (pw, w) = (m.pixel_width(), m.width());
                    if w > 0 { pw as f64 / w as f64 } else { 2.0 }
                })
                .filter(|s| s.is_finite() && *s > 0.1)
                .unwrap_or(2.0);
            let empty_cls = class(c"NSArray")?;
            let empty: *mut AnyObject = unsafe { msg_send![empty_cls, array] };
            let cls = class(c"SCContentFilter")?;
            let filter: *mut AnyObject = unsafe { msg_send![cls, alloc] };
            let filter: *mut AnyObject =
                unsafe { msg_send![filter, initWithDisplay: display, excludingWindows: empty] };
            if filter.is_null() {
                return Err("SCContentFilter(display) init failed".into());
            }
            let filter = Retained(filter);
            (filter, region_pt_size(region, bounds), scale)
        };

        // 配置:请求分辨率 = 原生像素收进 2800(zoom 缓存尺寸),SCK 内部完成缩放。
        let native_px = (pt_size.0 * scale, pt_size.1 * scale);
        let (req_w, req_h) = fit(native_px.0, native_px.1, FULL_MAX_DIM);
        let cfg_cls = class(c"SCStreamConfiguration")?;
        let cfg: *mut AnyObject = unsafe { msg_send![cfg_cls, new] };
        if cfg.is_null() {
            return Err("SCStreamConfiguration alloc failed".into());
        }
        let cfg = Retained(cfg);
        let _: () = unsafe { msg_send![cfg.0, setWidth: req_w] };
        let _: () = unsafe { msg_send![cfg.0, setHeight: req_h] };
        let _: () = unsafe { msg_send![cfg.0, setShowsCursor: false] };
        // 单窗口截图不带阴影(对齐 CLI 的 -o):阴影会在窗口四周加边距,破坏 px↔pt 映射。
        if unsafe {
            let responds: bool =
                msg_send![cfg.0, respondsToSelector: sel!(setIgnoreShadowsSingleWindow:)];
            responds
        } {
            let _: () = unsafe { msg_send![cfg.0, setIgnoreShadowsSingleWindow: true] };
        }
        // 区域截屏:sourceRect 用显示器本地坐标(点,top-left)。整屏(region=None)给全幅。
        if let Some((x, y, w, h)) = region {
            let (display_origin_x, display_origin_y) = display_origin_for(region);
            let rect = EncRect {
                x: x - display_origin_x,
                y: y - display_origin_y,
                w,
                h,
            };
            let _: () = unsafe { msg_send![cfg.0, setSourceRect: rect] };
        }

        // 一次性截图。
        let mgr = class(c"SCScreenshotManager")?;
        let (tx, rx) = std::sync::mpsc::sync_channel::<Result<RetainedImage, String>>(1);
        // block 参数用 *mut c_void(objc2 对裸 CF 指针类型无 Encode 实现),回调内再转
        // CGImageRef。
        let block = RcBlock::new(
            move |img: *mut std::ffi::c_void, error: *mut AnyObject| {
                let msg = if img.is_null() {
                    Err(unsafe { error_string(error) })
                } else {
                    unsafe { CFRetain(img as CFTypeRef) };
                    Ok(RetainedImage(img as CGImageRef))
                };
                let _ = tx.try_send(msg);
            },
        );
        let _: () = unsafe {
            msg_send![mgr, captureImageWithFilter: filter.0,
                      configuration: cfg.0,
                      completionHandler: &*block]
        };
        let img = rx
            .recv_timeout(CAPTURE_TIMEOUT)
            .map_err(|_| "SCScreenshotManager timed out".to_string())??;

        // CGImage → 两份 RGBA:full(zoom 缓存)与 view(标注视图)。
        // RetainedImage 的 +1 所有权转移给 CGImage 包装(其 Drop = CGImageRelease),
        // forget 原包装防止双重释放。
        let cg = unsafe { CGImage::from_ptr(img.0) };
        std::mem::forget(img);
        let (iw, ih) = (cg.width() as f64, cg.height() as f64);
        if iw < 2.0 || ih < 2.0 {
            return Err("SCK returned an empty image".into());
        }
        let full = draw_rgba(&cg, iw as usize, ih as usize)?;
        let (vw, vh) = fit(iw, ih, VIEW_MAX_DIM);
        let view = if (vw, vh) == (iw as usize, ih as usize) {
            full.clone()
        } else {
            draw_rgba(&cg, vw, vh)?
        };
        Ok(Frames { view, full })
    })
}

/// 区域(或整屏)的点尺寸。
fn region_pt_size(region: Option<(f64, f64, f64, f64)>, display_bounds: CGRect) -> (f64, f64) {
    match region {
        Some((_, _, w, h)) if w > 1.0 && h > 1.0 => (w, h),
        _ => (display_bounds.size.width, display_bounds.size.height),
    }
}

/// region 中心所在显示器的全局原点(找不到 → 主屏原点,通常 (0,0))。
fn display_origin_for(region: Option<(f64, f64, f64, f64)>) -> (f64, f64) {
    if let Some((x, y, w, h)) = region {
        let (cx, cy) = (x + w / 2.0, y + h / 2.0);
        if let Ok(ids) = CGDisplay::active_displays() {
            for id in ids {
                let b = CGDisplay::new(id).bounds();
                if cx >= b.origin.x
                    && cx < b.origin.x + b.size.width
                    && cy >= b.origin.y
                    && cy < b.origin.y + b.size.height
                {
                    return (b.origin.x, b.origin.y);
                }
            }
        }
    }
    let b = CGDisplay::main().bounds();
    (b.origin.x, b.origin.y)
}

/// 把 CGImage 画进 w×h 的 RGBA8 位图(设备 RGB,预乘 alpha——截图不透明,预乘无影响)。
fn draw_rgba(img: &CGImage, w: usize, h: usize) -> Result<image::RgbaImage, String> {
    const ALPHA_PREMULTIPLIED_LAST: u32 = 1; // kCGImageAlphaPremultipliedLast
    const BYTE_ORDER_32_BIG: u32 = 4 << 12; // kCGBitmapByteOrder32Big → 字节序 R,G,B,A
    let mut buf = vec![0u8; w * h * 4];
    {
        let space = CGColorSpace::create_device_rgb();
        let ctx = CGContext::create_bitmap_context(
            Some(buf.as_mut_ptr() as *mut _),
            w,
            h,
            8,
            w * 4,
            &space,
            ALPHA_PREMULTIPLIED_LAST | BYTE_ORDER_32_BIG,
        );
        // 缩放画质:High 走 Lanczos 级重采样,downscale 后小字仍可读(对齐旧管线的
        // Triangle 滤波质量)。
        ctx.set_interpolation_quality(
            core_graphics::context::CGInterpolationQuality::CGInterpolationQualityHigh,
        );
        ctx.draw_image(
            CGRect::new(&CGPoint::new(0.0, 0.0), &CGSize::new(w as f64, h as f64)),
            img,
        );
    }
    image::RgbaImage::from_raw(w as u32, h as u32, buf)
        .ok_or_else(|| "rgba buffer size mismatch".into())
}

#[cfg(test)]
mod tests {
    use super::fit;

    #[test]
    fn fit_never_upscales_and_caps_long_side() {
        assert_eq!(fit(700.0, 500.0, 1400), (700, 500));
        assert_eq!(fit(2800.0, 1400.0, 1400), (1400, 700));
        assert_eq!(fit(5120.0, 2880.0, 2800), (2800, 1575));
    }

    /// 真机冒烟(需本进程有 Screen Recording 授权):整屏 + 区域两条路径走通 SCK 全链路,
    /// 并验证产物非全黑。平时自动跳过;回归 SCK 改动时手动:
    /// `WAI_SCK_LIVE=1 cargo test -p wai-core --lib capture_sck -- --nocapture`
    #[test]
    fn live_sck_capture_smoke() {
        if std::env::var("WAI_SCK_LIVE").is_err() {
            return;
        }
        let full_screen = super::capture(None, None).expect("SCK full-screen capture failed");
        assert!(full_screen.view.width() <= 1400 && full_screen.view.height() <= 1400);
        assert!(full_screen.full.width() >= full_screen.view.width());
        assert!(
            full_screen
                .view
                .pixels()
                .any(|p| p.0[0] > 8 || p.0[1] > 8 || p.0[2] > 8),
            "capture is all-black — SCK pipeline broken?"
        );
        let region = super::capture(Some((100.0, 100.0, 600.0, 400.0)), None)
            .expect("SCK region capture failed");
        // 600×400 pt 的区域按 2x 采样应为 1200×800 上下(不同缩放比略有出入)。
        assert!(region.full.width() >= 600 && region.full.height() >= 400);
        eprintln!(
            "[live] full-screen view {}×{}, full {}×{}; region full {}×{}",
            full_screen.view.width(),
            full_screen.view.height(),
            full_screen.full.width(),
            full_screen.full.height(),
            region.full.width(),
            region.full.height()
        );
    }
}
