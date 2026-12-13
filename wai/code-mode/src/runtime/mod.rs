mod callbacks;
mod globals;
mod module_loader;
mod timers;
mod value;

#[cfg(test)]
pub(crate) use value::INLINE_IMAGE_PLACEHOLDER;
#[cfg(test)]
pub(crate) use value::TRUNCATED_INLINE_IMAGE_PLACEHOLDER;

use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc as std_mpsc;
use std::thread;

use rquickjs::Context;
use rquickjs::Function;
use rquickjs::Persistent;
use rquickjs::Runtime;
use rquickjs::promise::PromiseState;
use serde::Serialize;
use serde_json::Value as JsonValue;
use tokio::sync::mpsc;
use wai_protocol::ToolName;

use crate::description::CodeModeToolKind;
use crate::description::EnabledToolMetadata;
use crate::description::ToolDefinition;
use crate::description::enabled_tool_metadata;
use crate::response::FunctionCallOutputContentItem;
use crate::service::CellId;

pub const DEFAULT_EXEC_YIELD_TIME_MS: u64 = 300_000;
pub const DEFAULT_WAIT_YIELD_TIME_MS: u64 = 300_000;
pub const DEFAULT_MAX_OUTPUT_TOKENS_PER_EXEC_CALL: usize = 10_000;
const EXIT_SENTINEL: &str = "__codex_code_mode_exit__";
const RUNTIME_MEMORY_LIMIT_BYTES: usize = 256 * 1024 * 1024;

#[derive(Clone, Debug)]
pub(crate) struct RuntimeTerminateHandle {
    terminated: Arc<AtomicBool>,
}

impl RuntimeTerminateHandle {
    fn new() -> Self {
        Self {
            terminated: Arc::new(AtomicBool::new(false)),
        }
    }

    pub(crate) fn terminate_execution(&self) -> bool {
        self.terminated.store(true, Ordering::SeqCst);
        true
    }
}

#[derive(Clone, Debug)]
pub struct ExecuteRequest {
    pub tool_call_id: String,
    pub enabled_tools: Vec<ToolDefinition>,
    pub source: String,
    pub yield_time_ms: Option<u64>,
    pub max_output_tokens: Option<usize>,
}

#[derive(Clone, Debug)]
pub struct WaitRequest {
    pub cell_id: CellId,
    pub yield_time_ms: u64,
}

#[derive(Clone, Debug)]
pub struct WaitToPendingRequest {
    pub cell_id: CellId,
}

/// Result of waiting on a code-mode cell.
///
/// The wrapped `RuntimeResponse` is the model-facing wait result. The enum
/// variant carries the extra lifecycle provenance that `RuntimeResponse` cannot:
/// a failed real cell and a missing-cell wait both use
/// `RuntimeResponse::Result { error_text: Some(..), .. }`, but only the former
/// should be treated as a code-cell lifecycle event.
#[derive(Debug, PartialEq)]
pub enum WaitOutcome {
    /// The requested code cell was live when the wait command was accepted.
    LiveCell(RuntimeResponse),
    /// The requested code cell was not live.
    MissingCell(RuntimeResponse),
}

/// Result of executing a code-mode cell until it either completes or reaches a
/// quiescent pending state.
#[derive(Debug, PartialEq)]
pub enum ExecuteToPendingOutcome {
    /// The cell is waiting for more runtime input after draining the runtime
    /// input queue that was ready at the pending boundary.
    Pending {
        cell_id: CellId,
        content_items: Vec<FunctionCallOutputContentItem>,
        /// Runtime tool-call ids emitted before this paused execution frontier
        /// sealed. Hosts can use these ids to drain their tool-call transport
        /// before surfacing the pending boundary to callers.
        pending_tool_call_ids: Vec<String>,
    },
    /// The cell reached a terminal runtime response before going pending.
    Completed(RuntimeResponse),
}

/// Result of resuming a live code-mode cell until it completes or becomes
/// quiescent again.
#[derive(Debug, PartialEq)]
pub enum WaitToPendingOutcome {
    /// The requested code cell was live when the wait command was accepted.
    LiveCell(ExecuteToPendingOutcome),
    /// The requested code cell was not live.
    MissingCell(RuntimeResponse),
}

impl From<WaitOutcome> for RuntimeResponse {
    fn from(outcome: WaitOutcome) -> Self {
        match outcome {
            WaitOutcome::LiveCell(response) | WaitOutcome::MissingCell(response) => response,
        }
    }
}

#[derive(Debug, PartialEq, Serialize)]
pub enum RuntimeResponse {
    Yielded {
        cell_id: CellId,
        content_items: Vec<FunctionCallOutputContentItem>,
    },
    Terminated {
        cell_id: CellId,
        content_items: Vec<FunctionCallOutputContentItem>,
    },
    Result {
        cell_id: CellId,
        content_items: Vec<FunctionCallOutputContentItem>,
        error_text: Option<String>,
    },
}

/// Nested tool request emitted by one code-mode cell.
///
/// Code mode owns the per-cell runtime id. Hosts should preserve it for
/// provenance/debugging, but should still assign their own runtime tool call id
/// if their tool-call graph requires globally unique ids.
#[derive(Debug)]
pub struct CodeModeNestedToolCall {
    pub cell_id: CellId,
    pub runtime_tool_call_id: String,
    pub tool_name: ToolName,
    pub tool_kind: CodeModeToolKind,
    pub input: Option<JsonValue>,
}

#[derive(Debug)]
pub(crate) enum RuntimeCommand {
    ToolResponse { id: String, result: JsonValue },
    ToolError { id: String, error_text: String },
    TimeoutFired { id: u64 },
    Terminate,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum PendingRuntimeMode {
    Continue,
    PauseUntilResumed,
}

#[derive(Debug)]
pub(crate) enum RuntimeControlCommand {
    Resume,
    Terminate,
}

#[derive(Debug)]
pub(crate) enum RuntimeEvent {
    Started,
    Pending,
    ContentItem(FunctionCallOutputContentItem),
    YieldRequested,
    ToolCall {
        id: String,
        name: ToolName,
        kind: CodeModeToolKind,
        input: Option<JsonValue>,
    },
    Notify {
        call_id: String,
        text: String,
    },
    /// 程序自述进度,面向用户(岛),不进模型上下文。
    Progress {
        text: String,
    },
    Result {
        stored_value_writes: HashMap<String, JsonValue>,
        error_text: Option<String>,
    },
}

pub(crate) fn spawn_runtime(
    stored_values: HashMap<String, JsonValue>,
    request: ExecuteRequest,
    event_tx: mpsc::UnboundedSender<RuntimeEvent>,
    pending_mode: PendingRuntimeMode,
) -> Result<
    (
        std_mpsc::Sender<RuntimeCommand>,
        std_mpsc::Sender<RuntimeControlCommand>,
        RuntimeTerminateHandle,
    ),
    String,
> {
    let (command_tx, command_rx) = std_mpsc::channel();
    let (control_tx, control_rx) = std_mpsc::channel();
    let runtime_command_tx = command_tx.clone();
    let terminate_handle = RuntimeTerminateHandle::new();
    let thread_terminate_flag = Arc::clone(&terminate_handle.terminated);
    let enabled_tools = request
        .enabled_tools
        .iter()
        .map(enabled_tool_metadata)
        .collect::<Vec<_>>();
    let config = RuntimeConfig {
        tool_call_id: request.tool_call_id,
        enabled_tools,
        source: request.source,
        stored_values,
    };

    thread::spawn(move || {
        // 运行时线程 panic 不能让 cell 永远悬挂:兜底发一个失败 Result 让上层结算。
        let panic_event_tx = event_tx.clone();
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            run_runtime(
                config,
                event_tx,
                command_rx,
                control_rx,
                pending_mode,
                thread_terminate_flag,
                runtime_command_tx,
            );
        }));
        if outcome.is_err() {
            let _ = panic_event_tx.send(RuntimeEvent::Result {
                stored_value_writes: HashMap::new(),
                error_text: Some(
                    "code runtime thread panicked; the cell was aborted".to_string(),
                ),
            });
        }
    });

    Ok((command_tx, control_tx, terminate_handle))
}

#[derive(Clone)]
struct RuntimeConfig {
    tool_call_id: String,
    enabled_tools: Vec<EnabledToolMetadata>,
    source: String,
    stored_values: HashMap<String, JsonValue>,
}

pub(super) struct PendingToolCall {
    pub(super) resolve: Persistent<Function<'static>>,
    pub(super) reject: Persistent<Function<'static>>,
}

pub(super) struct RuntimeState {
    event_tx: mpsc::UnboundedSender<RuntimeEvent>,
    pending_tool_calls: HashMap<String, PendingToolCall>,
    pending_timeouts: HashMap<u64, timers::ScheduledTimeout>,
    stored_values: HashMap<String, JsonValue>,
    stored_value_writes: HashMap<String, JsonValue>,
    enabled_tools: Vec<EnabledToolMetadata>,
    next_tool_call_id: u64,
    next_timeout_id: u64,
    tool_call_id: String,
    runtime_command_tx: std_mpsc::Sender<RuntimeCommand>,
    exit_requested: bool,
}

impl RuntimeState {
    fn clear_js_handles(&mut self) {
        self.pending_tool_calls.clear();
        self.pending_timeouts.clear();
    }
}

/// 保证所有 Persistent JS 句柄先于 Context/Runtime 释放，避免 QuickJS 析构断言触发。
struct JsHandleCleanupGuard(Rc<RefCell<RuntimeState>>);

impl Drop for JsHandleCleanupGuard {
    fn drop(&mut self) {
        self.0.borrow_mut().clear_js_handles();
    }
}

pub(super) enum CompletionState {
    Pending,
    Completed {
        stored_value_writes: HashMap<String, JsonValue>,
        error_text: Option<String>,
    },
}

fn run_runtime(
    config: RuntimeConfig,
    event_tx: mpsc::UnboundedSender<RuntimeEvent>,
    command_rx: std_mpsc::Receiver<RuntimeCommand>,
    control_rx: std_mpsc::Receiver<RuntimeControlCommand>,
    pending_mode: PendingRuntimeMode,
    terminate_flag: Arc<AtomicBool>,
    runtime_command_tx: std_mpsc::Sender<RuntimeCommand>,
) {
    let runtime = match Runtime::new() {
        Ok(runtime) => runtime,
        Err(err) => {
            send_result(
                &event_tx,
                HashMap::new(),
                Some(format!("failed to initialize code mode runtime: {err}")),
            );
            return;
        }
    };
    runtime.set_memory_limit(RUNTIME_MEMORY_LIMIT_BYTES);
    runtime.set_loader(
        module_loader::RejectModuleResolver,
        module_loader::RejectModuleLoader,
    );
    runtime.set_interrupt_handler(Some(Box::new(move || {
        terminate_flag.load(Ordering::Relaxed)
    })));

    let context = match Context::full(&runtime) {
        Ok(context) => context,
        Err(err) => {
            send_result(
                &event_tx,
                HashMap::new(),
                Some(format!("failed to create code mode context: {err}")),
            );
            return;
        }
    };

    let state = Rc::new(RefCell::new(RuntimeState {
        event_tx: event_tx.clone(),
        pending_tool_calls: HashMap::new(),
        pending_timeouts: HashMap::new(),
        stored_values: config.stored_values,
        stored_value_writes: HashMap::new(),
        enabled_tools: config.enabled_tools,
        next_tool_call_id: 1,
        next_timeout_id: 1,
        tool_call_id: config.tool_call_id,
        runtime_command_tx,
        exit_requested: false,
    }));
    let _cleanup_guard = JsHandleCleanupGuard(Rc::clone(&state));

    let init_result = context.with(|ctx| globals::install_globals(&ctx, &state));
    if let Err(error_text) = init_result {
        send_result(&event_tx, HashMap::new(), Some(error_text));
        return;
    }

    let _ = event_tx.send(RuntimeEvent::Started);

    let mut pending_promise = match context.with(|ctx| {
        module_loader::evaluate_main_module(&ctx, &state, &config.source)
    }) {
        Ok(pending_promise) => pending_promise,
        Err(error_text) => {
            capture_state_send_error(&state, &event_tx, Some(error_text));
            return;
        }
    };

    let initial_completion = context.with(|ctx| {
        module_loader::completion_state(&ctx, &state, pending_promise.as_ref())
    });
    match initial_completion {
        CompletionState::Completed {
            stored_value_writes,
            error_text,
        } => {
            send_result(&event_tx, stored_value_writes, error_text);
            return;
        }
        CompletionState::Pending => {}
    }

    loop {
        let Some(command) = next_runtime_command(&event_tx, &command_rx, &control_rx, pending_mode)
        else {
            break;
        };

        let step_result = context.with(|ctx| -> Result<bool, String> {
            let mut exited = false;
            match command {
                RuntimeCommand::Terminate => return Ok(true),
                RuntimeCommand::ToolResponse { id, result } => {
                    module_loader::resolve_tool_response(&ctx, &state, &id, Ok(result))?;
                }
                RuntimeCommand::ToolError { id, error_text } => {
                    module_loader::resolve_tool_response(&ctx, &state, &id, Err(error_text))?;
                }
                RuntimeCommand::TimeoutFired { id } => {
                    exited = timers::invoke_timeout_callback(&ctx, &state, id)?;
                }
            }
            if !exited {
                exited = module_loader::drain_microtasks(&ctx, &state)?;
            }
            Ok(exited)
        });

        match step_result {
            Ok(true) => {
                if state.borrow().exit_requested {
                    capture_state_send_error(&state, &event_tx, None);
                }
                break;
            }
            Ok(false) => {}
            Err(error_text) => {
                capture_state_send_error(&state, &event_tx, Some(error_text));
                return;
            }
        }

        let (completion, settled) = context.with(|ctx| {
            let completion =
                module_loader::completion_state(&ctx, &state, pending_promise.as_ref());
            let settled = pending_promise
                .as_ref()
                .and_then(|promise| promise.clone().restore(&ctx).ok())
                .is_some_and(|promise| promise.state() != PromiseState::Pending);
            (completion, settled)
        });

        match completion {
            CompletionState::Completed {
                stored_value_writes,
                error_text,
            } => {
                send_result(&event_tx, stored_value_writes, error_text);
                return;
            }
            CompletionState::Pending => {}
        }

        if settled {
            pending_promise = None;
        }
    }
}

fn next_runtime_command(
    event_tx: &mpsc::UnboundedSender<RuntimeEvent>,
    command_rx: &std_mpsc::Receiver<RuntimeCommand>,
    control_rx: &std_mpsc::Receiver<RuntimeControlCommand>,
    pending_mode: PendingRuntimeMode,
) -> Option<RuntimeCommand> {
    loop {
        match command_rx.try_recv() {
            Ok(command) => return Some(command),
            Err(std_mpsc::TryRecvError::Disconnected) => return None,
            Err(std_mpsc::TryRecvError::Empty) => {}
        }

        let _ = event_tx.send(RuntimeEvent::Pending);
        match pending_mode {
            PendingRuntimeMode::Continue => return command_rx.recv().ok(),
            PendingRuntimeMode::PauseUntilResumed => match control_rx.recv().ok()? {
                RuntimeControlCommand::Resume => continue,
                RuntimeControlCommand::Terminate => return Some(RuntimeCommand::Terminate),
            },
        }
    }
}

fn capture_state_send_error(
    state: &Rc<RefCell<RuntimeState>>,
    event_tx: &mpsc::UnboundedSender<RuntimeEvent>,
    error_text: Option<String>,
) {
    let stored_value_writes = state.borrow().stored_value_writes.clone();
    send_result(event_tx, stored_value_writes, error_text);
}

fn send_result(
    event_tx: &mpsc::UnboundedSender<RuntimeEvent>,
    stored_value_writes: HashMap<String, JsonValue>,
    error_text: Option<String>,
) {
    let _ = event_tx.send(RuntimeEvent::Result {
        stored_value_writes,
        error_text,
    });
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::time::Duration;

    use pretty_assertions::assert_eq;
    use tokio::sync::mpsc;

    use super::ExecuteRequest;
    use super::PendingRuntimeMode;
    use super::RuntimeCommand;
    use super::RuntimeControlCommand;
    use super::RuntimeEvent;
    use super::spawn_runtime;
    use crate::FunctionCallOutputContentItem;

    fn execute_request(source: &str) -> ExecuteRequest {
        ExecuteRequest {
            tool_call_id: "call_1".to_string(),
            enabled_tools: Vec::new(),
            source: source.to_string(),
            yield_time_ms: Some(1),
            max_output_tokens: None,
        }
    }

    #[tokio::test]
    async fn terminate_execution_stops_cpu_bound_module() {
        let (event_tx, mut event_rx) = mpsc::unbounded_channel();
        let (_runtime_tx, _runtime_control_tx, runtime_terminate_handle) = spawn_runtime(
            HashMap::new(),
            execute_request("while (true) {}"),
            event_tx,
            PendingRuntimeMode::Continue,
        )
        .unwrap();

        let started_event = tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(started_event, RuntimeEvent::Started));

        assert!(runtime_terminate_handle.terminate_execution());

        let result_event = tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
            .await
            .unwrap()
            .unwrap();
        let RuntimeEvent::Result { error_text, .. } = result_event else {
            panic!("expected runtime result after termination");
        };
        assert!(error_text.is_some());

        assert!(
            tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
                .await
                .unwrap()
                .is_none()
        );
    }

    #[tokio::test]
    async fn pending_mode_freezes_runtime_commands_until_resume() {
        let (event_tx, mut event_rx) = mpsc::unbounded_channel();
        let (runtime_tx, runtime_control_tx, _runtime_terminate_handle) = spawn_runtime(
            HashMap::new(),
            execute_request(
                r#"
await new Promise((resolve) => setTimeout(resolve, 60_000));
text("after");
await new Promise(() => {});
"#,
            ),
            event_tx,
            PendingRuntimeMode::PauseUntilResumed,
        )
        .unwrap();

        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
                .await
                .unwrap()
                .unwrap(),
            RuntimeEvent::Started
        ));
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
                .await
                .unwrap()
                .unwrap(),
            RuntimeEvent::Pending
        ));

        runtime_tx
            .send(RuntimeCommand::TimeoutFired { id: 1 })
            .unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(100), event_rx.recv())
                .await
                .is_err()
        );

        runtime_control_tx
            .send(RuntimeControlCommand::Resume)
            .unwrap();

        let content_event = tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
            .await
            .unwrap()
            .unwrap();
        let RuntimeEvent::ContentItem(FunctionCallOutputContentItem::InputText { text }) =
            content_event
        else {
            panic!("expected resumed runtime output");
        };
        assert_eq!(text, "after");
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), event_rx.recv())
                .await
                .unwrap()
                .unwrap(),
            RuntimeEvent::Pending
        ));

        runtime_control_tx
            .send(RuntimeControlCommand::Terminate)
            .unwrap();
    }
}
