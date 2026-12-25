//! 可见虚拟光标的「旁路」上报。
//!
//! wai 的 computer 工具用 `post_to_pid` **静默**操控:真实光标从不移动、目标 app
//! 不被抢焦点。这是它相对 Codex Computer Use 的优势(零干扰),但代价是用户**看不见**
//! wai 在做什么。为补上这层可感知,我们在每次 GUI 动作发生时,把「这次点/拖/滚的目标
//! 屏幕坐标」旁路推给岛 UI,由岛画一个**纯展示**的虚拟光标叠层(不影响操控本身)。
//!
//! 传输刻意选最廉价、最解耦的方式:后台单线程 + 原始 TCP 写一个 localhost HTTP POST,
//! fire-and-forget。**不**引入异步运行时、**不**改动 app-server 的事件协议(那条路要新增
//! `EventMsg` 变体并波及 6 个 crate 的穷尽 match)。岛通过环境变量 `WAI_CURSOR_SINK`
//! 告知接收地址(形如 `http://127.0.0.1:8731/overlay/cursor`);未设置则整体 no-op,
//! 因此 headless / CI / 无岛 环境完全无副作用,core 也不知道对端是「岛」——只是个可选
//! 遥测 sink,保持了 core 与 UI 的解耦。

use std::io::Read;
use std::io::Write;
use std::net::TcpStream;
use std::net::ToSocketAddrs;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::mpsc::Sender;
use std::sync::mpsc::channel;
use std::time::Duration;

/// 每次上报附带的身份。岛是**多会话**的(每会话一个 bridge 子进程),而 sink 是全局
/// localhost 端点——没有 `thread` 就无从把状态/步骤归属到哪个会话的 UI。`app`/`pid` 让
/// 岛能显示「正在操作:<app>」,并在拿不到 windowId 时按 pid 兜底裁剪虚拟光标。
#[derive(Clone, Copy, Default)]
pub(crate) struct Ctx<'a> {
    pub(crate) thread: &'a str,
    pub(crate) app: Option<&'a str>,
    pub(crate) pid: Option<i32>,
    /// 本 turn 绑定的目标窗口 —— 岛按它锚定角标,而不是自己按 pid 猜最前窗口
    /// (按 pid 猜会漂到临时弹窗上,实测 Chrome 自带弹窗一出现角标就跟过去)。
    pub(crate) window: Option<u32>,
    /// 目标窗口的逻辑边框 (x, y, w, h),岛按它放光标锚点。
    pub(crate) frame: Option<(f64, f64, f64, f64)>,
    /// 来源 exec cell(嵌套调用时),岛据此把动作步挂到对应 exec 卡下;直调为 None。
    pub(crate) cell: Option<&'a str>,
    pub(super) history: Option<&'a super::step_history::StepHistory>,
}

/// 解析出的接收端(host/port/path)。
struct Target {
    host: String,
    port: u16,
    path: String,
}

/// 解析 `http://host:port/path` 形式的 sink 地址。容错:省略 scheme 也接受。
fn parse(url: &str) -> Option<Target> {
    let rest = url
        .strip_prefix("http://")
        .or_else(|| url.strip_prefix("https://"))
        .unwrap_or(url);
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse().ok()?),
        None => (authority.to_string(), 80u16),
    };
    if host.is_empty() {
        return None;
    }
    Some(Target {
        host,
        port,
        path: path.to_string(),
    })
}

/// 懒启动的后台发送通道:首次调用时读 `WAI_CURSOR_SINK`,解析成功才起一个工作线程。
/// 返回 `None` 表示未配置 sink —— 调用方据此直接 no-op。
fn sender() -> Option<&'static Sender<String>> {
    static TX: OnceLock<Option<Sender<String>>> = OnceLock::new();
    TX.get_or_init(|| {
        let url = std::env::var("WAI_CURSOR_SINK").ok()?;
        let target = parse(&url)?;
        let (tx, rx) = channel::<String>();
        std::thread::Builder::new()
            .name("wai-cursor-sink".to_string())
            .spawn(move || {
                // 串行消费:逐条 POST。localhost、fire-and-forget,失败即丢弃。
                while let Ok(body) = rx.recv() {
                    let _ = post(&target, &body);
                }
            })
            .ok()?;
        Some(tx)
    })
    .as_ref()
}

/// 向岛写一个极简 HTTP/1.1 POST(localhost),不解析响应。带写超时,避免卡死工作线程。
fn post(t: &Target, body: &str) -> std::io::Result<()> {
    let mut s = TcpStream::connect((t.host.as_str(), t.port))?;
    s.set_write_timeout(Some(Duration::from_millis(200)))?;
    let req = format!(
        "POST {} HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        t.path,
        t.host,
        t.port,
        body.len(),
        body
    );
    s.write_all(req.as_bytes())?;
    let _ = s.flush();
    Ok(())
}

/// 把一次动作的目标屏幕坐标(screen points,左上为原点 —— 与 AX 一致)+ 目标窗口
/// CGWindowID 推给岛。`window_id` 让岛把虚拟光标**裁剪到该窗口被前台窗口遮挡后的可见
/// 区域**(只在目标 app 上露出,绝不盖到用户正用的 app);读不到时省略该字段,岛退化
/// 为不裁剪。非阻塞:仅入队一个字符串,真正的网络发送在后台线程完成。`action` 来自固定
/// 的动作枚举(click/scroll/drag/…),仅含 `[a-z_]`,无需 JSON 转义。
pub(crate) fn emit(ctx: Ctx<'_>, action: &str, x: f64, y: f64, click_count: u32, window_id: Option<u32>) {
    let Some(tx) = sender() else {
        return;
    };
    let _ = tx.send(body_json(ctx, action, x, y, click_count, window_id, false));
}

#[derive(serde::Serialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum OverlayEvent<'a> {
    Step {
        owner_id: Option<&'a str>,
        step_id: String,
        completed_at_ms: i64,
        thread: &'a str,
        action: &'a str,
        app: Option<&'a str>,
        ok: bool,
        label: Option<String>,
        duration_ms: u64,
        input: String,
        output: String,
        image_path: Option<&'a str>,
        inline_image: bool,
        cell: Option<&'a str>,
    },
    Cell {
        thread: &'a str,
        cell: &'a str,
        call_id: &'a str,
        description: Option<&'a str>,
        source: &'a str,
    },
    CellEnd {
        thread: &'a str,
        cell: &'a str,
        ok: bool,
        output: Option<&'a str>,
    },
    Nested {
        thread: &'a str,
        cell: &'a str,
        call_id: &'a str,
        tool: &'a str,
    },
    Progress {
        thread: &'a str,
        cell: &'a str,
        text: &'a str,
    },
    Status {
        thread: &'a str,
        text: &'a str,
    },
}

fn send_event(event: &OverlayEvent<'_>) {
    if let Some(tx) = sender()
        && let Ok(body) = serde_json::to_string(&event)
    {
        let _ = tx.send(body);
    }
}

pub(super) fn emit_step(
    ctx: Ctx<'_>,
    args: &super::ComputerArgs,
    ok: bool,
    label: Option<&str>,
    duration_ms: u64,
    output: &str,
    image_path: Option<&str>,
) {
    if ctx.history.is_none() && sender().is_none() {
        return;
    }
    let mut event = step_event(ctx, args, ok, label, duration_ms, output, image_path);
    // 实时图片使用绝对路径，持久记录只存文件名，随会话迁移。
    send_event(&event);
    if let Some(history) = ctx.history {
        if let OverlayEvent::Step { image_path, .. } = &mut event {
            *image_path = image_path.and_then(|path| std::path::Path::new(path).file_name()?.to_str());
        }
        if let Ok(body) = serde_json::to_string(&event)
            && let Err(error) = history.append(&body)
        {
            tracing::warn!(%error, "failed to save computer step");
        }
    }
}

fn step_event<'a>(
    ctx: Ctx<'a>,
    args: &'a super::ComputerArgs,
    ok: bool,
    label: Option<&str>,
    duration_ms: u64,
    output: &str,
    image_path: Option<&'a str>,
) -> OverlayEvent<'a> {
    let mut input = serde_json::to_value(args).unwrap_or_default();
    if let Some(fields) = input.as_object_mut() {
        fields.retain(|key, value| !value.is_null() && !(key == "include_vision" && value == false));
    }
    // 旁路绕过常规事件脱敏，先替换凭证再截断，避免暴露凭证前缀。
    let clean = |text: &str| {
        let scrubbed = crate::tools::credential_vault::scrub_text(ctx.thread, text);
        scrubbed.as_deref().unwrap_or(text).chars().take(20_000).collect::<String>()
    };
    OverlayEvent::Step {
        owner_id: ctx.history.map(|history| history.owner_id.as_str()),
        step_id: format!("cu-{}", uuid::Uuid::new_v4()),
        completed_at_ms: chrono::Utc::now().timestamp_millis(),
        thread: ctx.thread,
        action: &args.action,
        app: ctx.app,
        ok,
        label: label.map(clean),
        cell: ctx.cell,
        duration_ms,
        input: clean(&input.to_string()),
        output: clean(output),
        // 批量子动作的截图只属于步骤详情，单次观察另有聊天图片事件。
        inline_image: image_path.is_some() && !args.in_batch,
        image_path,
    }
}

/// cell 启动映射(kind=cell):把 cell_id 归属到发起它的 exec 工具调用(call_id),
/// 并携带 pragma description——岛据此建「exec 卡 ↔ cell」索引,免去解析结果文本。
pub(crate) fn emit_cell(
    thread: &str,
    cell: &str,
    call_id: &str,
    description: Option<&str>,
    source: &str,
) {
    send_event(&OverlayEvent::Cell {
        thread,
        cell,
        call_id,
        description,
        source,
    });
}

/// cell 终态(kind=cellEnd):岛据此把父行从「进行中」落定并回填输出。实时链没有别的
/// 终态信号 —— 外层 exec 不产出 thread item,输出也只能从这里带。
pub(crate) fn emit_cell_end(thread: &str, cell: &str, ok: bool, output: Option<&str>) {
    send_event(&OverlayEvent::CellEnd {
        thread,
        cell,
        ok,
        output,
    });
}

/// 嵌套调用归属(kind=nested):cell 内每次工具调用发一条,把该调用的 call_id 绑到 cell。
/// 实时链只有嵌套调用会产出 thread item(外层 exec 不发 EventMsg),岛靠这条把子行挂到父行。
pub(crate) fn emit_nested(thread: &str, cell: &str, call_id: &str, tool: &str) {
    send_event(&OverlayEvent::Nested {
        thread,
        cell,
        call_id,
        tool,
    });
}

/// exec 程序自述进度(kind=progress):岛把它渲染成对应 exec 卡下的叙事行;不进模型上下文。
pub(crate) fn emit_progress(thread: &str, cell: &str, text: &str) {
    send_event(&OverlayEvent::Progress { thread, cell, text });
}

/// 一句状态文字(kind=status):岛把它显示在会话的实时状态行上,不进模型上下文。
pub(crate) fn emit_status(thread: &str, text: &str) {
    send_event(&OverlayEvent::Status { thread, text });
}

/// 会话活跃心跳(fire-and-forget,无坐标):任何 computer 动作(含 get_app_state 等只读)
/// 都发一发,驱动岛的「雾幕」层出现/维持——用户由此知道 wai 正在操作屏幕。
pub(crate) fn emit_state(ctx: Ctx<'_>) {
    let Some(tx) = sender() else {
        return;
    };
    let body = serde_json::json!({
        "action": "state",
        "thread": ctx.thread,
        "app": ctx.app,
        "pid": ctx.pid,
        "targetWindowId": ctx.window,
        "targetFrame": ctx.frame.map(|(x, y, w, h)| [x, y, w, h]),
    });
    let _ = tx.send(body.to_string());
}

/// 「光标先行」节拍是否启用(fork 自 Codex 的 travel-then-act 观感):动作前先让岛把
/// 虚拟光标滑到目标,岛回 ACK 后才真正落点——人能看着它操作,而不是点完光标才追过去。
/// env `WAI_CURSOR_PACING=0` 或 flags `[feature] cursor_pacing=false` 关闭。
pub(crate) fn pacing_enabled() -> bool {
    if matches!(
        std::env::var("WAI_CURSOR_PACING").as_deref(),
        Ok("0") | Ok("false")
    ) {
        return false;
    }
    super::flags::feature_enabled("cursor_pacing", true)
}

/// 阻塞式发送:body 带 `"paced":true`,岛在虚拟光标滑到位后才回 200,本函数等到响应
/// (或超时)再返回。整体预算约 1s(连接 ≤120ms + 等待 ≤900ms);连接失败/超时/未配置
/// sink 一律立即放行 —— 观感层永远不能拖垮或卡死动作本身。岛侧若光标开关是关的,会
/// 立即回 200,此路径只多花一次 localhost 往返(~2ms),无需内核感知开关状态。
pub(crate) fn emit_paced(
    ctx: Ctx<'_>,
    action: &str,
    x: f64,
    y: f64,
    click_count: u32,
    window_id: Option<u32>,
) {
    let Some(t) = target() else {
        return;
    };
    let body = body_json(ctx, action, x, y, click_count, window_id, true);
    let _ = post_and_wait(t, &body);
}

/// 同步请求用的接收端(阻塞式路径共用;异步队列那条在 `sender` 里自己解析)。
fn target() -> Option<&'static Target> {
    static TARGET: OnceLock<Option<Target>> = OnceLock::new();
    TARGET
        .get_or_init(|| std::env::var("WAI_CURSOR_SINK").ok().and_then(|u| parse(&u)))
        .as_ref()
}

/// computer 闸:每个动作前问岛这会儿能不能用 computer。岛同一时刻只让一个会话用,别的会话
/// 正在用时回 409,这里返回 Err(持有者的会话名)。同一 turn 拿到过许可就不再问 —— 岛到
/// turn 结束才放闸。未配置 sink、连不上、超时一律放行:没有岛就没有要争的光标。
pub(crate) fn acquire_lease(thread: &str, turn: &str) -> Result<(), String> {
    static GRANTED: Mutex<Option<(String, String)>> = Mutex::new(None);
    let granted = |g: &Option<(String, String)>| {
        g.as_ref().is_some_and(|(th, tu)| th == thread && tu == turn)
    };
    if granted(&GRANTED.lock().unwrap()) {
        return Ok(());
    }
    let Some(t) = target() else {
        return Ok(());
    };
    let body = serde_json::json!({ "kind": "lease", "thread": thread }).to_string();
    match request(t, &body) {
        Ok((200, _)) => {
            *GRANTED.lock().unwrap() = Some((thread.to_string(), turn.to_string()));
            Ok(())
        }
        Ok((409, resp)) => Err(serde_json::from_str::<serde_json::Value>(&resp)
            .ok()
            .and_then(|v| v.get("holder")?.as_str().map(str::to_string))
            .unwrap_or_default()),
        _ => Ok(()),
    }
}

/// 同步 POST,读完整个响应(岛回完即关连接),返回状态码与正文。
fn request(t: &Target, body: &str) -> std::io::Result<(u16, String)> {
    let addr = (t.host.as_str(), t.port)
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "no addr"))?;
    let mut s = TcpStream::connect_timeout(&addr, Duration::from_millis(120))?;
    s.set_write_timeout(Some(Duration::from_millis(200)))?;
    s.set_read_timeout(Some(Duration::from_millis(1500)))?;
    let req = format!(
        "POST {} HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        t.path,
        t.host,
        t.port,
        body.len(),
        body
    );
    s.write_all(req.as_bytes())?;
    let _ = s.flush();
    let mut raw = Vec::new();
    s.read_to_end(&mut raw)?;
    let text = String::from_utf8_lossy(&raw);
    let status = text
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "no status"))?;
    let body = text.split_once("\r\n\r\n").map(|(_, b)| b.to_string()).unwrap_or_default();
    Ok((status, body))
}

fn body_json(
    ctx: Ctx<'_>,
    action: &str,
    x: f64,
    y: f64,
    click_count: u32,
    window_id: Option<u32>,
    paced: bool,
) -> String {
    // 字段可缺省:windowId 为 None 时岛改按 pid 兜底裁剪;两者都没有才不裁剪。
    // app 名/标签可能含引号或非 ASCII,统一交给 serde 序列化,不手拼 JSON。
    serde_json::json!({
        "action": action,
        "x": (x * 10.0).round() / 10.0,
        "y": (y * 10.0).round() / 10.0,
        "clickCount": click_count.max(1),
        "windowId": window_id,
        "paced": paced,
        "thread": ctx.thread,
        "app": ctx.app,
        "pid": ctx.pid,
        "targetWindowId": ctx.window,
    })
    .to_string()
}

/// 同步 POST 并等响应头(岛滑完光标才回)。调用线程本就在 spawn_blocking 的动作线程上,
/// 阻塞 ≤1s 可接受。
fn post_and_wait(t: &Target, body: &str) -> std::io::Result<()> {
    let addr = (t.host.as_str(), t.port)
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "no addr"))?;
    let mut s = TcpStream::connect_timeout(&addr, Duration::from_millis(120))?;
    s.set_write_timeout(Some(Duration::from_millis(200)))?;
    s.set_read_timeout(Some(Duration::from_millis(900)))?;
    let req = format!(
        "POST {} HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        t.path,
        t.host,
        t.port,
        body.len(),
        body
    );
    s.write_all(req.as_bytes())?;
    let _ = s.flush();
    // 读到响应头结束(或超时/EOF)即算 ACK;不解析状态码——岛只会在动画完成后才回。
    let mut buf = [0u8; 512];
    let mut seen = Vec::with_capacity(512);
    loop {
        match s.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                seen.extend_from_slice(&buf[..n]);
                if seen.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::OverlayEvent;
    use super::parse;

    #[test]
    fn overlay_wire_contract() {
        let thread = "t";
        let cell = "c";
        let call_id = "a";
        let click = serde_json::from_str(r#"{"action":"click","element_index":"17"}"#).unwrap();
        let read = serde_json::from_str(
            r#"{"action":"get_app_state","app":"RoxyChrome","disable_diff":true}"#,
        ).unwrap();
        let root = tempfile::tempdir().unwrap();
        let history = super::super::step_history::StepHistory::at(&root.path().join("test.jsonl"), "turn", call_id.into()).unwrap();
        let ctx = super::Ctx { thread, cell: Some(cell), history: Some(&history), ..Default::default() };
        let events = [
            OverlayEvent::Cell {
                thread,
                cell,
                call_id,
                description: None,
                source: "run()",
            },
            OverlayEvent::Nested {
                thread,
                cell,
                call_id: "b",
                tool: "read",
            },
            super::step_event(ctx, &click, false, None, 443, "missing element", None),
            super::step_event(
                super::Ctx { app: Some("RoxyChrome"), ..ctx },
                &read,
                true,
                None,
                842,
                "App: RoxyChrome\n[1] Window",
                Some("/tmp/state.jpg"),
            ),
            OverlayEvent::Progress {
                thread,
                cell,
                text: "working",
            },
            OverlayEvent::Status {
                thread,
                text: "ready",
            },
            OverlayEvent::CellEnd {
                thread,
                cell,
                ok: true,
                output: Some("done"),
            },
        ];
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../../../Tests/Contracts/overlay.json"
        ))
        .unwrap();
        let mut actual = serde_json::to_value(events).unwrap();
        for i in [2, 3] {
            assert!(actual[i]["stepId"].as_str().unwrap().starts_with("cu-"));
            assert!(actual[i]["completedAtMs"].as_i64().unwrap() > 0);
            actual[i]["stepId"] = fixture[i]["stepId"].clone();
            actual[i]["completedAtMs"] = fixture[i]["completedAtMs"].clone();
        }
        assert_eq!(actual, fixture);
        let mut batch_read = read;
        batch_read.in_batch = true;
        let batch = super::step_event(ctx, &batch_read, true, None, 42, "tree", Some("state.jpg"));
        let row = serde_json::to_value(batch).unwrap();
        assert_eq!(row["inlineImage"], false);
        assert_eq!(row["imagePath"], "state.jpg");
        assert_eq!(row["input"], fixture[3]["input"]);
        super::emit_step(ctx, &click, false, None, 443, "missing element", None);
        super::emit_step(ctx, &batch_read, true, None, 42, "tree", Some("/tmp/state.jpg"));
        let saved = std::fs::read_to_string(root.path().join("test.computer/turn.steps")).unwrap();
        let mut lines = saved.lines();
        let row: serde_json::Value = serde_json::from_str(lines.next().unwrap()).unwrap();
        let shot: serde_json::Value = serde_json::from_str(lines.next().unwrap()).unwrap();
        assert_eq!(shot["imagePath"], "state.jpg");
        assert_eq!(shot["inlineImage"], false);
        assert_eq!(row["ownerId"], call_id);
        assert_eq!(row["input"], fixture[2]["input"]);
        assert_eq!(row["durationMs"], 443);
    }

    #[test]
    fn parses_full_url() {
        let t = parse("http://127.0.0.1:8731/overlay/cursor").unwrap();
        assert_eq!(t.host, "127.0.0.1");
        assert_eq!(t.port, 8731);
        assert_eq!(t.path, "/overlay/cursor");
    }

    /// paced ACK 语义:岛延迟回 200 时,post_and_wait 必须等到响应才返回(而非发完就走)。
    /// 用进程内 TcpListener 模拟岛:收到请求后憋 250ms 再回,断言调用侧至少等了这么久。
    #[test]
    fn post_and_wait_blocks_until_island_acks() {
        use std::io::Read;
        use std::io::Write;
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = s.read(&mut buf); // 吃掉请求(单包足够:请求 <2KB)
            std::thread::sleep(std::time::Duration::from_millis(250));
            let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}");
        });
        let t = super::Target {
            host: "127.0.0.1".into(),
            port,
            path: "/overlay/cursor".into(),
        };
        let started = std::time::Instant::now();
        super::post_and_wait(&t, "{\"action\":\"click\",\"paced\":true}").unwrap();
        assert!(
            started.elapsed() >= std::time::Duration::from_millis(240),
            "returned before island ACK: {:?}",
            started.elapsed()
        );
    }

    /// 无人监听(岛未启动):必须快速失败放行,不能把动作卡满超时预算。
    #[test]
    fn post_and_wait_fails_fast_when_island_down() {
        // 绑定后立刻 drop → 该端口大概率无监听;connect 会立即被拒。
        let port = {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let t = super::Target {
            host: "127.0.0.1".into(),
            port,
            path: "/".into(),
        };
        let started = std::time::Instant::now();
        let _ = super::post_and_wait(&t, "{}");
        assert!(
            started.elapsed() < std::time::Duration::from_millis(500),
            "should fail fast, took {:?}",
            started.elapsed()
        );
    }
}
