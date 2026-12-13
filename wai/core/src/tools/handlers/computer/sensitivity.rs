//! 敏感/破坏性动作闸门。
//!
//! 借鉴 Codex Computer Use 的安全默认:*"'Do All' submits sensitive tool calls in the
//! background — disabled to prevent data leakage by default."* 即对「敏感工具调用」分级,
//! 默认**不**在后台静默替用户执行。wai 此前在 tool 层没有任何分级,分不清「点播放」和
//! 「点删除 / 发送 / 转账 / 授权」。
//!
//! 这里用 AX 元素的 `label`/`role` 文本做启发式判定:命中破坏性 / 不可逆 / 外发 模式时,
//! **不执行,而是由内核直接向用户弹一张授权卡片并等裁决**(见 computer.rs 的
//! `resolve_approval`)。模型没有旁路——放行与否只取决于用户的那一次点击。
//! 已知边界:纯坐标点击靠落点 AX 命中测试取 role/label,命中测试拿不到元素(真正 AX
//! 不透明的 app)时放行——看不见的拦不了。

/// 命中破坏性/不可逆/外发模式时,返回一句中文原因;否则 `None`。
/// `label` 与 `role` 都参与匹配(小写化后子串命中)。
pub(crate) fn classify(label: &str, role: &str) -> Option<String> {
    let hay = format!("{label} {role}").to_lowercase();
    // (匹配子串, 给用户/模型看的中文原因)。英文与中文都覆盖,匹配尽量取「明确的破坏性
    // 措辞」以压低误报;漏报由模型的常识兜底,误报由 confirm 兜底。
    const PATTERNS: &[(&str, &str)] = &[
        // —— 删除 / 抹除 / 重置(不可逆)——
        ("delete", "删除"),
        ("remove", "移除"),
        ("erase", "抹除"),
        ("empty trash", "清倒废纸篓"),
        ("move to trash", "移到废纸篓"),
        ("clear all", "清空"),
        ("uninstall", "卸载"),
        ("format", "格式化"),
        ("reset", "重置"),
        ("factory", "恢复出厂"),
        ("wipe", "抹掉"),
        ("删除", "删除"),
        ("移除", "移除"),
        ("清空", "清空"),
        ("抹掉", "抹除"),
        ("卸载", "卸载"),
        ("格式化", "格式化"),
        ("重置", "重置"),
        ("永久删除", "永久删除"),
        ("清倒", "清倒废纸篓"),
        ("移到废纸篓", "移到废纸篓"),
        // —— 退出登录 / 注销 ——
        ("log out", "退出登录"),
        ("sign out", "退出登录"),
        ("退出登录", "退出登录"),
        ("注销", "注销"),
        // —— 外发 / 发布(把数据送出去,难以撤回)——
        ("send", "发送"),
        ("publish", "发布"),
        ("share", "分享"),
        ("post", "发帖"),
        ("tweet", "发帖"),
        ("reply", "回复"),
        ("forward", "转发"),
        ("发送", "发送"),
        ("发布", "发布"),
        ("分享", "分享"),
        ("转发", "转发"),
        ("回复", "回复"),
        ("发帖", "发帖"),
        // —— 资金 / 授权(高风险)——
        ("pay", "支付"),
        ("purchase", "购买"),
        ("place order", "下单"),
        ("transfer", "转账"),
        ("authorize", "授权"),
        ("confirm payment", "确认支付"),
        ("支付", "支付"),
        ("付款", "付款"),
        ("转账", "转账"),
        ("汇款", "汇款"),
        ("下单", "下单"),
        ("购买", "购买"),
        ("授权", "授权"),
    ];
    for (needle, reason) in PATTERNS {
        if hay.contains(needle) {
            return Some((*reason).to_string());
        }
    }
    None
}

/// 按键会触发的菜单项标题(如「退出访达」「移到废纸篓」)是否属于不可逆命令;命中返回中文原因。
/// 在 [`classify`] 的删除/外发/资金词表之外,补上只会以菜单命令出现的应用级操作(退出、锁屏、关机)。
pub(crate) fn classify_menu_command(title: &str) -> Option<String> {
    if let Some(reason) = classify(title, "AXMenuItem") {
        return Some(reason);
    }
    let lower = title.trim().to_lowercase();
    const COMMANDS: &[(&str, &str)] = &[
        ("force quit", "强制退出"),
        ("强制退出", "强制退出"),
        ("lock screen", "锁定屏幕"),
        ("锁定屏幕", "锁定屏幕"),
        ("restart", "重新启动"),
        ("重新启动", "重新启动"),
        ("shut down", "关机"),
        ("关机", "关机"),
    ];
    if let Some((_, reason)) = COMMANDS.iter().find(|(needle, _)| lower.contains(needle)) {
        return Some((*reason).to_string());
    }
    let quits =
        lower.starts_with("quit") || (lower.starts_with("退出") && !lower.starts_with("退出全屏"));
    quits.then(|| "退出应用".to_string())
}

/// 绕过菜单也会生效的应用/会话级组合键(退出、注销、锁屏、强制退出)。`key` 为 xdotool 键名。
pub(crate) fn classify_system_combo(
    command: bool,
    shift: bool,
    control: bool,
    option: bool,
    key: &str,
) -> Option<String> {
    if !command {
        return None;
    }
    let reason = match key.to_ascii_lowercase().as_str() {
        "q" if control => "锁定屏幕",
        "q" if shift => "注销",
        "q" => "退出应用",
        "escape" | "esc" if option => "强制退出",
        _ => return None,
    };
    Some(reason.to_string())
}

/// 闸门是否启用。默认启用;`WAI_COMPUTER_CONFIRM_DESTRUCTIVE=0`(或 `false`)可整体关闭。
pub(crate) fn gate_enabled() -> bool {
    !matches!(
        std::env::var("WAI_COMPUTER_CONFIRM_DESTRUCTIVE").as_deref(),
        Ok("0") | Ok("false")
    )
}

/// 一次待用户裁决的不可逆动作。由同步的 dispatch 产出,交给异步层去问用户。
#[derive(Debug, Clone)]
pub(crate) struct ApprovalAsk {
    /// 被操作的 app 名(取不到时为 None)。
    pub(crate) app: Option<String>,
    /// 目标元素的可读名(label 优先,退回 role)。
    pub(crate) target: String,
    /// 命中的中文原因,同时用作会话记忆的类别键。
    pub(crate) reason: String,
}

impl ApprovalAsk {
    /// 给用户看的一句话。
    pub(crate) fn prompt(&self) -> String {
        match self.app.as_deref() {
            Some(app) => format!("WAI 要在「{app}」里{}「{}」,允许吗?", self.reason, self.target),
            None => format!("WAI 要{}「{}」,允许吗?", self.reason, self.target),
        }
    }

    fn memo_key(&self) -> String {
        format!(
            "{}|{}",
            self.app.as_deref().unwrap_or("-"),
            self.reason
        )
    }
}

/// 会话内已授权的 (app, 类别)。**刻意不做「永久允许」**:那等于把闸门永久摘掉,
/// 而这个闸门管的正是删除/发送/支付这类不可逆动作。
fn session_memo() -> &'static std::sync::Mutex<std::collections::HashSet<String>> {
    static M: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<String>>> =
        std::sync::OnceLock::new();
    M.get_or_init(Default::default)
}

pub(crate) fn is_remembered(session_id: &str, ask: &ApprovalAsk) -> bool {
    session_memo()
        .lock()
        .map(|m| m.contains(&format!("{session_id}|{}", ask.memo_key())))
        .unwrap_or(false)
}

pub(crate) fn remember(session_id: &str, ask: &ApprovalAsk) {
    if let Ok(mut m) = session_memo().lock() {
        m.insert(format!("{session_id}|{}", ask.memo_key()));
    }
}

// cell 级授权:键含 cell_id,cell 结束后天然失效(新 cell 换新键)。exec 来源只认这一档,
// 刻意不继承 session 级预授权 —— 防注入程序放大既有授权。
pub(crate) fn is_remembered_cell(cell_id: &str, ask: &ApprovalAsk) -> bool {
    session_memo()
        .lock()
        .map(|m| m.contains(&format!("cell:{cell_id}|{}", ask.memo_key())))
        .unwrap_or(false)
}

pub(crate) fn remember_cell(cell_id: &str, ask: &ApprovalAsk) {
    if let Ok(mut m) = session_memo().lock() {
        m.insert(format!("cell:{cell_id}|{}", ask.memo_key()));
    }
}

fn cell_ask_counter() -> &'static std::sync::Mutex<std::collections::HashMap<String, u32>> {
    static M: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<String, u32>>> =
        std::sync::OnceLock::new();
    M.get_or_init(Default::default)
}

/// 本 cell 内同 (app,类别) 第几次弹卡(从 1 起),供卡面标注内核侧事实。
pub(crate) fn count_cell_ask(cell_id: &str, ask: &ApprovalAsk) -> u32 {
    let key = format!("cell:{cell_id}|{}", ask.memo_key());
    cell_ask_counter()
        .lock()
        .map(|mut m| {
            let n = m.entry(key).or_insert(0);
            *n += 1;
            *n
        })
        .unwrap_or(1)
}

#[cfg(test)]
mod tests {
    use super::classify;

    #[test]
    fn flags_destructive_english() {
        assert!(classify("Delete", "AXButton").is_some());
        assert!(classify("Move to Trash", "AXMenuItem").is_some());
        assert!(classify("Erase All Content and Settings", "AXButton").is_some());
        assert!(classify("Send", "AXButton").is_some());
        assert!(classify("Transfer", "AXButton").is_some());
    }

    #[test]
    fn flags_destructive_chinese() {
        assert!(classify("删除", "AXButton").is_some());
        assert!(classify("永久删除", "AXButton").is_some());
        assert!(classify("退出登录", "AXButton").is_some());
        assert!(classify("立即支付", "AXButton").is_some());
        assert!(classify("确认转账", "AXButton").is_some());
    }

    #[test]
    fn allows_benign() {
        assert!(classify("Play", "AXButton").is_none());
        assert!(classify("播放", "AXButton").is_none());
        assert!(classify("Next Track", "AXButton").is_none());
        assert!(classify("", "AXStaticText").is_none());
        assert!(classify("Search", "AXTextField").is_none());
    }

    #[test]
    fn case_insensitive() {
        assert!(classify("DELETE", "AXButton").is_some());
        assert!(classify("dElEtE all", "AXButton").is_some());
    }

    fn ask(app: &str, reason: &str) -> super::ApprovalAsk {
        super::ApprovalAsk {
            app: Some(app.to_string()),
            target: "删除".to_string(),
            reason: reason.to_string(),
        }
    }

    #[test]
    fn session_memo_is_scoped_by_session_app_and_kind() {
        let a = ask("Finder", "删除");
        assert!(!super::is_remembered("s1", &a));
        super::remember("s1", &a);
        assert!(super::is_remembered("s1", &a));
        // 换会话、换 app、换类别都必须重新问。
        assert!(!super::is_remembered("s2", &a));
        assert!(!super::is_remembered("s1", &ask("Mail", "删除")));
        assert!(!super::is_remembered("s1", &ask("Finder", "发送")));
    }

    /// cell 级授权与 session 级互不渗透:exec 内不继承 session 预授权,反向亦然。
    #[test]
    fn cell_memo_is_isolated_from_session_memo() {
        let a = ask("Messages", "发送");
        super::remember("s-iso", &a);
        assert!(super::is_remembered("s-iso", &a));
        assert!(!super::is_remembered_cell("cell-1", &a));

        super::remember_cell("cell-1", &a);
        assert!(super::is_remembered_cell("cell-1", &a));
        // 换 cell 即失效(新 cell 换新键)。
        assert!(!super::is_remembered_cell("cell-2", &a));
    }

    #[test]
    fn cell_ask_counter_increments_per_cell_and_kind() {
        let a = ask("Mail", "发送");
        assert_eq!(super::count_cell_ask("cell-cnt", &a), 1);
        assert_eq!(super::count_cell_ask("cell-cnt", &a), 2);
        // 不同 cell 独立计数。
        assert_eq!(super::count_cell_ask("cell-cnt2", &a), 1);
        // 不同类别独立计数。
        assert_eq!(super::count_cell_ask("cell-cnt", &ask("Mail", "删除")), 1);
    }

    #[test]
    fn menu_commands_that_quit_lock_or_delete_need_approval() {
        use super::classify_menu_command;
        assert_eq!(
            classify_menu_command("Quit Finder").as_deref(),
            Some("退出应用")
        );
        assert_eq!(
            classify_menu_command("退出访达").as_deref(),
            Some("退出应用")
        );
        assert_eq!(
            classify_menu_command("Lock Screen").as_deref(),
            Some("锁定屏幕")
        );
        assert_eq!(
            classify_menu_command("锁定屏幕").as_deref(),
            Some("锁定屏幕")
        );
        assert_eq!(
            classify_menu_command("Log Out octocat…").as_deref(),
            Some("退出登录")
        );
        assert_eq!(
            classify_menu_command("移到废纸篓").as_deref(),
            Some("移到废纸篓")
        );
        assert_eq!(
            classify_menu_command("Force Quit…").as_deref(),
            Some("强制退出")
        );
        // 普通菜单命令与「退出全屏」不拦。
        assert_eq!(classify_menu_command("退出全屏幕"), None);
        assert_eq!(classify_menu_command("Copy"), None);
        assert_eq!(classify_menu_command("New Window"), None);
    }

    #[test]
    fn system_combos_that_bypass_menus_are_classified() {
        use super::classify_system_combo;
        assert_eq!(
            classify_system_combo(true, false, false, false, "q").as_deref(),
            Some("退出应用")
        );
        assert_eq!(
            classify_system_combo(true, true, false, false, "Q").as_deref(),
            Some("注销")
        );
        assert_eq!(
            classify_system_combo(true, false, true, false, "q").as_deref(),
            Some("锁定屏幕")
        );
        assert_eq!(
            classify_system_combo(true, false, false, true, "Escape").as_deref(),
            Some("强制退出")
        );
        // 不带 ⌘ 或编辑类组合放行;访达的 ⌘⌫ 由菜单项「移到废纸篓」的标题判定。
        assert_eq!(classify_system_combo(false, false, false, false, "q"), None);
        assert_eq!(classify_system_combo(true, false, false, false, "c"), None);
        assert_eq!(
            classify_system_combo(true, false, false, false, "escape"),
            None
        );
        assert_eq!(
            classify_system_combo(true, false, false, false, "BackSpace"),
            None
        );
    }

    #[test]
    fn outbound_words_classify() {
        for (label, reason) in [
            ("Share", "分享"),
            ("转发给朋友", "转发"),
            ("Reply All", "回复"),
            ("Forward", "转发"),
            ("发帖", "发帖"),
        ] {
            assert_eq!(
                super::classify(label, "AXButton").as_deref(),
                Some(reason),
                "label={label}"
            );
        }
        // 只读标签不误伤。
        assert_eq!(super::classify("Play", "AXButton"), None);
    }
}
