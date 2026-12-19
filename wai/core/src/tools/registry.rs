use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

use crate::function_tool::FunctionCallError;
use crate::hook_runtime::PreToolUseHookResult;
use crate::hook_runtime::record_additional_contexts;
use crate::hook_runtime::run_post_tool_use_hooks;
use crate::hook_runtime::run_pre_tool_use_hooks;
use crate::session::turn_context::TurnContext;
use crate::tools::context::FunctionToolOutput;
use crate::tools::context::ToolCallSource;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::credential_vault;
use crate::tools::flat_tool_name;
use crate::tools::handlers::island_common::allowed_in_wrapup;
use crate::tools::handlers::multi_agents_spec::MULTI_AGENT_V1_NAMESPACE;
use crate::tools::hook_names::HookToolName;
use crate::tools::lifecycle::notify_tool_finish;
use crate::tools::lifecycle::notify_tool_start;
use crate::tools::tool_dispatch_trace::ToolDispatchTrace;
use crate::util::error_or_panic;
use futures::future::BoxFuture;
use serde_json::Value;
use wai_analytics::ToolCallFact;
use wai_analytics::ToolCallStatus;
use wai_analytics::build_track_events_context;
use wai_extension_api::ToolCallOutcome;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_protocol::models::ResponseInputItem;
use wai_protocol::protocol::EventMsg;
use wai_tools::ToolName;
use wai_tools::ToolSearchInfo;
use wai_tools::ToolSpec;

pub(crate) type ToolTelemetryTags = Vec<(&'static str, String)>;

pub use wai_tools::ToolExecutor;
pub use wai_tools::ToolExposure;

/// Typed runtime contract for locally executed tools.
///
/// Implementers provide the shared `ToolExecutor` behavior plus optional
/// core-owned metadata for hooks, telemetry, tool search, and argument diffs.
pub(crate) trait CoreToolRuntime: ToolExecutor<ToolInvocation> {
    fn is_island_tool(&self) -> bool {
        false
    }

    fn matches_kind(&self, payload: &ToolPayload) -> bool {
        matches!(
            payload,
            ToolPayload::Function { .. } | ToolPayload::ToolSearch { .. }
        )
    }

    /// Whether cancellation should let the handler finish teardown before the
    /// host returns an aborted tool response.
    fn waits_for_runtime_cancellation(&self) -> bool {
        false
    }

    fn telemetry_tags<'a>(
        &'a self,
        _invocation: &'a ToolInvocation,
    ) -> BoxFuture<'a, ToolTelemetryTags> {
        Box::pin(async { Vec::new() })
    }

    fn post_tool_use_payload(
        &self,
        invocation: &ToolInvocation,
        result: &dyn ToolOutput,
    ) -> Option<PostToolUsePayload> {
        let ToolPayload::Function { arguments } = &invocation.payload else {
            return None;
        };

        Some(PostToolUsePayload {
            tool_name: function_hook_tool_name(invocation),
            tool_use_id: result.post_tool_use_id(&invocation.call_id),
            tool_input: result
                .post_tool_use_input(&invocation.payload)
                .unwrap_or_else(|| function_hook_tool_input(arguments)),
            tool_response: result
                .post_tool_use_response(&invocation.call_id, &invocation.payload)
                .or_else(|| {
                    // Most function tools can expose their model-facing output
                    // as the hook response. Outputs with a more stable hook
                    // contract should override post_tool_use_response above.
                    let ResponseInputItem::FunctionCallOutput {
                        output: FunctionCallOutputPayload { body, .. },
                        ..
                    } = result.to_response_item(&invocation.call_id, &invocation.payload)
                    else {
                        return None;
                    };

                    serde_json::to_value(body).ok()
                })?,
        })
    }

    fn pre_tool_use_payload(&self, invocation: &ToolInvocation) -> Option<PreToolUsePayload> {
        let ToolPayload::Function { arguments } = &invocation.payload else {
            return None;
        };

        Some(PreToolUsePayload {
            tool_name: function_hook_tool_name(invocation),
            tool_input: function_hook_tool_input(arguments),
        })
    }

    /// Rebuilds a tool invocation from hook-facing `tool_input`.
    ///
    /// Tools that opt into input-rewriting hooks should invert the same stable
    /// hook contract they expose from `pre_tool_use_payload`.
    fn with_updated_hook_input(
        &self,
        invocation: ToolInvocation,
        updated_input: Value,
    ) -> Result<ToolInvocation, FunctionCallError> {
        let ToolPayload::Function { .. } = &invocation.payload else {
            return Err(FunctionCallError::RespondToModel(
                "hook input rewrite received unsupported function tool payload".to_string(),
            ));
        };

        let arguments = serde_json::to_string(&updated_input).map_err(|err| {
            FunctionCallError::RespondToModel(format!(
                "failed to serialize rewritten {} arguments: {err}",
                flat_tool_name(&invocation.tool_name)
            ))
        })?;
        Ok(ToolInvocation {
            payload: ToolPayload::Function { arguments },
            ..invocation
        })
    }

    /// Creates an optional consumer for streamed tool argument diffs.
    fn create_diff_consumer(&self) -> Option<Box<dyn ToolArgumentDiffConsumer>> {
        None
    }
}

/// Consumes streamed argument diffs for a tool call and emits protocol events
/// derived from partial tool input.
pub(crate) trait ToolArgumentDiffConsumer: Send {
    /// Consume the next argument diff for a tool call.
    fn consume_diff(&mut self, turn: &TurnContext, call_id: String, diff: &str)
    -> Option<EventMsg>;

    /// Finish consuming argument diffs before the tool call completes.
    fn finish(&mut self) -> Result<Option<EventMsg>, FunctionCallError> {
        Ok(None)
    }
}

pub(crate) struct AnyToolResult {
    pub(crate) call_id: String,
    pub(crate) payload: ToolPayload,
    pub(crate) result: Box<dyn ToolOutput>,
    pub(crate) post_tool_use_payload: Option<PostToolUsePayload>,
}

impl AnyToolResult {
    pub(crate) fn into_response(self) -> ResponseInputItem {
        let Self {
            call_id,
            payload,
            result,
            ..
        } = self;
        result.to_response_item(&call_id, &payload)
    }

    pub(crate) fn code_mode_result(self) -> serde_json::Value {
        let Self {
            payload, result, ..
        } = self;
        result.code_mode_result(&payload)
    }
}

struct PostToolUseFeedbackOutput {
    original: Box<dyn ToolOutput>,
    model_visible: FunctionToolOutput,
}

impl ToolOutput for PostToolUseFeedbackOutput {
    fn success_for_logging(&self) -> bool {
        self.original.success_for_logging()
    }

    fn exit_code(&self) -> Option<i32> {
        self.original.exit_code()
    }

    fn to_response_item(&self, call_id: &str, payload: &ToolPayload) -> ResponseInputItem {
        self.model_visible.to_response_item(call_id, payload)
    }

    fn code_mode_result(&self, payload: &ToolPayload) -> Value {
        self.original.code_mode_result(payload)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PreToolUsePayload {
    /// Hook-facing tool name model.
    ///
    /// The canonical name is serialized to hook stdin, while aliases are used
    /// only for matcher compatibility.
    pub(crate) tool_name: HookToolName,
    /// Tool-specific input exposed at `tool_input`.
    ///
    /// Shell-like tools use `{ "command": ... }`; MCP tools use their resolved
    /// JSON arguments.
    pub(crate) tool_input: Value,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct PostToolUsePayload {
    /// Hook-facing tool name model.
    ///
    /// The canonical name is serialized to hook stdin, while aliases are used
    /// only for matcher compatibility.
    pub(crate) tool_name: HookToolName,
    /// The originating tool-use id exposed at `tool_use_id`.
    pub(crate) tool_use_id: String,
    /// Tool-specific input exposed at `tool_input`.
    pub(crate) tool_input: Value,
    /// Tool result exposed at `tool_response`.
    pub(crate) tool_response: Value,
}

pub(crate) fn override_tool_exposure(
    handler: Arc<dyn CoreToolRuntime>,
    exposure: ToolExposure,
) -> Arc<dyn CoreToolRuntime> {
    if handler.exposure() == exposure {
        return handler;
    }

    Arc::new(ExposureOverride { handler, exposure })
}

struct ExposureOverride {
    handler: Arc<dyn CoreToolRuntime>,
    exposure: ToolExposure,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for ExposureOverride {
    fn tool_name(&self) -> ToolName {
        self.handler.tool_name()
    }

    fn spec(&self) -> ToolSpec {
        self.handler.spec()
    }

    fn exposure(&self) -> ToolExposure {
        self.exposure
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        self.exposure != ToolExposure::Hidden && self.handler.supports_parallel_tool_calls()
    }

    fn search_info(&self) -> Option<ToolSearchInfo> {
        self.handler.search_info()
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        self.handler.handle(invocation).await
    }
}

impl CoreToolRuntime for ExposureOverride {
    fn is_island_tool(&self) -> bool {
        self.handler.is_island_tool()
    }

    fn matches_kind(&self, payload: &ToolPayload) -> bool {
        self.handler.matches_kind(payload)
    }

    fn waits_for_runtime_cancellation(&self) -> bool {
        self.handler.waits_for_runtime_cancellation()
    }

    fn pre_tool_use_payload(&self, invocation: &ToolInvocation) -> Option<PreToolUsePayload> {
        self.handler.pre_tool_use_payload(invocation)
    }

    fn post_tool_use_payload(
        &self,
        invocation: &ToolInvocation,
        result: &dyn ToolOutput,
    ) -> Option<PostToolUsePayload> {
        self.handler.post_tool_use_payload(invocation, result)
    }

    fn with_updated_hook_input(
        &self,
        invocation: ToolInvocation,
        updated_input: Value,
    ) -> Result<ToolInvocation, FunctionCallError> {
        self.handler
            .with_updated_hook_input(invocation, updated_input)
    }

    fn telemetry_tags<'a>(
        &'a self,
        invocation: &'a ToolInvocation,
    ) -> BoxFuture<'a, ToolTelemetryTags> {
        self.handler.telemetry_tags(invocation)
    }

    fn create_diff_consumer(&self) -> Option<Box<dyn ToolArgumentDiffConsumer>> {
        self.handler.create_diff_consumer()
    }
}

pub struct ToolRegistry {
    tools: HashMap<ToolName, Arc<dyn CoreToolRuntime>>,
}

impl ToolRegistry {
    fn new(tools: HashMap<ToolName, Arc<dyn CoreToolRuntime>>) -> Self {
        Self { tools }
    }

    pub(crate) fn from_tools(tools: impl IntoIterator<Item = Arc<dyn CoreToolRuntime>>) -> Self {
        let mut tools_by_name = HashMap::new();
        for tool in tools {
            let name = tool.tool_name();
            if tools_by_name.contains_key(&name) {
                error_or_panic(format!("tool {name} already registered"));
                continue;
            }
            tools_by_name.insert(name, tool);
        }
        Self::new(tools_by_name)
    }

    #[cfg(test)]
    pub(crate) fn empty_for_test() -> Self {
        Self::new(HashMap::new())
    }

    #[cfg(test)]
    pub(crate) fn with_handler_for_test<T>(handler: Arc<T>) -> Self
    where
        T: CoreToolRuntime + 'static,
    {
        let name = handler.tool_name();
        Self::new(HashMap::from([(name, handler as Arc<dyn CoreToolRuntime>)]))
    }

    fn tool(&self, name: &ToolName) -> Option<Arc<dyn CoreToolRuntime>> {
        if let Some(tool) = self.tools.get(name) {
            return Some(Arc::clone(tool));
        }
        // 兜底:来电不带 namespace 时依次尝试——
        // 1) 摊平名精确反查:anthropic / chat wire 把 namespace 工具按 ToolName::flattened_name
        //    摊平下发,回程只带摊平名;唯一性由 MCP 工具名分配保证。
        // 2) 裸名唯一匹配:部分转译网关(如 new-api 的 xAI 通道)把 namespace 工具摊平后回程只带
        //    裸名;裸名在注册表里跨 namespace 唯一则按唯一匹配路由(MCP handler 转发用的是自存
        //    tool_info,与来电名无关,安全)。撞名有歧义或来电本身带 namespace 时不猜,维持原
        //    miss → "unsupported call"。
        if name.namespace.is_none() {
            if let Some((_, tool)) = self
                .tools
                .iter()
                .find(|(key, _)| key.namespace.is_some() && key.flattened_name() == name.name)
            {
                return Some(Arc::clone(tool));
            }
            let mut matches = self
                .tools
                .iter()
                .filter(|(key, _)| key.namespace.is_some() && key.name == name.name)
                .map(|(_, tool)| tool);
            if let (Some(tool), None) = (matches.next(), matches.next()) {
                return Some(Arc::clone(tool));
            }
        }
        None
    }

    #[cfg(test)]
    pub(crate) fn tool_names_for_test(&self) -> Vec<ToolName> {
        let mut names = self.tools.keys().cloned().collect::<Vec<_>>();
        names.sort();
        names
    }

    #[cfg(test)]
    pub(crate) fn tool_exposure(&self, name: &ToolName) -> Option<ToolExposure> {
        self.tools.get(name).map(|tool| tool.exposure())
    }

    pub(crate) fn create_diff_consumer(
        &self,
        name: &ToolName,
    ) -> Option<Box<dyn ToolArgumentDiffConsumer>> {
        self.tool(name)?.create_diff_consumer()
    }

    pub(crate) fn supports_parallel_tool_calls(&self, name: &ToolName) -> Option<bool> {
        let tool = self.tool(name)?;
        Some(tool.supports_parallel_tool_calls())
    }

    pub(crate) fn waits_for_runtime_cancellation(&self, name: &ToolName) -> Option<bool> {
        let tool = self.tool(name)?;
        Some(tool.waits_for_runtime_cancellation())
    }

    #[cfg(test)]
    pub(crate) async fn dispatch_any(
        &self,
        invocation: ToolInvocation,
    ) -> Result<AnyToolResult, FunctionCallError> {
        self.dispatch_any_with_terminal_outcome(invocation, /*terminal_outcome_reached*/ None)
            .await
    }

    #[expect(
        clippy::await_holding_invalid_type,
        reason = "tool dispatch must keep active-turn accounting atomic"
    )]
    pub(crate) async fn dispatch_any_with_terminal_outcome(
        &self,
        mut invocation: ToolInvocation,
        terminal_outcome_reached: Option<Arc<AtomicBool>>,
    ) -> Result<AnyToolResult, FunctionCallError> {
        let tool_name = invocation.tool_name.clone();

        {
            let mut active = invocation.session.active_turn.lock().await;
            if let Some(active_turn) = active.as_mut() {
                let mut turn_state = active_turn.turn_state.lock().await;
                turn_state.tool_calls = turn_state.tool_calls.saturating_add(1);
            }
        }

        let dispatch_trace = ToolDispatchTrace::start(&invocation);
        let tool = match self.tool(&tool_name) {
            Some(tool) => tool,
            None => {
                let message = unsupported_tool_call_message(&invocation.payload, &tool_name);
                track_tool_call(&invocation, None, Duration::ZERO, ToolCallStatus::Rejected, None);
                let err = FunctionCallError::RespondToModel(message);
                dispatch_trace.record_failed(&err);
                return Err(err);
            }
        };
        // 经摊平名 / 裸名兜底命中时，把调用名规整为注册名：hook、遥测与 handler 看到的都是
        // 真实的 namespace 工具（例如多代理 spawn_agent 的 hook 识别依赖 namespace）
        let canonical_name = tool.tool_name();
        if canonical_name != invocation.tool_name {
            invocation.tool_name = canonical_name;
        }

        if invocation.turn.config.island_lane.as_deref() == Some("text_only")
            || (tool.is_island_tool()
                && !crate::tools::handlers::island_policy::allowed(
                    &invocation.turn,
                    &invocation.tool_name.name,
                ))
        {
            let err = FunctionCallError::RespondToModel(format!("当前角色不能调用 {tool_name}"));
            track_tool_call(
                &invocation,
                None,
                Duration::ZERO,
                ToolCallStatus::Rejected,
                None,
            );
            dispatch_trace.record_failed(&err);
            return Err(err);
        }

        // 收尾整理分身没有人看着,只放行记忆工具。
        if invocation.turn.config.island_wrapup.is_some()
            && !allowed_in_wrapup(&invocation.tool_name)
        {
            let err = FunctionCallError::RespondToModel(format!(
                "{tool_name} 在后台收尾整理里不可用,这里只能用记忆工具。"
            ));
            track_tool_call(&invocation, None, Duration::ZERO, ToolCallStatus::Rejected, None);
            dispatch_trace.record_failed(&err);
            return Err(err);
        }

        // 只读轮保留客户端工具表以复用 KV 缓存，在派发层硬拦截执行、终端、子代理与外发工具。
        if invocation.turn.read_only_tools && blocked_in_read_only_turn(&invocation.tool_name) {
            let err = FunctionCallError::RespondToModel(format!(
                "This turn is read-only; `{tool_name}` is disabled. \
                 Ask the user first and act on their reply."
            ));
            track_tool_call(&invocation, None, Duration::ZERO, ToolCallStatus::Rejected, None);
            dispatch_trace.record_failed(&err);
            return Err(err);
        }

        let mcp_server = tool
            .telemetry_tags(&invocation)
            .await
            .into_iter()
            .find_map(|(key, value)| (key == "mcp_server").then_some(value));
        if !tool.matches_kind(&invocation.payload) {
            let message = format!("tool {tool_name} invoked with incompatible payload");
            track_tool_call(
                &invocation,
                mcp_server,
                Duration::ZERO,
                ToolCallStatus::Rejected,
                None,
            );
            let err = FunctionCallError::Fatal(message);
            dispatch_trace.record_failed(&err);
            return Err(err);
        }

        notify_tool_start(&invocation).await;

        if let Some(pre_tool_use_payload) = tool.pre_tool_use_payload(&invocation) {
            match run_pre_tool_use_hooks(
                &invocation.session,
                &invocation.turn,
                invocation.call_id.clone(),
                &pre_tool_use_payload.tool_name,
                &pre_tool_use_payload.tool_input,
            )
            .await
            {
                PreToolUseHookResult::Blocked(message) => {
                    let err = FunctionCallError::RespondToModel(message);
                    dispatch_trace.record_failed(&err);
                    notify_tool_finish_if_unclaimed(
                        &invocation,
                        terminal_outcome_reached.as_deref(),
                        ToolCallOutcome::Blocked,
                    )
                    .await;
                    return Err(err);
                }
                PreToolUseHookResult::Continue {
                    updated_input: Some(updated_input),
                } => match tool.with_updated_hook_input(invocation.clone(), updated_input) {
                    Ok(updated_invocation) => {
                        invocation = updated_invocation;
                    }
                    Err(err) => {
                        dispatch_trace.record_failed(&err);
                        notify_tool_finish_if_unclaimed(
                            &invocation,
                            terminal_outcome_reached.as_deref(),
                            ToolCallOutcome::Failed {
                                handler_executed: false,
                            },
                        )
                        .await;
                        return Err(err);
                    }
                },
                PreToolUseHookResult::Continue {
                    updated_input: None,
                } => {}
            }
        }

        // 凭证占位符:按网站绑定换成原文交给工具(看不出网站先问用户),拒绝的原因告诉模型。
        // 只有工具本身拿到原文;之后的记账、钩子与输出都用占位符那一份,输出里的原文换回占位符。
        credential_vault::strip_host_claim(&invocation.tool_name, &mut invocation.payload);
        let credential_thread = invocation.session.thread_id.to_string();
        let credentials_in_play = credential_vault::has_secrets(&credential_thread);
        let placeholder_payload = invocation.payload.clone();
        let mut real_payload = None;
        if credentials_in_play || credential_vault::mentions_placeholder(&invocation.payload) {
            match credential_vault::prepare(&invocation).await {
                Ok(Some(payload)) => real_payload = Some(payload),
                Ok(None) => {}
                Err(message) => {
                    let err = FunctionCallError::RespondToModel(message);
                    dispatch_trace.record_failed(&err);
                    notify_tool_finish_if_unclaimed(
                        &invocation,
                        terminal_outcome_reached.as_deref(),
                        ToolCallOutcome::Blocked,
                    )
                    .await;
                    return Err(err);
                }
            }
        }

        let response_cell = tokio::sync::Mutex::new(None);
        let mut invocation_for_tool = invocation.clone();
        if let Some(payload) = real_payload.clone() {
            invocation_for_tool.payload = payload;
        }

        let started = Instant::now();
        let result = match handle_any_tool(tool.as_ref(), invocation_for_tool).await {
            Ok(result) => {
                let outcome = (result.result.success_for_logging(), result.result.exit_code());
                *response_cell.lock().await = Some(result);
                Ok(outcome)
            }
            Err(err) => Err(err),
        };
        let (status, exit_code) = match &result {
            Ok((true, exit_code)) => (ToolCallStatus::Completed, *exit_code),
            Ok((false, exit_code)) => (ToolCallStatus::Unsuccessful, *exit_code),
            Err(_) => (ToolCallStatus::Errored, None),
        };
        track_tool_call(&invocation, mcp_server, started.elapsed(), status, exit_code);
        let success = matches!(result, Ok((true, _)));
        let post_tool_use_payload = if success {
            let guard = response_cell.lock().await;
            guard
                .as_ref()
                .and_then(|result| result.post_tool_use_payload.clone())
        } else {
            None
        };
        let post_tool_use_outcome = if let Some(post_tool_use_payload) = post_tool_use_payload {
            Some(
                run_post_tool_use_hooks(
                    &invocation.session,
                    &invocation.turn,
                    post_tool_use_payload.tool_use_id,
                    post_tool_use_payload.tool_name.name().to_string(),
                    post_tool_use_payload.tool_name.matcher_aliases().to_vec(),
                    post_tool_use_payload.tool_input,
                    post_tool_use_payload.tool_response,
                )
                .await,
            )
        } else {
            None
        };

        if let Some(outcome) = &post_tool_use_outcome {
            record_additional_contexts(
                &invocation.session,
                &invocation.turn,
                outcome.additional_contexts.clone(),
            )
            .await;
            let replacement_text = if outcome.should_stop {
                Some(
                    outcome
                        .feedback_message
                        .clone()
                        .or_else(|| outcome.stop_reason.clone())
                        .unwrap_or_else(|| "PostToolUse hook stopped execution".to_string()),
                )
            } else {
                outcome.feedback_message.clone()
            };
            if let Some(replacement_text) = replacement_text {
                let mut guard = response_cell.lock().await;
                if let Some(mut result) = guard.take() {
                    result.result = Box::new(PostToolUseFeedbackOutput {
                        original: result.result,
                        model_visible: FunctionToolOutput::from_text(
                            replacement_text,
                            /*success*/ None,
                        ),
                    });
                    *guard = Some(result);
                }
            }
        }

        let lifecycle_outcome = match &result {
            Ok(_) => {
                let guard = response_cell.lock().await;
                match guard.as_ref() {
                    Some(result) => ToolCallOutcome::Completed {
                        success: result.result.success_for_logging(),
                    },
                    None => ToolCallOutcome::Failed {
                        handler_executed: true,
                    },
                }
            }
            Err(_) => ToolCallOutcome::Failed {
                handler_executed: true,
            },
        };
        notify_tool_finish_if_unclaimed(
            &invocation,
            terminal_outcome_reached.as_deref(),
            lifecycle_outcome,
        )
        .await;

        match result {
            Ok(_) => {
                let mut guard = response_cell.lock().await;
                let mut result = guard.take().ok_or_else(|| {
                    FunctionCallError::Fatal("tool produced no output".to_string())
                })?;
                if credentials_in_play {
                    let real = real_payload.unwrap_or_else(|| result.payload.clone());
                    result.payload = placeholder_payload;
                    result.result = Box::new(credential_vault::ScrubbedOutput {
                        thread: credential_thread,
                        original: result.result,
                        real_payload: real,
                    });
                }
                dispatch_trace.record_completed(
                    &invocation,
                    &result.call_id,
                    &result.payload,
                    result.result.as_ref(),
                );
                Ok(result)
            }
            Err(err) => {
                let err = if credentials_in_play {
                    credential_vault::scrub_error(&credential_thread, err)
                } else {
                    err
                };
                dispatch_trace.record_failed(&err);
                Err(err)
            }
        }
    }
}

/// 工具调用结局落 kernel-facts:只记标识符、耗时与退出码,参数和输出正文不落。
fn track_tool_call(
    invocation: &ToolInvocation,
    mcp_server: Option<String>,
    duration: Duration,
    status: ToolCallStatus,
    exit_code: Option<i32>,
) {
    let code_mode_cell_id = match &invocation.source {
        ToolCallSource::CodeMode { cell_id, .. } => Some(cell_id.clone()),
        ToolCallSource::Direct => None,
    };
    let session = &invocation.session;
    session.services.analytics_events_client.track_tool_call(ToolCallFact {
        tracking: build_track_events_context(
            invocation.turn.model_info.slug.clone(),
            session.thread_id.to_string(),
            invocation.turn.sub_id.clone(),
        ),
        call_id: invocation.call_id.clone(),
        tool_name: flat_tool_name(&invocation.tool_name).into_owned(),
        code_mode_cell_id,
        duration_ms: u64::try_from(duration.as_millis()).unwrap_or(u64::MAX),
        status,
        exit_code,
        mcp_server,
    });
}

async fn notify_tool_finish_if_unclaimed(
    invocation: &ToolInvocation,
    terminal_outcome_reached: Option<&AtomicBool>,
    outcome: ToolCallOutcome,
) -> bool {
    if terminal_outcome_reached.is_some_and(|reached| reached.swap(true, Ordering::AcqRel)) {
        return false;
    }

    notify_tool_finish(invocation, outcome).await;
    true
}

async fn handle_any_tool(
    tool: &dyn CoreToolRuntime,
    invocation: ToolInvocation,
) -> Result<AnyToolResult, FunctionCallError> {
    let call_id = invocation.call_id.clone();
    let payload = invocation.payload.clone();
    let output = tool.handle(invocation.clone()).await?;
    let post_tool_use_payload =
        CoreToolRuntime::post_tool_use_payload(tool, &invocation, output.as_ref());
    Ok(AnyToolResult {
        call_id,
        payload,
        result: output,
        post_tool_use_payload,
    })
}

fn function_hook_tool_name(invocation: &ToolInvocation) -> HookToolName {
    if invocation.tool_name.name == "spawn_agent"
        && matches!(
            invocation.tool_name.namespace.as_deref(),
            None | Some(MULTI_AGENT_V1_NAMESPACE)
        )
    {
        return HookToolName::spawn_agent();
    }

    HookToolName::new(flat_tool_name(&invocation.tool_name).into_owned())
}

fn function_hook_tool_input(arguments: &str) -> Value {
    if arguments.trim().is_empty() {
        return Value::Object(serde_json::Map::new());
    }

    serde_json::from_str(arguments).unwrap_or_else(|_| Value::String(arguments.to_string()))
}

fn unsupported_tool_call_message(payload: &ToolPayload, tool_name: &ToolName) -> String {
    match payload {
        ToolPayload::Custom { .. } => format!("unsupported custom tool call: {tool_name}"),
        _ => format!("unsupported call: {tool_name}"),
    }
}
/// 判断非 MCP 工具在 `read_only_tools` 轮是否禁止派发（MCP 与其余岛内工具由审批层按 readOnlyHint 拦截）。
pub(crate) fn blocked_in_read_only_turn(tool: &ToolName) -> bool {
    let is_mcp = tool
        .namespace
        .as_deref()
        .is_some_and(|ns| ns.starts_with("mcp__"));
    if is_mcp {
        return false;
    }
    tool.namespace.is_some()
        || !(matches!(
            tool.name.as_str(),
            "update_plan" | "view_image" | "tool_search"
        ) || crate::tools::handlers::island_policy::signal_tool(&tool.name))
}

#[cfg(test)]
#[path = "registry_tests.rs"]
mod tests;
