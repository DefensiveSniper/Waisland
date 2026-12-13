//! computer 工具的**运行时** feature flags(借鉴 Codex Computer Use 的 `feature/*`、
//! `workaround/*`、`meta/*` 体系)。
//!
//! 与编译期 feature 不同,这里读用户可编辑的 `~/.wai/computer-flags.toml`,文件 mtime
//! 变化即自动重载(最多每 2s stat 一次)——新能力可以灰度开关、遇到特定 app 的怪问题可以
//! 即时降级,**无需重新编译或重启 wai**。文件不存在 → 全部走默认值。
//!
//! 文件示例:
//! ```toml
//! [feature]
//! refetch = true            # 元素失效后按特征自动重定位(金矿1)
//! event_stream = true       # 动作事件流 events.jsonl(金矿/事件流 MVP)
//! session_meta = true       # 会话元数据持久化(金矿3)
//!
//! [settle_budget_ms]        # per-app UI settle 预算覆盖(键=App 名,不区分大小写)
//! "Music" = 3000
//! "WeChat" = 1200
//!
//! [meta]                    # 调参
//! default_settle_budget_ms = 700
//! ```

use serde::Deserialize;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;
use std::time::SystemTime;

/// 重新 stat 文件的最短间隔——保证动作热路径上的开销可忽略。
const RECHECK_INTERVAL: Duration = Duration::from_secs(2);

#[derive(Deserialize, Default, Debug)]
pub(crate) struct FlagsFile {
    /// 功能开关。缺省值由调用点的 `default` 参数决定(新能力默认开,但可一键关)。
    #[serde(default)]
    feature: HashMap<String, bool>,
    /// per-app settle 预算覆盖(毫秒)。键为 App 名(`.app` 包名),匹配不区分大小写。
    #[serde(default)]
    settle_budget_ms: HashMap<String, u64>,
    /// 数值调参(如 default_settle_budget_ms)。
    #[serde(default)]
    meta: HashMap<String, i64>,
}

/// 解析 TOML 文本——纯函数,便于单测。解析失败返回 None(调用方保留旧值/默认值)。
pub(crate) fn parse(text: &str) -> Option<FlagsFile> {
    match toml::from_str::<FlagsFile>(text) {
        Ok(f) => Some(f),
        Err(e) => {
            eprintln!("[computer] computer-flags.toml 解析失败,沿用默认值: {e}");
            None
        }
    }
}

struct Cache {
    checked_at: Instant,
    mtime: Option<SystemTime>,
    flags: Arc<FlagsFile>,
}

fn cache() -> &'static Mutex<Option<Cache>> {
    static CACHE: OnceLock<Mutex<Option<Cache>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

/// 当前生效的 flags(带 mtime 自动重载)。文件不存在/解析失败 → 默认空表。
fn current() -> Arc<FlagsFile> {
    let mut guard = cache().lock().unwrap();
    // 缓存仍新鲜:直接返回。
    if let Some(c) = guard.as_ref()
        && c.checked_at.elapsed() < RECHECK_INTERVAL
    {
        return c.flags.clone();
    }
    let path = super::paths::flags_path();
    let mtime = path
        .as_ref()
        .and_then(|p| std::fs::metadata(p).ok())
        .and_then(|m| m.modified().ok());
    // mtime 未变:只刷新检查时刻。
    if let Some(c) = guard.as_mut()
        && c.mtime == mtime
    {
        c.checked_at = Instant::now();
        return c.flags.clone();
    }
    let flags = Arc::new(
        path.as_ref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|t| parse(&t))
            .unwrap_or_default(),
    );
    *guard = Some(Cache {
        checked_at: Instant::now(),
        mtime,
        flags: flags.clone(),
    });
    flags
}

/// 功能开关:文件里有就听文件的,否则用 `default`。
pub(crate) fn feature_enabled(name: &str, default: bool) -> bool {
    current().feature.get(name).copied().unwrap_or(default)
}

/// per-app settle 预算覆盖(毫秒)。`app_lower` 必须已小写。
pub(crate) fn settle_override(app_lower: &str) -> Option<u64> {
    current()
        .settle_budget_ms
        .iter()
        .find(|(k, _)| k.to_lowercase() == app_lower)
        .map(|(_, v)| *v)
}

/// 数值调参,缺省回退 `default`。负值视为无效。
pub(crate) fn meta_u64(name: &str, default: u64) -> u64 {
    current()
        .meta
        .get(name)
        .copied()
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(default)
}

#[cfg(test)]
mod tests {
    use super::parse;

    #[test]
    fn parses_all_sections() {
        let f = parse(
            r#"
[feature]
refetch = false
event_stream = true

[settle_budget_ms]
"Music" = 3000

[meta]
default_settle_budget_ms = 500
"#,
        )
        .unwrap();
        assert_eq!(f.feature.get("refetch"), Some(&false));
        assert_eq!(f.feature.get("event_stream"), Some(&true));
        assert_eq!(f.settle_budget_ms.get("Music"), Some(&3000));
        assert_eq!(f.meta.get("default_settle_budget_ms"), Some(&500));
    }
}
