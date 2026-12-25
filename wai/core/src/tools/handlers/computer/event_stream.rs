//! 动作事件流 MVP(宝藏图里的「最大金矿」第一阶段)。
//!
//! Codex Computer Use 把窗口/鼠标/键盘/AX 通知写成 `events.jsonl` 持续证据流;wai 第一
//! 阶段**只记录 wai 自己发出的 computer 动作**(不做全局 CGEventTap、不录用户输入——
//! 零新增权限、零隐私面扩张),即可支撑:失败动作的事后诊断、任务复盘、按 app 统计
//! 成功率,并为后续 Record→Replay 与 Skysight-lite 提供地基。
//!
//! 落盘布局:
//! ```text
//! ~/.wai/computer-events/<session_id>/
//!   metadata.json     会话锚点(session/thread id、开始时间、schema 版本)
//!   events.jsonl      逐事件一行 JSON(append-only)
//! ```
//!
//! 事件 schema(单行示例,字段顺序不保证):
//! ```json
//! {"ts":"2026-06-12T14:00:00.000+08:00","seq":3,"type":"mouse.click","source":"wai.computer",
//!  "session":"…","thread":"…","turn":"…","app":"Music","pid":1234,"element_index":42,
//!  "role":"AXButton","label":"播放","x":300.0,"y":420.0,"detail":null,
//!  "ok":true,"result":"activated element 42 via AX (AXPress)","duration_ms":86}
//! ```
//!
//! 一切失败都吞掉(只 eprintln 一次)——记录绝不能反过来弄坏动作。

use std::collections::HashMap;
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::SystemTime;

const COMPUTER_EVENTS_RETENTION: Duration = Duration::from_secs(14 * 24 * 3600);

use super::session_scope::ComputerScope;

/// 动作名 → 事件类型。返回 `None` 的动作(纯读缓存快照的 find/inspect/zoom、容器 batch、
/// list_apps)不记录——它们不改变屏幕状态,记了只有噪声。
pub(crate) fn event_type(action: &str) -> Option<&'static str> {
    Some(match action {
        "get_app_state" => "state.read",
        "click" => "mouse.click",
        "scroll" => "mouse.scroll",
        "drag" => "mouse.drag",
        "type_text" => "keyboard.text_input",
        "press_key" => "keyboard.shortcut",
        "set_value" => "ax.set_value",
        "select_text" => "ax.select_text",
        "perform_secondary_action" => "ax.action",
        "select_menu" => "ax.menu",
        "window" => "ax.window",
        // 元素失效自愈(refetch.rs 触发,with_entry 上报)。
        "refetch" => "element.refetched",
        // 截图被形状闸拒掉(get_app_state 内部上报,带捕获面像素尺寸与窗口逻辑尺寸)。
        "capture_rejected" => "capture.rejected",
        _ => return None,
    })
}

/// 一条事件的目标上下文(动作发生在哪个 app 的哪个元素/坐标上)。
#[derive(Default)]
pub(crate) struct EventCtx {
    pub(crate) app: Option<String>,
    pub(crate) pid: Option<i32>,
    pub(crate) element_index: Option<usize>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    pub(crate) x: Option<f64>,
    pub(crate) y: Option<f64>,
    /// 动作参数摘要(type_text 的文本预览、press_key 的组合键、scroll 的方向页数…)。
    pub(crate) detail: Option<String>,
    /// 管线分帧(get_app_state 的 settle/AX 遍历/截图/编码…),见 `timing` 模块。
    pub(crate) timings: Option<serde_json::Value>,
    /// 执行回执与 AX 观察使用相同的字段契约。
    pub(crate) execution: Option<&'static str>,
    pub(crate) value_verified: Option<bool>,
    pub(crate) effect: Option<&'static str>,
    pub(crate) effect_scope: Option<&'static str>,
    pub(crate) changes: Option<serde_json::Value>,
    pub(crate) path: Option<&'static str>,
}

/// 每个 session 的事件序号(进程内单调;跨进程重启从 0 重来,以 ts 区分)。
fn seq_counters() -> &'static Mutex<HashMap<String, u64>> {
    static SEQ: OnceLock<Mutex<HashMap<String, u64>>> = OnceLock::new();
    SEQ.get_or_init(|| Mutex::new(HashMap::new()))
}

/// 组装一行事件 JSON——纯函数,便于单测。
#[allow(clippy::too_many_arguments)]
fn build_line(
    ts: &str,
    seq: u64,
    event_type: &str,
    scope: &ComputerScope,
    ctx: &EventCtx,
    ok: bool,
    result: &str,
    duration_ms: u64,
) -> String {
    let v = serde_json::json!({
        "ts": ts,
        "seq": seq,
        "type": event_type,
        "source": "wai.computer",
        "session": scope.session_id,
        "thread": scope.thread_id,
        "turn": scope.turn_id,
        "app": ctx.app,
        "pid": ctx.pid,
        "element_index": ctx.element_index,
        "role": ctx.role,
        "label": ctx.label,
        "x": ctx.x,
        "y": ctx.y,
        "detail": ctx.detail,
        "ok": ok,
        "execution": ctx.execution,
        "value_verified": ctx.value_verified,
        "effect": ctx.effect,
        "effect_scope": ctx.effect_scope,
        "changes": ctx.changes,
        "path": ctx.path,
        "result": truncate(result, 200),
        "duration_ms": duration_ms,
        "timings": ctx.timings,
    });
    v.to_string()
}

/// 记录一条动作事件(best-effort)。`action` 不在映射表内则直接 no-op。
pub(crate) fn record(
    scope: &ComputerScope,
    action: &str,
    ctx: EventCtx,
    ok: bool,
    result: &str,
    duration_ms: u64,
) {
    let Some(event_type) = event_type(action) else {
        return;
    };
    // 结果文字里可能回显输入的内容:凭证原文换回占位符再落盘
    let scrubbed = crate::tools::credential_vault::scrub_text(&scope.thread_id, result);
    let result = scrubbed.as_deref().unwrap_or(result);
    if !super::flags::feature_enabled("event_stream", true) {
        return;
    }
    let Some(dir) = super::paths::events_dir(&scope.session_id) else {
        return;
    };
    // 每进程首次写入时顺手清理 14 天前的旧事件目录，避免动作事件目录无界增长。
    static PRUNED: OnceLock<()> = OnceLock::new();
    PRUNED.get_or_init(|| {
        if let Some(root) = dir.parent() {
            let _ = prune_expired_sessions(
                root,
                Some(&dir),
                SystemTime::now(),
                COMPUTER_EVENTS_RETENTION,
            );
        }
    });
    let seq = {
        let mut g = seq_counters().lock().unwrap();
        let c = g.entry(scope.session_id.clone()).or_insert(0);
        let cur = *c;
        *c += 1;
        cur
    };
    let ts = super::paths::now_iso();
    let line = build_line(&ts, seq, event_type, scope, &ctx, ok, result, duration_ms);

    let write = || -> std::io::Result<()> {
        std::fs::create_dir_all(&dir)?;
        // 首条事件时写会话锚点 metadata.json(后续事件不再重写)。
        let meta_path = dir.join("metadata.json");
        if seq == 0 || !meta_path.exists() {
            let meta = serde_json::json!({
                "schema": 2,
                "session_id": scope.session_id,
                "thread_id": scope.thread_id,
                "started_at": ts,
                "source": "wai.computer",
                "scope": "wai 自身动作(MVP;不含用户输入监听)",
            });
            std::fs::write(&meta_path, format!("{meta:#}\n"))?;
        }
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join("events.jsonl"))?;
        f.write_all(line.as_bytes())?;
        f.write_all(b"\n")?;
        Ok(())
    };
    if let Err(e) = write() {
        // 只抱怨一次,避免刷屏;事件流是旁路,失败不影响动作。
        static WARNED: AtomicBool = AtomicBool::new(false);
        if !WARNED.swap(true, Ordering::Relaxed) {
            eprintln!("[computer] event stream 写入失败(后续不再提示): {e}");
        }
    }
}

/// 删除超过保留期的旧 session 目录；跳过当前活动目录与读取失败项。
pub(crate) fn prune_expired_sessions(
    root: &Path,
    skip_dir: Option<&Path>,
    now: SystemTime,
    max_age: Duration,
) -> usize {
    let Ok(entries) = std::fs::read_dir(root) else {
        return 0;
    };
    let mut removed = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() || skip_dir.is_some_and(|skip| skip == path) {
            continue;
        }
        let mtime = std::fs::metadata(path.join("events.jsonl"))
            .or_else(|_| std::fs::metadata(&path))
            .and_then(|meta| meta.modified())
            .ok();
        let Some(mtime) = mtime else {
            continue;
        };
        let expired = now.duration_since(mtime).is_ok_and(|age| age > max_age);
        if expired && std::fs::remove_dir_all(&path).is_ok() {
            removed += 1;
        }
    }
    removed
}

/// 文本截断(字符级,避免把 UTF-8 截坏)。
pub(crate) fn truncate(s: &str, max: usize) -> String {
    let s = s.replace('\n', " ");
    if s.chars().count() <= max {
        s
    } else {
        let cut: String = s.chars().take(max).collect();
        format!("{cut}…")
    }
}

#[cfg(test)]
mod tests {
    use super::super::session_scope::ComputerScope;
    use super::EventCtx;
    use super::build_line;
    use super::event_type;
    use super::truncate;

    fn scope_for_tests(session: &str, thread: &str, turn: &str) -> ComputerScope {
        ComputerScope {
            history: None,
            code_mode_cell: None,
            code_first: false,
            session_id: session.to_string(),
            thread_id: thread.to_string(),
            turn_id: turn.to_string(),
        }
    }

    #[test]
    fn read_only_actions_are_skipped() {
        assert_eq!(event_type("find_elements"), None);
        assert_eq!(event_type("inspect_element"), None);
        assert_eq!(event_type("zoom"), None);
        assert_eq!(event_type("batch"), None);
        assert_eq!(event_type("list_apps"), None);
        assert_eq!(event_type("click"), Some("mouse.click"));
        assert_eq!(event_type("get_app_state"), Some("state.read"));
    }

    #[test]
    fn line_is_valid_json_with_expected_fields() {
        let scope = scope_for_tests("s1", "t1", "turn1");
        let ctx = EventCtx {
            app: Some("Music".to_string()),
            pid: Some(42),
            element_index: Some(7),
            role: Some("AXButton".to_string()),
            label: Some("播放".to_string()),
            detail: None,
            ..Default::default()
        };
        let line = build_line(
            "2026-06-12T00:00:00.000+08:00",
            3,
            "mouse.click",
            &scope,
            &ctx,
            true,
            "clicked",
            86,
        );
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["type"], "mouse.click");
        assert_eq!(v["seq"], 3);
        assert_eq!(v["app"], "Music");
        assert_eq!(v["element_index"], 7);
        assert_eq!(v["label"], "播放");
        assert_eq!(v["ok"], true);
        assert_eq!(v["duration_ms"], 86);
        assert_eq!(v["source"], "wai.computer");
        assert!(v["x"].is_null());
    }

    #[test]
    fn truncate_handles_cjk_and_newlines() {
        assert_eq!(truncate("a\nb", 10), "a b");
        let long = "依".repeat(300);
        let cut = truncate(&long, 10);
        assert!(cut.chars().count() <= 11); // 10 + 省略号
        assert!(cut.ends_with('…'));
    }

    #[test]
    fn prune_expired_sessions_removes_old_and_keeps_recent() {
        use super::prune_expired_sessions;
        use std::time::Duration;
        use std::time::SystemTime;

        let tmp = tempfile::tempdir().expect("tempdir");
        let old_dir = tmp.path().join("old-session");
        let recent_dir = tmp.path().join("recent-session");
        let active_dir = tmp.path().join("active-session");
        for d in [&old_dir, &recent_dir, &active_dir] {
            std::fs::create_dir_all(d).unwrap();
            std::fs::write(d.join("events.jsonl"), "{}\n").unwrap();
        }
        let future_now = SystemTime::now() + Duration::from_secs(20 * 24 * 3600);
        // old 与 active 均距 future_now 20 天，active 在 skip_dir 中受保护。
        let removed = prune_expired_sessions(
            tmp.path(),
            Some(&active_dir),
            future_now,
            Duration::from_secs(14 * 24 * 3600),
        );
        assert_eq!(removed, 2);
        assert!(!old_dir.exists());
        assert!(!recent_dir.exists());
        assert!(active_dir.exists());
    }
}
