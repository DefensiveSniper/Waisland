use crate::function_tool::FunctionCallError;
use crate::tools::context::FunctionToolOutput;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;
use wai_tools::ToolName;
use wai_tools::ToolSpec;

use super::ExecContext;
use super::PUBLIC_TOOL_NAME;
use super::handle_runtime_response;
use super::is_exec_tool_name;

pub struct CodeModeExecuteHandler {
    spec: ToolSpec,
    nested_tool_specs: Vec<ToolSpec>,
}

impl CodeModeExecuteHandler {
    pub(crate) fn new(spec: ToolSpec, nested_tool_specs: Vec<ToolSpec>) -> Self {
        Self {
            spec,
            nested_tool_specs,
        }
    }

    async fn execute(
        &self,
        session: std::sync::Arc<crate::session::session::Session>,
        turn: std::sync::Arc<crate::session::turn_context::TurnContext>,
        call_id: String,
        code: String,
    ) -> Result<FunctionToolOutput, FunctionCallError> {
        let args =
            wai_code_mode::parse_exec_source(&code).map_err(FunctionCallError::RespondToModel)?;
        let exec = ExecContext { session, turn };
        let enabled_tools = wai_tools::collect_code_mode_tool_definitions(&self.nested_tool_specs);
        let started_at = std::time::Instant::now();
        let started_cell = exec
            .session
            .services
            .code_mode_service
            .execute(wai_code_mode::ExecuteRequest {
                tool_call_id: call_id.clone(),
                enabled_tools,
                source: args.code.clone(),
                yield_time_ms: args.yield_time_ms,
                max_output_tokens: args.max_output_tokens,
            })
            .await
            .map_err(FunctionCallError::RespondToModel)?;
        let cell_id = started_cell.cell_id.clone();
        exec.session
            .services
            .code_mode_service
            .register_cell(&cell_id, super::CellInfo {
                call_id: call_id.clone(),
                turn_id: exec.turn.sub_id.clone(),
                description: args.description.clone(),
            });
        // 岛侧父链路:cell ↔ 本次 exec 调用 + 摘要,岛据此把动作步/进度挂到 exec 卡下。
        crate::tools::handlers::emit_code_mode_cell(
            &exec.session.thread_id().to_string(),
            cell_id.as_str(),
            call_id.as_str(),
            args.description.as_deref(),
            args.code.as_str(),
        );
        let runtime_cell_id = cell_id.to_string();
        let code_cell_trace = exec
            .session
            .services
            .rollout_thread_trace
            .start_code_cell_trace(
                exec.turn.sub_id.as_str(),
                runtime_cell_id.as_str(),
                call_id.as_str(),
                args.code.as_str(),
            );
        exec.session
            .services
            .code_mode_service
            .mark_cell_ready_for_dispatch(&cell_id);
        let response = started_cell
            .initial_response()
            .await
            .map_err(FunctionCallError::RespondToModel)?;
        // Record the raw runtime boundary. The model-visible custom-tool output
        // is produced by `handle_runtime_response` and later linked through
        // `CodeCell.output_item_ids` in the reduced trace.
        code_cell_trace.record_initial_response(&response);
        // Yielded cells keep running, so terminal lifecycle is only emitted
        // here when the first response also ended the runtime.
        if !matches!(response, wai_code_mode::RuntimeResponse::Yielded { .. }) {
            code_cell_trace.record_ended(&response);
            exec.session
                .services
                .code_mode_service
                .finish_cell_dispatch(&cell_id);
            crate::tools::handlers::emit_code_mode_cell_end(
                &exec.session.thread_id().to_string(),
                cell_id.as_str(),
                !matches!(
                    response,
                    wai_code_mode::RuntimeResponse::Result {
                        error_text: Some(_),
                        ..
                    }
                ),
                super::cell_output_text(&response).as_deref(),
            );
        }
        // 返回前等所有在途审批卡清空:模型不该在用户还面对悬空卡时拿回控制权。
        exec.session.services.user_input_gate.wait_until_clear().await;
        handle_runtime_response(&exec, response, args.max_output_tokens, started_at)
            .await
            .map_err(FunctionCallError::RespondToModel)
    }
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for CodeModeExecuteHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(PUBLIC_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        self.spec.clone()
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            call_id,
            tool_name,
            payload,
            ..
        } = invocation;

        match payload {
            ToolPayload::Custom { input } if is_exec_tool_name(&tool_name) => self
                .execute(session, turn, call_id, input)
                .await
                .map(boxed_tool_output),
            // Anthropic 系把 exec 降级成了函数工具(见 execute_spec 的 downgrade),
            // 源码从 `{"input": "<js>"}` 进来。
            ToolPayload::Function { arguments } if is_exec_tool_name(&tool_name) => {
                let source = exec_source_from_arguments(&arguments)?;
                self.execute(session, turn, call_id, source)
                    .await
                    .map(boxed_tool_output)
            }
            _ => Err(FunctionCallError::RespondToModel(format!(
                "{PUBLIC_TOOL_NAME} expects raw JavaScript source text"
            ))),
        }
    }
}

/// 从降级后的函数入参里取出脚本源码。
fn exec_source_from_arguments(arguments: &str) -> Result<String, FunctionCallError> {
    let value: serde_json::Value = serde_json::from_str(arguments).map_err(|err| {
        FunctionCallError::RespondToModel(format!(
            "{PUBLIC_TOOL_NAME} arguments must be JSON with an `input` string: {err}"
        ))
    })?;
    value
        .get("input")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| {
            FunctionCallError::RespondToModel(format!(
                "{PUBLIC_TOOL_NAME} requires an `input` string holding the JavaScript source"
            ))
        })
}

impl CoreToolRuntime for CodeModeExecuteHandler {
    fn matches_kind(&self, payload: &ToolPayload) -> bool {
        // 两种形态都收:原生 freeform 走 Custom,Anthropic 系降级后走 Function。
        matches!(
            payload,
            ToolPayload::Custom { .. } | ToolPayload::Function { .. }
        )
    }
}
