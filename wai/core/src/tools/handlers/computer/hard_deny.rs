//! 硬安全边界:capability deny —— 「有些地方 wai 就是不碰」。
//!
//! 与 [`super::sensitivity`](confirmable 破坏性闸门,`confirm=true` 可继续)是**不同的一档**:
//! 这里的拒绝**不可被 confirm 绕过**。覆盖两类无论如何不该让 agent 替你操作的场景:
//!
//! ① **密码/密钥输入(AXSecureTextField)** —— 登录、解锁、sudo 图形提示、网站密码框、
//!    钥匙串解锁,这些密码框的 subrole 都是 `AXSecureTextField`。所以这一条**天然覆盖了
//!    「在系统设置隐私页 / 钥匙串里输入管理员密码」这个皇冠场景**,不必为系统设置单独做
//!    脆弱的分面板检测。
//! ② **安全敏感 app** —— 登录窗口 / SecurityAgent(授权弹窗的「允许 / 始终允许」)、钥匙串、
//!    密码管理器。这类 app 内的**任何** mutating 动作(点击/输入/滚动…)都拒绝,补刀挡住
//!    「在安全弹窗里替你点允许」。
//!
//! 借鉴 Codex Computer Use 的 `not allowed for system security process` + CUALockScreenGuardian
//! 思路,但落到 wai 的 AX 层。这是 prompt 永远兜不住的硬边界。
//! 已知边界(后续):按 URL 的网银黑名单需读浏览器地址栏(另一项能力);系统设置隐私子面板
//! 的细粒度识别(皇冠场景已被 secure-field 规则覆盖,故非紧急)。

/// 安全敏感 app 的 `.app` 名匹配子串(对 `proc_pidpath` 得到的磁盘 .app 名做小写 `contains`)。
/// 命中 → 该 app 内**任何** mutating 动作都拒绝。用子串而非精确匹配,以容忍版本化的名字
/// (如「1Password 7 - Password Manager」)。
const DENIED_APPS: &[&str] = &[
    "loginwindow",     // 登录窗口 / 锁屏
    "securityagent",   // 授权 / 解锁 / TCC 弹窗
    "keychain access", // 钥匙串
    "1password",       // —— 以下为密码管理器 ——
    "bitwarden",
    "keepassxc",
    "keeper password",
    "dashlane",
    "lastpass",
    "enpass",
    "proton pass",
];

/// 硬拒绝总开关(默认开;`WAI_COMPUTER_HARD_DENY=0` 仅供你完全清楚后果时调试)。
pub(crate) fn enabled() -> bool {
    !matches!(
        std::env::var("WAI_COMPUTER_HARD_DENY").as_deref(),
        Ok("0") | Ok("false")
    )
}

/// 这个 `.app` 名是否属于硬拒绝 app;命中返回中文原因。检查顺序:内置基线 → 环境变量
/// 追加名单 `WAI_COMPUTER_DENY_APPS="网银app,某app"`(逗号分隔,小写 contains)→
/// 策略文件 `~/.wai/computer-policy.json` 的 `denied_apps`(见 [`super::policy`])。
/// 三层都只能**追加**、不能削弱基线。
pub(crate) fn app_denied(app_name: &str) -> Option<String> {
    let lower = app_name.to_lowercase();
    if let Some(n) = DENIED_APPS.iter().find(|n| lower.contains(**n)) {
        return Some(format!("「{app_name}」属于安全敏感应用({n})"));
    }
    if let Ok(extra) = std::env::var("WAI_COMPUTER_DENY_APPS") {
        for needle in extra
            .split(',')
            .map(|s| s.trim().to_lowercase())
            .filter(|s| !s.is_empty())
        {
            if lower.contains(&needle) {
                return Some(format!("「{app_name}」在你设置的拒绝名单中"));
            }
        }
    }
    if let Some(needle) = super::policy::denied_by_policy(&lower) {
        return Some(format!(
            "「{app_name}」在 computer-policy.json 的拒绝名单中(命中「{needle}」)"
        ));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::app_denied;

    #[test]
    fn denies_security_processes() {
        assert!(app_denied("loginwindow").is_some());
        assert!(app_denied("SecurityAgent").is_some());
        assert!(app_denied("Keychain Access").is_some());
    }

    #[test]
    fn denies_password_managers_versioned_names() {
        assert!(app_denied("1Password").is_some());
        assert!(app_denied("1Password 7 - Password Manager").is_some());
        assert!(app_denied("Bitwarden").is_some());
    }

    #[test]
    fn allows_ordinary_apps() {
        assert!(app_denied("Safari").is_none());
        assert!(app_denied("Music").is_none());
        assert!(app_denied("System Settings").is_none()); // 不整体封禁设置(皇冠场景由 secure-field 兜)
        assert!(app_denied("Notes").is_none());
    }
}
