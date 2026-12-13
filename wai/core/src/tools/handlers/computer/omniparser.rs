//! OmniParser 视觉兜底客户端 —— 无 AX 树时的「设计 B」传感器替换。
//!
//! **动机**(见 docs/codex-computer-use-reverse-engineering.md 与实测):wai 的落点精度是
//! AX 树质量的函数——AX 好(Chrome/Apple Music)时走 Set-of-Marks「点几号」,0% 坐标回退、
//! 很准;AX 空/烂(QQ/微信/网易云/Claude 桌面版)时没有可标号的元素,只能退回「让主模型
//! 从截图瞪像素坐标」,通用模型不擅长,于是乱点。
//!
//! 本模块把「瞪像素」这一步换成一个**本地视觉解析器**:截图发给 OmniParser sidecar
//! (YOLO 图标检测 + 可选 OCR),它返回一屏「能点的区域」的框;computer.rs 据此合成
//! **纯坐标点击元素**(无 AX 引用,只有屏幕中心点)注入快照,于是这些视觉目标也进
//! Set-of-Marks、也能被 `element_index` 点击——把设计 B 在无 AX 的 app 上继续跑下去。
//!
//! **边界纪律(务必守住「做好回退」)**:
//! - 纯**兜底增强**,不改变有 AX 时的任何行为;只在 AX 标号稀少时才尝试。
//! - 全**best-effort**:sidecar 没起 / 连不上 / 超时 / 解析失败 → 一律返回空,调用方
//!   照旧走「主模型看截图」的老路。连接用极短超时,sidecar 没起时几乎零成本。
//! - 零新增第三方依赖:手写最小 HTTP/1.1(std TcpStream),只依赖已有的 serde_json。
//!
//! 开关:env `WAI_OMNIPARSER=0` 关闭;`WAI_OMNIPARSER_URL=host:port` 覆盖地址
//! (默认 `127.0.0.1:8791`)。稀疏阈值见 computer-flags 的 `omniparser_min_marks`(默认 8)。

use std::io::Read;
use std::io::Write;
use std::net::TcpStream;
use std::net::ToSocketAddrs;
use std::time::Duration;

/// 视觉检测到的一个可点区域。坐标是相对所发送图像的**归一化** [0,1] 值
/// (x1,y1)=左上,(x2,y2)=右下——归一化后调用方只需窗口 region 即可换算屏幕点,
/// 无需知道图像像素尺寸。
#[derive(Clone)]
pub(crate) struct VisionBox {
    pub nx1: f64,
    pub ny1: f64,
    pub nx2: f64,
    pub ny2: f64,
    /// OCR 文本或图标描述(可空);用于给模型的标号加可读标签。
    pub label: String,
    /// "icon" | "text"(仅用于标签展示,逻辑不依赖)。
    pub kind: String,
}

/// 总开关:`WAI_OMNIPARSER=0`/`false` 关闭。默认开——但"开"只意味着"稀疏时尝试连一下",
/// sidecar 没起就连不上、立即回退,零副作用。
pub(crate) fn enabled() -> bool {
    !matches!(
        std::env::var("WAI_OMNIPARSER").as_deref(),
        Ok("0") | Ok("false") | Ok("no")
    )
}

/// sidecar 地址(`host:port`),默认 `127.0.0.1:8791`。
fn endpoint() -> String {
    std::env::var("WAI_OMNIPARSER_URL").unwrap_or_else(|_| "127.0.0.1:8791".to_string())
}

/// 把一张 PNG 截图发给 sidecar 解析,返回归一化可点框。任何失败 → `None`(回退)。
///
/// 连接超时很短(150ms):sidecar 没起时 localhost 上 connect 立即被拒,几乎不拖慢
/// get_app_state;读超时给足(默认 4s)以容忍首帧模型推理。
pub(crate) fn parse(png: &[u8]) -> Option<Vec<VisionBox>> {
    if !enabled() {
        return None;
    }
    // 命中缓存时这段会是 ~0ms,分帧日志里据此区分「跑了 sidecar」与「复用上次」。
    let _t = super::timing::start("vision_parse_ms");
    // 缓存:字节完全一致的截图(模型没动作、同屏重复读)→ 直接复用上次解析,省掉 sidecar 的
    // OCR(实测 ~1.5s 大头)。**精确哈希 → 无假命中**;近似屏(有细微像素差)只是不命中、退回
    // 重解,绝不会把别的屏的框串过来。
    let h = hash_png(png);
    {
        let g = cache().lock().unwrap();
        if let Some((ch, boxes)) = g.as_ref()
            && *ch == h
        {
            return Some(boxes.clone());
        }
    }
    let boxes = parse_uncached(png)?;
    if let Ok(mut g) = cache().lock() {
        *g = Some((h, boxes.clone()));
    }
    Some(boxes)
}

fn hash_png(png: &[u8]) -> u64 {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::Hasher;
    let mut h = DefaultHasher::new();
    h.write(png);
    h.finish()
}

/// 上一张成功解析的截图哈希 + 其框(单槽即可:computer 一次只读一屏)。
fn cache() -> &'static std::sync::Mutex<Option<(u64, Vec<VisionBox>)>> {
    static C: std::sync::OnceLock<std::sync::Mutex<Option<(u64, Vec<VisionBox>)>>> =
        std::sync::OnceLock::new();
    C.get_or_init(|| std::sync::Mutex::new(None))
}

/// 实际发 HTTP 给 sidecar 解析(无缓存)。
fn parse_uncached(png: &[u8]) -> Option<Vec<VisionBox>> {
    let addr = endpoint();
    let sock = addr.to_socket_addrs().ok()?.next()?;
    let mut stream = TcpStream::connect_timeout(&sock, Duration::from_millis(150)).ok()?;
    stream
        .set_read_timeout(Some(Duration::from_millis(read_timeout_ms())))
        .ok()?;
    stream.set_write_timeout(Some(Duration::from_secs(2))).ok()?;

    // 最小 HTTP/1.1 POST。`Connection: close` → 服务器发完即断,客户端读到 EOF 收尾。
    let req_head = format!(
        "POST /parse HTTP/1.1\r\nHost: {addr}\r\nContent-Type: image/png\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        png.len()
    );
    stream.write_all(req_head.as_bytes()).ok()?;
    stream.write_all(png).ok()?;
    stream.flush().ok()?;

    let mut buf = Vec::with_capacity(16 * 1024);
    stream.take(4 * 1024 * 1024).read_to_end(&mut buf).ok()?; // 上限 4MB,防异常大响应
    // 拆 header/body:找第一个 \r\n\r\n。
    let sep = buf.windows(4).position(|w| w == b"\r\n\r\n")?;
    let body = &buf[sep + 4..];
    parse_body(body)
}

fn read_timeout_ms() -> u64 {
    // OCR(easyocr CPU)首帧+推理可达数秒~十几秒,4s 会把每次 parse 都读超时→静默空转
    // (实测症结)。给足上限;真实延迟由 sidecar 侧预热+降采样压到 2-3s,超时只作安全天花板。
    std::env::var("WAI_OMNIPARSER_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(20000)
}

/// 解析响应体 JSON:`{"boxes":[{"bbox":[nx1,ny1,nx2,ny2],"label":"..","kind":"icon"}]}`。
/// 坐标做防御性 clamp 到 [0,1] 并丢弃退化框。
fn parse_body(body: &[u8]) -> Option<Vec<VisionBox>> {
    let v: serde_json::Value = serde_json::from_slice(body).ok()?;
    let arr = v.get("boxes")?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for b in arr {
        let bb = b.get("bbox").and_then(|x| x.as_array())?;
        if bb.len() != 4 {
            continue;
        }
        let c = |i: usize| bb[i].as_f64().unwrap_or(-1.0);
        let (nx1, ny1, nx2, ny2) = (c(0), c(1), c(2), c(3));
        if [nx1, ny1, nx2, ny2].iter().any(|v| *v < 0.0 || *v > 1.0) {
            continue; // 非归一化或越界 → 丢弃(与 computer.rs 的 region 换算约定不符)
        }
        if nx2 - nx1 < 0.002 || ny2 - ny1 < 0.002 {
            continue; // 退化/过小
        }
        out.push(VisionBox {
            nx1,
            ny1,
            nx2,
            ny2,
            label: b
                .get("label")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .chars()
                .take(60)
                .collect(),
            kind: b
                .get("kind")
                .and_then(|x| x.as_str())
                .unwrap_or("icon")
                .to_string(),
        });
    }
    (!out.is_empty()).then_some(out)
}
