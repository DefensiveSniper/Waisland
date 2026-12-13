//! xdotool 风格按键解析(从 computer.rs 平移,纯代码搬家):"cmd+shift+a" →
//! (CGEventFlags, keycode)。纯查表,无会话/AX 依赖。

use core_graphics::event::CGEventFlags;

// MARK: - xdotool-style key parsing

/// 纯修饰键串("cmd+shift")→ 事件标志;鼠标动作的 `modifiers` 参数用。
pub(crate) fn parse_modifiers(mods: &str) -> Result<CGEventFlags, String> {
    let mut flags = CGEventFlags::CGEventFlagNonCoalesced;
    for m in mods.split('+').map(str::trim).filter(|s| !s.is_empty()) {
        match m.to_ascii_lowercase().as_str() {
            "super" | "cmd" | "command" | "meta" | "win" => {
                flags |= CGEventFlags::CGEventFlagCommand
            }
            "ctrl" | "control" => flags |= CGEventFlags::CGEventFlagControl,
            "alt" | "option" | "opt" => flags |= CGEventFlags::CGEventFlagAlternate,
            "shift" => flags |= CGEventFlags::CGEventFlagShift,
            "fn" => flags |= CGEventFlags::CGEventFlagSecondaryFn,
            other => return Err(format!("unknown modifier `{other}`")),
        }
    }
    Ok(flags)
}

pub(crate) fn parse_combo(combo: &str) -> Result<(CGEventFlags, u16), String> {
    let parts: Vec<&str> = combo.split('+').filter(|s| !s.is_empty()).collect();
    if parts.is_empty() {
        return Err("empty key".to_string());
    }
    let (key_tok, mods) = parts.split_last().unwrap();
    let mut flags = parse_modifiers(&mods.join("+"))?;
    let (code, needs_shift) = keycode(key_tok)?;
    if needs_shift {
        flags |= CGEventFlags::CGEventFlagShift;
    }
    Ok((flags, code))
}

/// 这个组合键是否只有目标在前台才收得到:⌘ 组合走主菜单 key equivalent,后台 app 会丢弃;
/// shift/option/control/fn 走响应链,后台照收。只用于如实提示,不用于置前目标。
pub(crate) fn requires_foreground(flags: CGEventFlags) -> bool {
    flags.contains(CGEventFlags::CGEventFlagCommand)
}

/// AX 菜单项快捷键的修饰位掩码(Carbon 约定):0 = 仅 ⌘,+1 ⇧,+2 ⌥,+4 ⌃,+8 = 不含 ⌘。
pub(crate) fn menu_modifier_mask(flags: CGEventFlags) -> i64 {
    let mut mask = 0;
    if flags.contains(CGEventFlags::CGEventFlagShift) {
        mask += 1;
    }
    if flags.contains(CGEventFlags::CGEventFlagAlternate) {
        mask += 2;
    }
    if flags.contains(CGEventFlags::CGEventFlagControl) {
        mask += 4;
    }
    if !flags.contains(CGEventFlags::CGEventFlagCommand) {
        mask += 8;
    }
    mask
}

/// 这个按键会不会往输入框里打出字符(单个字符或空格,且不带 ⌘/⌃)。
pub(crate) fn is_text_entry_key(combo: &str) -> bool {
    let parts: Vec<&str> = combo.split('+').filter(|s| !s.is_empty()).collect();
    let Some((key, mods)) = parts.split_last() else {
        return false;
    };
    let shortcut = mods.iter().any(|m| {
        matches!(
            m.to_ascii_lowercase().as_str(),
            "super" | "cmd" | "command" | "meta" | "win" | "ctrl" | "control"
        )
    });
    !shortcut && (key.chars().count() == 1 || key.eq_ignore_ascii_case("space"))
}

/// Map an xdotool keysym (or single character) to a macOS virtual keycode.
fn keycode(tok: &str) -> Result<(u16, bool), String> {
    let named = tok.to_ascii_lowercase();
    let code: Option<u16> = match named.as_str() {
        "return" | "enter" => Some(36),
        "tab" => Some(48),
        "space" => Some(49),
        "delete" | "backspace" => Some(51),
        "forward_delete" | "kp_delete" => Some(117),
        "escape" | "esc" => Some(53),
        "left" => Some(123),
        "right" => Some(124),
        "down" => Some(125),
        "up" => Some(126),
        "home" => Some(115),
        "end" => Some(119),
        "page_up" | "pageup" | "prior" => Some(116),
        "page_down" | "pagedown" | "next" => Some(121),
        "f1" => Some(122),
        "f2" => Some(120),
        "f3" => Some(99),
        "f4" => Some(118),
        "f5" => Some(96),
        "f6" => Some(97),
        "f7" => Some(98),
        "f8" => Some(100),
        "f9" => Some(101),
        "f10" => Some(109),
        "f11" => Some(103),
        "f12" => Some(111),
        "kp_0" => Some(82),
        "kp_1" => Some(83),
        "kp_2" => Some(84),
        "kp_3" => Some(85),
        "kp_4" => Some(86),
        "kp_5" => Some(87),
        "kp_6" => Some(88),
        "kp_7" => Some(89),
        "kp_8" => Some(91),
        "kp_9" => Some(92),
        "kp_enter" => Some(76),
        _ => None,
    };
    if let Some(c) = code {
        return Ok((c, false));
    }
    let mut chars = tok.chars();
    if let (Some(ch), None) = (chars.next(), chars.clone().next()) {
        return char_keycode(ch);
    }
    Err(format!("unknown key `{tok}`"))
}

fn char_keycode(ch: char) -> Result<(u16, bool), String> {
    let lower = ch.to_ascii_lowercase();
    let letter = match lower {
        'a' => Some(0),
        'b' => Some(11),
        'c' => Some(8),
        'd' => Some(2),
        'e' => Some(14),
        'f' => Some(3),
        'g' => Some(5),
        'h' => Some(4),
        'i' => Some(34),
        'j' => Some(38),
        'k' => Some(40),
        'l' => Some(37),
        'm' => Some(46),
        'n' => Some(45),
        'o' => Some(31),
        'p' => Some(35),
        'q' => Some(12),
        'r' => Some(15),
        's' => Some(1),
        't' => Some(17),
        'u' => Some(32),
        'v' => Some(9),
        'w' => Some(13),
        'x' => Some(7),
        'y' => Some(16),
        'z' => Some(6),
        _ => None,
    };
    if let Some(c) = letter {
        return Ok((c as u16, ch.is_ascii_uppercase()));
    }
    let digit = match ch {
        '0' => Some(29),
        '1' => Some(18),
        '2' => Some(19),
        '3' => Some(20),
        '4' => Some(21),
        '5' => Some(23),
        '6' => Some(22),
        '7' => Some(26),
        '8' => Some(28),
        '9' => Some(25),
        _ => None,
    };
    if let Some(c) = digit {
        return Ok((c as u16, false));
    }
    let sym = match ch {
        '-' => Some((27u16, false)),
        '=' => Some((24, false)),
        '[' => Some((33, false)),
        ']' => Some((30, false)),
        '\\' => Some((42, false)),
        ';' => Some((41, false)),
        '\'' => Some((39, false)),
        ',' => Some((43, false)),
        '.' => Some((47, false)),
        '/' => Some((44, false)),
        '`' => Some((50, false)),
        _ => None,
    };
    if let Some((c, s)) = sym {
        return Ok((c, s));
    }
    Err(format!("unsupported key character `{ch}`"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modifiers_parse_without_a_key() {
        let flags = super::parse_modifiers("cmd+shift").unwrap();
        assert!(flags.contains(CGEventFlags::CGEventFlagCommand));
        assert!(flags.contains(CGEventFlags::CGEventFlagShift));
        assert!(!flags.contains(CGEventFlags::CGEventFlagAlternate));
        assert!(super::parse_modifiers("").is_ok());
        assert!(super::parse_modifiers("hyper").is_err());
    }

    #[test]
    fn only_command_combos_require_foreground() {
        for combo in ["super+v", "cmd+a", "super+shift+t"] {
            let (flags, _) = parse_combo(combo).unwrap();
            assert!(requires_foreground(flags), "{combo} 应判为需要前台");
        }
        for combo in ["Return", "Escape", "shift+Tab", "alt+w", "ctrl+a", "Down"] {
            let (flags, _) = parse_combo(combo).unwrap();
            assert!(!requires_foreground(flags), "{combo} 后台可达");
        }
    }

    #[test]
    fn menu_mask_follows_carbon_convention() {
        let mask = |combo: &str| menu_modifier_mask(parse_combo(combo).unwrap().0);
        assert_eq!(mask("super+q"), 0);
        assert_eq!(mask("super+shift+q"), 1);
        assert_eq!(mask("super+alt+escape"), 2);
        assert_eq!(mask("ctrl+super+q"), 4);
        assert_eq!(mask("ctrl+a"), 12);
    }

    #[test]
    fn text_entry_keys_are_printable_without_shortcut_modifiers() {
        for combo in ["a", "shift+a", "space", "alt+e", "1"] {
            assert!(is_text_entry_key(combo), "{combo} 会打出字符");
        }
        for combo in [
            "Return",
            "Tab",
            "super+a",
            "ctrl+c",
            "BackSpace",
            "Down",
            "",
        ] {
            assert!(!is_text_entry_key(combo), "{combo} 不会打出字符");
        }
    }
}
