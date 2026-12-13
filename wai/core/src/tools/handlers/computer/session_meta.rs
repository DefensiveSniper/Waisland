//! 会话元数据持久化(金矿3)——computer 会话「可复盘、可统计」的锚点。
//!
//! 此前 computer 的会话状态全在内存,wai 一退出就什么都不剩:不知道上个会话在哪个 app
//! 卡住、不知道哪类任务错误率高。这里在每次动作后把累计状态写到
//! `~/.wai/computer-sessions/<session_id>/metadata.json`(整文件覆写,几百字节),包含:
//! 活跃 app、动作/变更/错误计数、最后一次错误、事件流路径。
//!
//! 写入时机:由 `computer.rs` 的 observe 钩子在**每个被记录的动作之后**调用(与事件流
//! 同源)。与事件流一样 best-effort:失败只 eprintln 一次,绝不影响动作。

use serde::Serialize;
use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;

use super::session_scope::ComputerScope;

/// 最后一次失败动作的快照。
#[derive(Serialize, Clone)]
struct LastError {
    action: String,
    reason: String,
    at: String,
}

/// 一个 session 的累计状态(进程内存,写盘时序列化)。
#[derive(Serialize)]
struct SessionMeta {
    schema: u32,
    session_id: String,
    thread_id: String,
    started_at: String,
    last_action_at: String,
    status: &'static str,
    /// 最近一次动作的目标 app(名字 + pid);None = 尚未绑定任何 app。
    active_app: Option<ActiveApp>,
    action_count: u64,
    mutating_action_count: u64,
    error_count: u64,
    last_error: Option<LastError>,
    /// 同 session 的事件流文件(便于复盘工具直接跳转)。
    event_stream_path: Option<String>,
}

#[derive(Serialize, Clone, PartialEq)]
struct ActiveApp {
    name: String,
    pid: i32,
}

fn registry() -> &'static Mutex<HashMap<String, SessionMeta>> {
    static REG: OnceLock<Mutex<HashMap<String, SessionMeta>>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(HashMap::new()))
}

/// 在一次动作完成后更新并落盘会话元数据。
///
/// * `app` —— 本次动作目标 app 的 (名字, pid),取不到就传 None(保留上次值)。
/// * `mutating` —— 是否「会改变屏幕状态」的动作(与 computer.rs 的 is_mutating 同源)。
/// * `error` —— 动作失败时的原因摘要;成功传 None。
pub(crate) fn on_action(
    scope: &ComputerScope,
    action: &str,
    mutating: bool,
    app: Option<(String, i32)>,
    error: Option<&str>,
) {
    if !super::flags::feature_enabled("session_meta", true) {
        return;
    }
    let Some(dir) = super::paths::session_dir(&scope.session_id) else {
        return;
    };
    let now = super::paths::now_iso();
    let json = {
        let mut g = registry().lock().unwrap();
        let meta = g
            .entry(scope.session_id.clone())
            .or_insert_with(|| SessionMeta {
                schema: 1,
                session_id: scope.session_id.clone(),
                thread_id: scope.thread_id.clone(),
                started_at: now.clone(),
                last_action_at: now.clone(),
                status: "active",
                active_app: None,
                action_count: 0,
                mutating_action_count: 0,
                error_count: 0,
                last_error: None,
                event_stream_path: super::paths::events_dir(&scope.session_id)
                    .map(|d| d.join("events.jsonl").to_string_lossy().into_owned()),
            });
        meta.thread_id = scope.thread_id.clone();
        meta.last_action_at = now.clone();
        meta.action_count += 1;
        if mutating {
            meta.mutating_action_count += 1;
        }
        if let Some((name, pid)) = app {
            meta.active_app = Some(ActiveApp { name, pid });
        }
        if let Some(reason) = error {
            meta.error_count += 1;
            meta.last_error = Some(LastError {
                action: action.to_string(),
                reason: super::event_stream::truncate(reason, 200),
                at: now,
            });
        }
        serde_json::to_string_pretty(meta).ok()
    };
    let Some(json) = json else { return };
    let write = || -> std::io::Result<()> {
        std::fs::create_dir_all(&dir)?;
        std::fs::write(dir.join("metadata.json"), format!("{json}\n"))
    };
    if let Err(e) = write() {
        static WARNED: AtomicBool = AtomicBool::new(false);
        if !WARNED.swap(true, Ordering::Relaxed) {
            eprintln!("[computer] session metadata 写入失败(后续不再提示): {e}");
        }
    }
}
