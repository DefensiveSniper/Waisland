//! computer 工具本地数据的统一路径约定(全部在 wai home 之下,默认 `~/.wai`)。
//!
//! 布局(对齐宝藏图文档的命名):
//! ```text
//! ~/.wai/computer-flags.toml              运行时 feature flags / 调参(用户可编辑)
//! ~/.wai/computer-policy.json             用户追加的 app 拒绝名单(只能追加,不能削弱内置)
//! ~/.wai/computer-events/<session>/       动作事件流 events.jsonl + metadata.json
//! ~/.wai/computer-sessions/<session>/     会话元数据 metadata.json(可复盘/统计)
//! ~/.wai/ax-wake/list.json                各 app 怎么要 AX 树(岛独写,内核只读)
//! ~/.wai/ax-wake/observations.jsonl       内核追加的唤醒观察,岛合并进名单
//! ```
//!
//! 所有写入都是 best-effort:取不到 home(罕见)就整体静默禁用,绝不影响动作本身。

use std::path::Path;
use std::path::PathBuf;
use std::sync::OnceLock;

/// wai home(尊重 `WAI_HOME`,默认 `~/.wai`)。进程内解析一次并缓存;失败 → `None`,
/// 调用方据此把持久化整体当 no-op。
pub(crate) fn wai_home() -> Option<&'static Path> {
    static HOME: OnceLock<Option<PathBuf>> = OnceLock::new();
    HOME.get_or_init(|| {
        crate::config::find_codex_home()
            .ok()
            .map(|p| p.into_path_buf())
    })
    .as_deref()
}

/// `~/.wai/computer-flags.toml`
pub(crate) fn flags_path() -> Option<PathBuf> {
    Some(wai_home()?.join("computer-flags.toml"))
}

/// `~/.wai/computer-policy.json`
pub(crate) fn policy_path() -> Option<PathBuf> {
    Some(wai_home()?.join("computer-policy.json"))
}

/// `~/.wai/computer-events/<session_id>/`
pub(crate) fn events_dir(session_id: &str) -> Option<PathBuf> {
    Some(wai_home()?.join("computer-events").join(safe(session_id)))
}

/// `~/.wai/computer-sessions/<session_id>/`
pub(crate) fn session_dir(session_id: &str) -> Option<PathBuf> {
    Some(wai_home()?.join("computer-sessions").join(safe(session_id)))
}

/// session id 仅保留路径安全字符(uuid 本就安全,这里只是防御性兜底)。
fn safe(id: &str) -> String {
    id.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// 本地时区 ISO-8601 毫秒时间戳(事件流与元数据共用)。
pub(crate) fn now_iso() -> String {
    chrono::Local::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, false)
}

#[cfg(test)]
mod tests {
    use super::safe;

    #[test]
    fn safe_keeps_uuid_and_replaces_separators() {
        assert_eq!(safe("0196-ab_CD"), "0196-ab_CD");
        assert_eq!(safe("a/b\\c:d"), "a_b_c_d");
    }
}
