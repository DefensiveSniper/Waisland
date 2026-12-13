//! Per-app 的 UI settle 预算(金矿2)。
//!
//! 不同 app 的 UI 稳定速度差异巨大:System Settings 面板切换有动画、Music 网络搜索要
//! 2-3s 才填充结果、Electron/WebView 渲染慢、原生控件几百毫秒就稳。固定预算要么太短
//! (读到半成品树)要么太长(每次都白等)。`settle_window` 在指纹连续两次相同后**立即**
//! 返回,所以这里给的是**上限**——上限放宽不拖慢快 app,只让慢 app 不被掐断。
//!
//! 查找顺序:`computer-flags.toml` 的 `[settle_budget_ms]` 用户覆盖 > 内置表 > 默认值
//! (`[meta] default_settle_budget_ms`,缺省 700ms)。

/// 给定 app 名(`.app` 包名,如 "Music")返回 settle 预算上限(毫秒)。
pub(crate) fn budget_ms(app_name: Option<&str>) -> u64 {
    let default = super::flags::meta_u64("default_settle_budget_ms", 700);
    let Some(name) = app_name else {
        return default;
    };
    let lower = name.to_lowercase();
    if let Some(ms) = super::flags::settle_override(&lower) {
        return ms;
    }
    builtin(&lower).unwrap_or(default)
}

/// 内置 per-app 预算表(经验值,可被 flags 覆盖)。
fn builtin(lower: &str) -> Option<u64> {
    // 系统设置:面板切换动画 + AX 懒填充。
    if lower.contains("system settings") || lower.contains("system preferences") {
        return Some(1500);
    }
    // Music:联网搜索结果填充最慢(实测 2-3s)。
    if lower == "music" {
        return Some(2500);
    }
    // 流媒体/笔记类 Electron·WebView 容器:渲染慢于原生。
    if lower == "spotify" {
        return Some(1200);
    }
    if lower == "notion" {
        return Some(1500);
    }
    if lower == "discord" || lower == "slack" || lower == "visual studio code" || lower == "code" {
        return Some(1200);
    }
    // 浏览器:页面动画可能永不停,给短预算保持响应速度(网页内容以 AX 为准)。
    if lower.contains("safari")
        || lower.contains("chrome")
        || lower.contains("edge")
        || lower.contains("firefox")
        || lower == "arc"
        || lower.contains("chromium")
    {
        return Some(600);
    }
    None
}
