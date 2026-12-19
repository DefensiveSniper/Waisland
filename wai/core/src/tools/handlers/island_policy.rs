use std::collections::HashMap;
use std::sync::LazyLock;

use serde::Deserialize;

use crate::session::turn_context::TurnContext;

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Role {
    Main,
    Side,
    Bot,
    Job,
    Research,
    TextOnly,
}

impl Role {
    pub(crate) fn parse(lane: Option<&str>) -> Option<Self> {
        use serde::de::value::StrDeserializer;
        Self::deserialize(StrDeserializer::<serde::de::value::Error>::new(lane?)).ok()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Policy {
    roles: HashMap<Role, Vec<String>>,
    #[serde(skip)]
    tools: HashMap<String, Vec<String>>,
    child_groups: Vec<String>,
    main_only: Vec<String>,
    interactive_only: Vec<String>,
    job_tools: Vec<String>,
    signal_tools: Vec<String>,
    own_confirmation: Vec<String>,
    serial_reads: Vec<String>,
    internal_tools: HashMap<String, String>,
}

static POLICY: LazyLock<Policy> = LazyLock::new(|| {
    let mut policy: Policy = serde_json::from_str(include_str!(
        "../../../../../app-desktop/tools/runtime/island_policy.json"
    ))
    .expect("invalid island tool policy");
    for (feature, defs, _) in super::island_common::ISLAND_GROUPS.iter() {
        policy.tools.insert(
            feature.key().to_owned(),
            defs.iter().map(|d| d.name.clone()).collect(),
        );
    }
    assert_eq!(
        policy
            .internal_tools
            .get(crate::tools::credential_vault::USE_CONFIRM_TOOL)
            .map(String::as_str),
        Some("credential_request")
    );
    policy
});

pub(crate) fn owns(name: &str) -> bool {
    POLICY.tools.values().flatten().any(|tool| tool == name)
}

pub(crate) fn own_confirmation(name: &str) -> bool {
    POLICY.own_confirmation.iter().any(|tool| tool == name)
}

pub(crate) fn serial_read(name: &str) -> bool {
    POLICY.serial_reads.iter().any(|tool| tool == name)
}

pub(crate) fn signal_tool(name: &str) -> bool {
    POLICY.signal_tools.iter().any(|tool| tool == name)
}

fn permits(role: Role, child: bool, group: &str, name: &str) -> bool {
    let contains = |values: &[String], value: &str| values.iter().any(|v| v == value);
    POLICY
        .roles
        .get(&role)
        .is_some_and(|groups| contains(groups, group))
        && POLICY
            .tools
            .get(group)
            .is_some_and(|tools| contains(tools, name))
        && (role == Role::Main || !contains(&POLICY.main_only, name))
        && (!child || role == Role::Research || contains(&POLICY.child_groups, group))
        && (role != Role::Job || group != "island_jobs" || contains(&POLICY.job_tools, name))
        && (!contains(&POLICY.interactive_only, name)
            || (!child && matches!(role, Role::Main | Role::Side))
            || role == Role::Research)
}

/// 注册与实际执行使用相同的身份约束；子线程不能借用父会话的管理权限。
pub(crate) fn allowed(turn: &TurnContext, name: &str) -> bool {
    let Some(role) = Role::parse(turn.config.island_lane.as_deref()) else {
        return false;
    };
    let child = turn.session_source.is_non_root_agent();
    POLICY.tools.iter().any(|(group, tools)| {
        tools.iter().any(|tool| tool == name) && permits(role, child, group, name)
    })
}

/// 正文仅存在于当前轮。工具事件和持久历史只记录来源，构造模型请求时再填入引用。
#[derive(Default)]
pub(crate) struct SessionReferences(std::sync::Mutex<HashMap<String, String>>);

impl std::fmt::Debug for SessionReferences {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SessionReferences")
    }
}

impl SessionReferences {
    pub(super) fn store(&self, call_id: String, text: String) -> Result<String, String> {
        let source = text.lines().next().ok_or("缺少会话来源")?.to_string();
        self.0
            .lock()
            .map_err(|_| "会话引用不可用")?
            .insert(call_id, text);
        Ok(format!("{source}（仅本轮引用）"))
    }

    pub(crate) fn populate(&self, input: &mut [wai_protocol::models::ResponseItem]) {
        let Ok(records) = self.0.lock() else { return };
        if records.is_empty() {
            return;
        }
        for item in input.iter_mut().rev() {
            if let wai_protocol::models::ResponseItem::FunctionCallOutput { call_id, output } = item
                && let Some(text) = records.get(call_id)
                && output
                    .body
                    .to_text()
                    .is_some_and(|v| v.contains("（仅本轮引用）"))
            {
                output.body = wai_protocol::models::FunctionCallOutputBody::Text(text.clone());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn references_only_populate_the_active_prompt() {
        use wai_protocol::models::{FunctionCallOutputPayload, ResponseItem};
        let refs = SessionReferences::default();
        let receipt = refs
            .store("call".into(), "source\nprivate text".into())
            .unwrap();
        assert!(!receipt.contains("private"));
        let history = vec![ResponseItem::FunctionCallOutput {
            call_id: "call".into(),
            output: FunctionCallOutputPayload::from_text(receipt),
        }];
        let mut prompt = history.clone();
        refs.populate(&mut prompt);
        assert_ne!(history, prompt);
        let mut next = history.clone();
        SessionReferences::default().populate(&mut next);
        assert_eq!(history, next);
    }

    #[test]
    fn desktop_role_contract() {
        let cases: Vec<(Role, String, bool, bool, bool)> =
            serde_json::from_str(include_str!("../../../../../Tests/Contracts/roles.json"))
                .unwrap();
        for (role, tool, child, signal, expected) in cases {
            let name = POLICY.internal_tools.get(&tool).unwrap_or(&tool);
            let allowed = (!signal || signal_tool(name))
                && POLICY
                    .tools
                    .keys()
                    .any(|group| permits(role, child, group, name));
            assert_eq!(allowed, expected, "{role:?} {tool}");
        }
    }

    #[test]
    fn tools_match_their_declared_groups() {
        use super::super::island_common::parse_defs;
        let mut names = std::collections::HashSet::new();
        for (group, tools) in &POLICY.tools {
            let file = format!(
                "../../app-desktop/tools/runtime/island_specs/{}.json",
                group.trim_start_matches("island_")
            );
            let defs = parse_defs(&std::fs::read_to_string(file).unwrap());
            assert_eq!(defs.len(), tools.len());
            for def in defs {
                assert!(tools.contains(&def.name));
                assert!(names.insert(def.name));
            }
        }
        for groups in POLICY.roles.values() {
            assert!(groups.iter().all(|group| POLICY.tools.contains_key(group)));
        }
        for list in [
            &POLICY.signal_tools,
            &POLICY.job_tools,
            &POLICY.main_only,
            &POLICY.interactive_only,
            &POLICY.serial_reads,
            &POLICY.own_confirmation,
        ] {
            assert!(list.iter().all(|name| names.contains(name)));
        }
        for (alias, owner) in &POLICY.internal_tools {
            assert!(!names.contains(alias));
            assert!(names.contains(owner));
        }
    }

    #[test]
    fn roles_restrict_management_and_references() {
        assert!(permits(Role::Main, false, "island_tickets", "ticket_open"));
        assert!(permits(
            Role::Main,
            false,
            "island_sidechats",
            "read_session_reference"
        ));
        assert!(!permits(
            Role::Side,
            false,
            "island_sidechats",
            "read_session_reference"
        ));
        assert!(permits(Role::Job, false, "island_jobs", "jobs_update"));
        assert!(!permits(Role::Job, false, "island_jobs", "jobs_run"));
        assert!(!permits(
            Role::Bot,
            false,
            "island_sidechats",
            "read_sidechat"
        ));
        assert!(!permits(Role::Job, false, "island_spaces", "space_delete"));
        for (role, groups) in &POLICY.roles {
            for group in groups {
                for tool in &POLICY.tools[group] {
                    if permits(*role, true, group, tool) {
                        assert!(permits(*role, false, group, tool));
                    }
                }
            }
        }
        assert_eq!(Role::parse(Some("unknown")), None);
        assert_eq!(Role::parse(None), None);
    }
}
