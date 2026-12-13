use super::*;

fn value_readback(actual: Option<String>, expected: Option<&str>, base: &str) -> String {
    match actual {
        Some(value) => {
            if let Some(expected) = expected {
                let matches = value == expected;
                outcome::verify_value(matches);
                return format!(
                    "{base};目标 AXValue 回读{}：「{}」",
                    if matches {
                        "与请求一致"
                    } else {
                        "与请求不同"
                    },
                    truncate(&value, 80),
                );
            }
            format!("{base};目标 AXValue 回读：「{}」", truncate(&value, 80))
        }
        None => format!("{base};目标 AXValue 不可读，尚无字段值验证证据"),
    }
}

fn is_non_text_value_role(role: &str) -> bool {
    matches!(
        role,
        "AXSlider" | "AXStepper" | "AXIncrementor" | "AXDateTimeArea" | "AXDateField"
    )
}

pub(super) fn do_type(scope: &ComputerScope, text: &str) -> Result<String, String> {
    let pid = pid_or_refuse(target_pid(scope)?)?;
    let focused = unsafe { focused_element(pid) };
    if let Some(f) = focused.as_ref() {
        ensure_focused_window(scope, f.0)?;
        if unsafe { is_secure_field(f.0) } {
            return Err("type_text cannot target a secure text field".to_string());
        }
        let role = unsafe { copy_str_attr(f.0, "AXRole") }.unwrap_or_default();
        if is_non_text_value_role(&role) {
            return Err(format!(
                "the focused {role} has a formatted AXValue; enter digits with press_key or use its increment/decrement action"
            ));
        }
        if unsafe { is_settable(f.0, "AXSelectedText") } {
            let expected = unsafe { selected_replacement(f.0, text) };
            let attr = ax_attr("AXSelectedText");
            let replacement = CFString::new(text);
            let error = unsafe {
                AXUIElementSetAttributeValue(
                    f.0,
                    attr.as_concrete_TypeRef(),
                    replacement.as_CFTypeRef(),
                )
            };
            if error != 0 {
                return Err(format!(
                    "AX text insertion returned {error}; inspect the target before retrying"
                ));
            }
            outcome::via("ax_value");
            return Ok(value_readback(
                unsafe { copy_value_text(f.0) },
                expected.as_deref(),
                "AX 接受了选区文本写入",
            ));
        }
    }
    if focused.is_none() {
        ensure_app_focused_window(scope, pid)?;
    }
    // 每个请求只选择一条输入路径；异步 AX 观察缺失不能触发再次输入。
    do_type_charwise(text, pid)?;
    outcome::via("pid_key_event");
    let actual = focused
        .as_ref()
        .and_then(|f| unsafe { copy_value_text(f.0) });
    Ok(value_readback(
        actual,
        None,
        &format!("posted {} characters", text.chars().count()),
    ))
}

fn do_type_charwise(text: &str, pid: i32) -> Result<(), String> {
    let src = source()?;
    for ch in text.chars() {
        let value = ch.to_string();
        let down = CGEvent::new_keyboard_event(src.clone(), 0, true).map_err(|_| {
            "failed to create key down; prior characters may have been posted".to_string()
        })?;
        let up = CGEvent::new_keyboard_event(src.clone(), 0, false).map_err(|_| {
            "failed to create key up; prior characters may have been posted".to_string()
        })?;
        down.set_string(&value);
        up.set_string(&value);
        post(&down, pid);
        post(&up, pid);
    }
    Ok(())
}

pub(super) fn do_press_key(scope: &ComputerScope, combo: &str) -> Result<String, String> {
    let (flags, code) = parse_combo(combo)?;
    let pid = pid_or_refuse(target_pid(scope)?)?;
    let key_tok = combo
        .split('+')
        .filter(|s| !s.is_empty())
        .next_back()
        .unwrap_or("");
    let cmdish = flags.contains(CGEventFlags::CGEventFlagCommand)
        || flags.contains(CGEventFlags::CGEventFlagControl)
        || flags.contains(CGEventFlags::CGEventFlagAlternate);
    if cmdish {
        let mask = menu_modifier_mask(flags);
        if let Some(hit) = unsafe { find_menu_item(pid, key_tok, code, mask) } {
            let act = ax_attr("AXPress");
            let error = unsafe { AXUIElementPerformAction(hit.item.0, act.as_concrete_TypeRef()) };
            if error != 0 {
                return Err(format!(
                    "menu action returned AXError {error}; inspect the target before retrying"
                ));
            }
            outcome::via("ax_menu_item");
            return Ok(format!(
                "API accepted `{combo}` via menu item “{}”",
                hit.path
            ));
        }
    } else if flags.is_empty() {
        let action = match key_tok.to_ascii_lowercase().as_str() {
            "return" | "enter" | "kp_enter" => Some("AXConfirm"),
            "escape" | "esc" => Some("AXCancel"),
            _ => None,
        };
        if let Some(action) = action
            && let Some(focused) = unsafe { focused_element(pid) }
            && unsafe { action_names(focused.0) }
                .iter()
                .any(|a| a == action)
        {
            ensure_focused_window(scope, focused.0)?;
            let act = ax_attr(action);
            let error = unsafe { AXUIElementPerformAction(focused.0, act.as_concrete_TypeRef()) };
            if error != 0 {
                return Err(format!(
                    "{action} returned AXError {error}; inspect the target before retrying"
                ));
            }
            outcome::via("ax_confirm_cancel");
            return Ok(format!("API accepted `{combo}` via {action}"));
        }
    }
    if requires_foreground(flags) && focused_app_pid() != Some(pid) {
        return Err(format!(
            "`{combo}` has no matching menu action and requires the target in the foreground; no key event was posted"
        ));
    }
    if let Some(focused) = unsafe { focused_element(pid) } {
        ensure_focused_window(scope, focused.0)?;
    } else {
        ensure_app_focused_window(scope, pid)?;
    }
    let src = source()?;
    let down = CGEvent::new_keyboard_event(src.clone(), code, true)
        .map_err(|_| "failed to create key down".to_string())?;
    let up = CGEvent::new_keyboard_event(src, code, false)
        .map_err(|_| "failed to create key up".to_string())?;
    down.set_flags(flags);
    up.set_flags(flags);
    post(&down, pid);
    post(&up, pid);
    outcome::via("pid_key_event");
    Ok(format!("posted `{combo}` to the target process"))
}

pub(super) fn do_set_value(
    scope: &ComputerScope,
    idx: usize,
    value: &str,
) -> Result<String, String> {
    // 同一元素引用完成写入和回读，避免 refetch 后读到另一个目标。
    with_entry(scope, idx, |e| {
        if e.ax.0.is_null() {
            return Err(
                "set_value requires an AX element; focus visual fields and use type_text".into(),
            );
        }
        if unsafe { is_secure_field(e.ax.0) } {
            return Err("set_value cannot target a secure text field".to_string());
        }
        unsafe { ax_set_value(e.ax.0, value) }.map_err(|error| {
            format!("{error}; AX write was attempted, inspect the target before retrying")
        })?;
        outcome::via("ax_value");
        Ok(value_readback(
            unsafe { copy_value_text(e.ax.0) },
            Some(value),
            &format!("AX 接受了 element {idx} 的设值"),
        ))
    })?
}

fn ensure_app_focused_window(scope: &ComputerScope, pid: i32) -> Result<(), String> {
    let app = unsafe { AXUIElementCreateApplication(pid) };
    if app.is_null() {
        return Err("the target app is unavailable".into());
    }
    let app = SendRef(app);
    if let Some(window) = unsafe { copy_elem_attr(app.0, "AXFocusedWindow") } {
        ensure_focused_window(scope, window.0)?;
    }
    // 自绘应用可能不公开 AX 焦点；此路径只承诺进程投递，不声明窗口接收或值已写入。
    Ok(())
}

fn ensure_focused_window(scope: &ComputerScope, focused: AxRef) -> Result<(), String> {
    let bound = bound_window_id(scope);
    let actual = unsafe { window_id_of(focused) };
    if bound.is_none() || actual != bound {
        return Err("the focused element is not in the observed window; select the intended field and refresh get_app_state".into());
    }
    Ok(())
}

unsafe fn selected_replacement(element: AxRef, text: &str) -> Option<String> {
    let current = unsafe { copy_value_text(element) }?;
    let value = unsafe { copy_attr(element, "AXSelectedTextRange") }?;
    if unsafe { CFGetTypeID(value) } != unsafe { AXValueGetTypeID() } {
        unsafe { CFRelease(value) };
        return None;
    }
    let mut range = CFRange {
        location: 0,
        length: 0,
    };
    let valid = unsafe {
        AXValueGetValue(
            value as *const c_void,
            AX_VALUE_CFRANGE,
            &mut range as *mut CFRange as *mut c_void,
        )
    } != 0;
    unsafe { CFRelease(value) };
    valid
        .then(|| replace_selection(&current, range.location, range.length, text))
        .flatten()
}

fn replace_selection(current: &str, location: isize, length: isize, text: &str) -> Option<String> {
    let start = usize::try_from(location).ok()?;
    let end = start.checked_add(usize::try_from(length).ok()?)?;
    let mut value = current.encode_utf16().collect::<Vec<_>>();
    if start > value.len() || end > value.len() {
        return None;
    }
    value.splice(start..end, text.encode_utf16());
    String::from_utf16(&value).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn insertion_replaces_utf16_selection_without_appending() {
        assert_eq!(replace_selection("a😀b", 1, 2, "中"), Some("a中b".into()));
        assert_eq!(replace_selection("abcd", 2, 0, "!"), Some("ab!cd".into()));
        assert_eq!(replace_selection("abc", 0, 3, ""), Some("".into()));
        assert_eq!(replace_selection("a😀b", 2, 0, "!"), None);
        assert_eq!(replace_selection("abc", -1, 0, "!"), None);
        assert_eq!(replace_selection("abc", 4, 0, "!"), None);
    }

    #[test]
    fn readback_reports_actual_value_and_match_evidence() {
        for (actual, expected, verified) in [
            (Some("actual"), Some("requested"), Some(false)),
            (Some(""), Some(""), Some(true)),
            (None, Some("requested"), None),
            (Some("actual"), None, None),
        ] {
            outcome::reset();
            let message = value_readback(actual.map(str::to_string), expected, "accepted");
            let observation = Observation::default();
            let result = Outcome::new("type_text", message.clone(), &observation, &observation);
            assert_eq!(result.value_verified, verified);
            if let Some(actual) = actual {
                assert!(message.contains(&format!("「{actual}」")));
            }
        }
    }
}
