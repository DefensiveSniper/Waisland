//! 执行回执与 AX 观察分别记录；AX 变化不代表用户目标已经完成。
//! 文本、JSON 和事件流共用同一份结果。

use std::cell::Cell;

thread_local! {
    static PATH: Cell<Option<&'static str>> = const { Cell::new(None) };
    static VALUE_VERIFIED: Cell<Option<bool>> = const { Cell::new(None) };
}

pub(crate) fn via(path: &'static str) {
    PATH.with(|p| p.set(Some(path)));
}

pub(crate) fn verify_value(matches: bool) {
    VALUE_VERIFIED.with(|v| v.set(Some(matches)));
}

pub(crate) fn reset() {
    PATH.with(|p| p.set(None));
    VALUE_VERIFIED.with(|v| v.set(None));
}

/// 缺失与空值不同；只有两次都可读的字段才能提供比较证据。
#[derive(Default, PartialEq, Clone)]
pub(crate) struct Observation {
    pub(crate) focus_role: Option<String>,
    pub(crate) focus_label: Option<String>,
    pub(crate) focus_value: Option<String>,
    pub(crate) window_title: Option<String>,
    pub(crate) tree_fp: Option<u64>,
    pub(crate) target_value: Option<String>,
    pub(crate) scroll: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) enum Effect {
    Changed,
    Unchanged,
    Unobserved,
}

impl Effect {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Effect::Changed => "changed",
            Effect::Unchanged => "unchanged",
            Effect::Unobserved => "unobserved",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) enum Execution {
    Accepted,
    Posted,
}

impl Execution {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Accepted => "accepted",
            Self::Posted => "posted",
        }
    }

    fn for_path(path: &str) -> Option<Self> {
        match path {
            "ax_press" | "ax_select" | "ax_focus" | "ax_open" | "ax_value" | "ax_menu_item"
            | "ax_confirm_cancel" | "ax_scroll" | "ax_window" | "ax_action" | "ax_selection" => {
                Some(Self::Accepted)
            }
            "window_event" | "pid_key_event" => Some(Self::Posted),
            _ => None,
        }
    }
}

#[derive(Clone, PartialEq, Debug)]
pub(crate) struct Change {
    pub(crate) kind: &'static str,
    pub(crate) to: String,
}

#[derive(Clone)]
pub(crate) struct Outcome {
    pub(crate) action: String,
    pub(crate) message: String,
    pub(crate) execution: Option<Execution>,
    pub(crate) value_verified: Option<bool>,
    pub(crate) effect: Effect,
    pub(crate) changes: Vec<Change>,
    pub(crate) path: Option<&'static str>,
}

fn truncate(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    let cut: String = s.chars().take(max).collect();
    format!("{cut}…")
}

fn changed<T: PartialEq>(before: &Option<T>, after: &Option<T>) -> bool {
    matches!((before, after), (Some(a), Some(b)) if a != b)
}

fn comparable<T>(before: &Option<T>, after: &Option<T>) -> bool {
    before.is_some() && after.is_some()
}

fn can_compare(before: &Observation, after: &Observation) -> bool {
    comparable(&before.focus_role, &after.focus_role)
        || comparable(&before.focus_label, &after.focus_label)
        || comparable(&before.focus_value, &after.focus_value)
        || comparable(&before.target_value, &after.target_value)
        || comparable(&before.scroll, &after.scroll)
        || comparable(&before.window_title, &after.window_title)
        || comparable(&before.tree_fp, &after.tree_fp)
}

pub(crate) fn diff(before: &Observation, after: &Observation) -> Vec<Change> {
    let mut out = Vec::new();
    if changed(&before.focus_role, &after.focus_role)
        || changed(&before.focus_label, &after.focus_label)
    {
        let role = after.focus_role.as_deref().unwrap_or("unknown");
        let role = role.strip_prefix("AX").unwrap_or(role);
        let label = after.focus_label.as_deref().unwrap_or_default();
        let to = if label.is_empty() {
            role.to_string()
        } else {
            format!("{role}「{}」", truncate(label, 40))
        };
        out.push(Change { kind: "focus", to });
    }
    let focus_value_changed = changed(&before.focus_value, &after.focus_value);
    for (kind, old, new, limit) in [
        ("focus_value", &before.focus_value, &after.focus_value, 40),
        (
            "target_value",
            &before.target_value,
            &after.target_value,
            40,
        ),
        ("scroll_position", &before.scroll, &after.scroll, 80),
        (
            "window_title",
            &before.window_title,
            &after.window_title,
            50,
        ),
    ] {
        if kind == "target_value" && focus_value_changed && new == &after.focus_value {
            continue;
        }
        if changed(old, new) {
            out.push(Change {
                kind,
                to: truncate(new.as_deref().unwrap(), limit),
            });
        }
    }
    if changed(&before.tree_fp, &after.tree_fp) && out.is_empty() {
        out.push(Change {
            kind: "structure",
            to: String::new(),
        });
    }
    out
}

impl Outcome {
    pub(crate) fn new(
        action: &str,
        message: String,
        before: &Observation,
        after: &Observation,
    ) -> Self {
        let changes = diff(before, after);
        let effect = if !changes.is_empty() {
            Effect::Changed
        } else if can_compare(before, after) {
            Effect::Unchanged
        } else {
            Effect::Unobserved
        };
        let path = PATH.with(Cell::take);
        Outcome {
            action: action.to_string(),
            message,
            execution: path.and_then(Execution::for_path),
            value_verified: VALUE_VERIFIED.with(Cell::take),
            effect,
            changes,
            path,
        }
    }

    pub(crate) fn render_text(&self) -> String {
        let receipt = match self.execution {
            Some(Execution::Accepted) => "API 已接受",
            Some(Execution::Posted) => "事件已投递",
            None => "执行状态未分类",
        };
        let evidence = match self.effect {
            Effect::Changed => self
                .changes
                .iter()
                .map(render_change)
                .collect::<Vec<_>>()
                .join(";"),
            Effect::Unchanged => "可比较的 AX 字段未变化".to_string(),
            Effect::Unobserved => "缺少可比较的 AX 观察".to_string(),
        };
        let next = if self.effect == Effect::Unchanged
            && matches!(self.action.as_str(), "click" | "press_key")
        {
            ";重复前先使用 wait 或 get_app_state 核对结果"
        } else {
            ""
        };
        format!(
            "{};{};AX 观察：{}（不代表目标任务完成）{}",
            self.message, receipt, evidence, next
        )
    }

    pub(crate) fn changes_json(&self) -> serde_json::Value {
        serde_json::Value::Array(
            self.changes
                .iter()
                .map(|c| {
                    serde_json::json!({
                        "kind": c.kind, "to": c.to
                    })
                })
                .collect(),
        )
    }

    pub(crate) fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "ok": true,
            "action": self.action,
            "result": self.render_text(),
            "execution": self.execution.map(Execution::as_str),
            "value_verified": self.value_verified,
            "effect": self.effect.as_str(),
            "effect_scope": "accessibility",
            "changes": self.changes_json(),
            "path": self.path,
        })
    }
}

fn render_change(c: &Change) -> String {
    match c.kind {
        "focus" => format!("焦点→{}", c.to),
        "focus_value" => format!("焦点值→「{}」", c.to),
        "target_value" => format!("目标值→「{}」", c.to),
        "window_title" => format!("窗口标题→「{}」", c.to),
        "scroll_position" => format!("滚动位置→{}", c.to),
        _ => "结构/文字变化".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn value(value: &str) -> Observation {
        Observation {
            target_value: Some(value.into()),
            ..Default::default()
        }
    }

    #[test]
    fn unavailable_values_are_not_changes() {
        let missing = Observation::default();
        for (before, after) in [
            (value("a"), missing.clone()),
            (missing.clone(), value("a")),
            (missing.clone(), missing),
        ] {
            let o = Outcome::new("set_value", "receipt".into(), &before, &after);
            assert_eq!(o.effect, Effect::Unobserved);
            assert!(o.changes.is_empty());
        }
    }

    #[test]
    fn clearing_a_value_is_a_change() {
        let o = Outcome::new("set_value", "receipt".into(), &value("a"), &value(""));
        assert_eq!(o.effect, Effect::Changed);
        assert_eq!(
            o.changes,
            vec![Change {
                kind: "target_value",
                to: "".into()
            }]
        );
    }

    #[test]
    fn focus_change_does_not_verify_target_value() {
        reset();
        let before = Observation {
            focus_role: Some("AXButton".into()),
            ..Default::default()
        };
        let after = Observation {
            focus_role: Some("AXTextField".into()),
            ..Default::default()
        };
        let o = Outcome::new("click", "receipt".into(), &before, &after);
        assert_eq!(o.effect, Effect::Changed);
        assert_eq!(o.value_verified, None);
    }

    #[test]
    fn execution_classification_is_independent_of_effect() {
        for (path, execution) in [
            ("ax_value", Some("accepted")),
            ("pid_key_event", Some("posted")),
            ("unknown", None),
        ] {
            reset();
            via(path);
            let v = Outcome::new("type_text", "receipt".into(), &value("a"), &value("a")).to_json();
            assert_eq!(v["execution"].as_str(), execution);
            assert_eq!(v["effect"], "unchanged");
            assert_eq!(v["effect_scope"], "accessibility");
        }
    }

    #[test]
    fn verification_is_consumed_per_action() {
        reset();
        verify_value(false);
        let o = Outcome::new("type_text", "receipt".into(), &value("a"), &value("b"));
        assert_eq!(o.value_verified, Some(false));
        assert_eq!(o.to_json()["value_verified"], false);
        let next = Outcome::new("click", "receipt".into(), &value("b"), &value("b"));
        assert_eq!(next.value_verified, None);
        assert!(next.render_text().contains("重复前先"));
    }
}
