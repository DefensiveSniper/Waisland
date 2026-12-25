use crate::session::session::Session;
use crate::session::turn_context::TurnContext;
use crate::tools::context::ToolCallSource;
use wai_protocol::openai_models::ToolMode;

#[derive(Clone, Debug)]
pub(crate) struct ComputerScope {
    pub(crate) session_id: String,
    pub(crate) thread_id: String,
    pub(crate) turn_id: String,
    /// exec 程序内嵌套调用的来源 cell;None = 模型直调。
    pub(crate) code_mode_cell: Option<String>,
    pub(super) history: Option<super::step_history::StepHistory>,
    /// code-first 导流开关(code mode 启用且配置未关逃生口)。
    pub(crate) code_first: bool,
}

// 快照键 = 身份三元组;调用来源(code_mode_cell/code_first)刻意不参与相等性,
// 让直调观察与 exec 内动作共享同一份快照与元素索引。
impl PartialEq for ComputerScope {
    fn eq(&self, other: &Self) -> bool {
        self.identity() == other.identity()
    }
}
impl Eq for ComputerScope {}
impl PartialOrd for ComputerScope {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for ComputerScope {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.identity().cmp(&other.identity())
    }
}

impl ComputerScope {
    /// Builds the identity that owns a computer snapshot for one model turn.
    pub(crate) async fn from_invocation(
        session: &Session,
        turn: &TurnContext,
        source: &ToolCallSource,
        call_id: &str,
    ) -> Self {
        let code_mode_cell = match source {
            ToolCallSource::CodeMode { cell_id, .. } => Some(cell_id.clone()),
            ToolCallSource::Direct => None,
        };
        let history = if turn.config.ephemeral {
            None
        } else {
            let owner = match code_mode_cell.as_deref() {
                Some(cell) => session
                    .services
                    .code_mode_service
                    .cell_info(cell)
                    .map(|info| (info.turn_id, info.call_id)),
                None => Some((turn.sub_id.clone(), call_id.to_owned())),
            };
            let rollout = session.current_rollout_path().await.ok().flatten();
            owner.and_then(|(turn_id, owner_id)| {
                super::step_history::StepHistory::at(rollout.as_deref()?, &turn_id, owner_id)
            })
        };
        let code_first = matches!(turn.tool_mode, ToolMode::CodeMode | ToolMode::CodeModeOnly)
            && turn.config.code_mode.computer_code_first;
        Self {
            session_id: session.session_id().to_string(),
            thread_id: session.thread_id().to_string(),
            turn_id: turn.sub_id.clone(),
            code_mode_cell,
            history,
            code_first,
        }
    }

    fn identity(&self) -> (&str, &str, &str) {
        (&self.session_id, &self.thread_id, &self.turn_id)
    }

    /// Formats a short identity for diagnostics without exposing bulky context.
    pub(crate) fn short_label(&self) -> String {
        format!("thread={} turn={}", self.thread_id, self.turn_id)
    }
}
