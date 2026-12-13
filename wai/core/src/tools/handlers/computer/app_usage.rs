//! `list_apps` 的「最近使用/频率」数据源(对齐 Codex Computer Use:它的 list_apps 返回
//! "currently running + used in the last 14 days, including usage frequency")。
//!
//! 数据取自 skysight 活动事件流 `~/.wai/evolve/skysight/events.jsonl`(ActivityObserver 记录的
//! `{ts, app, title}` 前台采样)——复用已有观察,不新增任何采集。skysight 关闭或文件
//! 缺失时返回空表,`list_apps` 自动退回纯字母序,能力优雅降级。
//!
//! 性能边界:只读文件**尾部**(上限 8MB,从首个换行后开始解析),即使事件流长年累积也
//! 不拖慢动作;整个读取 best-effort,任何失败都等价于"无数据"。

use std::collections::HashMap;
use std::io::Read;
use std::io::Seek;

/// 使用频率的回看窗口(天)。
const WINDOW_DAYS: u64 = 14;
/// 尾部读取上限:14 天的事件流实测 ~1MB,8MB 足够容纳数月,同时给热路径一个硬上界。
const TAIL_BYTES: u64 = 8 * 1024 * 1024;

pub(crate) struct AppUsage {
    /// 窗口内的前台采样次数(app 激活/窗口标题变化),近似"切到它多少次"。
    pub(crate) count: u32,
}

/// 近 14 天每个 app 的使用统计(键 = skysight 记录的 app 显示名)。
pub(crate) fn snapshot() -> HashMap<String, AppUsage> {
    let Some(home) = super::paths::wai_home() else {
        return HashMap::new();
    };
    let path = wai_core_skills::learned_data_dir(&home, "skysight").join("events.jsonl");
    let Ok(mut file) = std::fs::File::open(&path) else {
        return HashMap::new();
    };
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let mut text = String::new();
    if len > TAIL_BYTES {
        if file.seek(std::io::SeekFrom::End(-(TAIL_BYTES as i64))).is_err() {
            return HashMap::new();
        }
    }
    if file.read_to_string(&mut text).is_err() {
        return HashMap::new();
    }
    let cutoff = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
        - (WINDOW_DAYS * 24 * 3600) as f64;
    // 若从文件中间起读,丢掉首个不完整行。
    let start = if len > TAIL_BYTES {
        text.find('\n').map(|i| i + 1).unwrap_or(text.len())
    } else {
        0
    };
    parse_events(&text[start..], cutoff)
}

#[derive(serde::Deserialize)]
struct EventLine {
    ts: String,
    #[serde(default)]
    app: Option<String>,
}

/// 纯解析:JSONL 文本 → 窗口内按 app 聚合。坏行/无 app 行(如 idle 标记)静默跳过。
fn parse_events(text: &str, cutoff_epoch: f64) -> HashMap<String, AppUsage> {
    let mut out: HashMap<String, AppUsage> = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(ev) = serde_json::from_str::<EventLine>(line) else {
            continue;
        };
        let Some(app) = ev.app.filter(|a| !a.is_empty()) else {
            continue;
        };
        let Ok(t) = chrono::DateTime::parse_from_rfc3339(&ev.ts) else {
            continue;
        };
        if (t.timestamp() as f64) < cutoff_epoch {
            continue;
        }
        out.entry(app).or_insert(AppUsage { count: 0 }).count += 1;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::parse_events;

    #[test]
    fn aggregates_within_window_and_skips_junk() {
        let text = r#"
{"ts":"2026-07-01T10:00:00Z","app":"Music","title":"x"}
{"ts":"2026-07-01T10:05:00Z","app":"Music"}
{"ts":"2026-07-01T10:06:00Z","app":"Xcode"}
{"ts":"2020-01-01T00:00:00Z","app":"Old"}
{"ts":"2026-07-01T10:07:00Z","idle":true}
not json
"#;
        // cutoff = 2026-01-01 之后
        let cutoff = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .unwrap()
            .timestamp() as f64;
        let m = parse_events(text, cutoff);
        assert_eq!(m.get("Music").map(|u| u.count), Some(2));
        assert_eq!(m.get("Xcode").map(|u| u.count), Some(1));
        assert!(!m.contains_key("Old"));
        assert_eq!(m.len(), 2);
    }
}
