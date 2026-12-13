//! 用户策略文件 `~/.wai/computer-policy.json`(金矿/策略层的第一片)。
//!
//! 借鉴 Codex Computer Use 的 `denied_bundle_ids` 思路,但坚持 wai 的安全模型:
//! **策略文件只能追加拒绝,不能削弱 [`super::hard_deny`] 的内置基线**。命中即硬拒绝
//! (不可被 `confirm=true` 绕过),由 hard_deny 在每个 mutating 动作前统一检查。
//!
//! 文件示例:
//! ```json
//! {
//!   "denied_apps": ["招商银行", "WeChat Pay", "Alipay"],
//!   "note": "网银与支付类 app 一律不让 agent 碰"
//! }
//! ```
//!
//! 匹配规则与内置名单一致:对 `.app` 名做小写 `contains`。文件 mtime 变化自动重载。

use serde::Deserialize;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;
use std::time::SystemTime;

const RECHECK_INTERVAL: Duration = Duration::from_secs(2);

#[derive(Deserialize, Default, Debug)]
pub(crate) struct PolicyFile {
    /// 追加的拒绝名单(对 app 名小写 contains 匹配)。
    #[serde(default)]
    denied_apps: Vec<String>,
    /// 用户自留备注,逻辑不使用。
    #[serde(default)]
    #[allow(dead_code)]
    note: Option<String>,
}

/// 解析 JSON 文本——纯函数,便于单测。解析失败 → None(按无策略文件处理)。
pub(crate) fn parse(text: &str) -> Option<PolicyFile> {
    match serde_json::from_str::<PolicyFile>(text) {
        Ok(p) => Some(p),
        Err(e) => {
            eprintln!("[computer] computer-policy.json 解析失败,本次忽略策略文件: {e}");
            None
        }
    }
}

struct Cache {
    checked_at: Instant,
    mtime: Option<SystemTime>,
    policy: Arc<PolicyFile>,
}

fn cache() -> &'static Mutex<Option<Cache>> {
    static CACHE: OnceLock<Mutex<Option<Cache>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn current() -> Arc<PolicyFile> {
    let mut guard = cache().lock().unwrap();
    if let Some(c) = guard.as_ref()
        && c.checked_at.elapsed() < RECHECK_INTERVAL
    {
        return c.policy.clone();
    }
    let path = super::paths::policy_path();
    let mtime = path
        .as_ref()
        .and_then(|p| std::fs::metadata(p).ok())
        .and_then(|m| m.modified().ok());
    if let Some(c) = guard.as_mut()
        && c.mtime == mtime
    {
        c.checked_at = Instant::now();
        return c.policy.clone();
    }
    let policy = Arc::new(
        path.as_ref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|t| parse(&t))
            .unwrap_or_default(),
    );
    *guard = Some(Cache {
        checked_at: Instant::now(),
        mtime,
        policy: policy.clone(),
    });
    policy
}

/// 该 app 名(已小写)是否命中策略文件的拒绝名单;命中返回名单里的那一条(用于提示语)。
pub(crate) fn denied_by_policy(app_lower: &str) -> Option<String> {
    current()
        .denied_apps
        .iter()
        .map(|s| s.trim().to_lowercase())
        .find(|needle| !needle.is_empty() && app_lower.contains(needle))
}

#[cfg(test)]
mod tests {
    use super::parse;

    #[test]
    fn parses_denied_apps() {
        let p = parse(r#"{"denied_apps": ["Alipay", "招商银行"], "note": "x"}"#).unwrap();
        assert_eq!(p.denied_apps.len(), 2);
    }

    #[test]
    fn matching_is_lowercase_contains() {
        let p = parse(r#"{"denied_apps": ["WeChat Pay"]}"#).unwrap();
        let lower = "wechat pay helper".to_string();
        assert!(
            p.denied_apps
                .iter()
                .map(|s| s.to_lowercase())
                .any(|n| lower.contains(&n))
        );
    }
}
