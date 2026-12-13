//! `wait_for`:等一个条件成立;`exec_stop`:停一条后台命令。
//! `wait_for` 拼成一条后台命令交给 `exec_command`,之后的显示、停止、报告与后台命令完全一样。

use crate::function_tool::FunctionCallError;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::context::FunctionToolOutput;
use crate::tools::handlers::parse_arguments;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::PreToolUsePayload;
use crate::tools::registry::ToolExecutor;
use serde::Deserialize;
use std::collections::BTreeMap;
use wai_tools::JsonSchema;
use wai_tools::ResponsesApiTool;
use wai_tools::ToolName;
use wai_tools::ToolSpec;

use super::ExecCommandHandler;
use super::ExecCommandHandlerOptions;

const DEFAULT_INTERVAL_SECONDS: u64 = 5;
const DEFAULT_TIMEOUT_SECONDS: u64 = 600;
const MAX_TIMEOUT_SECONDS: u64 = 3600;
/// 拼出来的脚本超时退出时用的退出码,报告据此写 `timeout`。
pub(crate) const WAIT_FOR_TIMEOUT_EXIT: i32 = 124;

#[derive(Debug, Deserialize)]
struct WaitForArgs {
    check: String,
    #[serde(default)]
    interval_seconds: Option<u64>,
    #[serde(default)]
    timeout_seconds: Option<u64>,
    #[serde(default)]
    description: Option<String>,
    #[serde(default)]
    workdir: Option<String>,
}

pub struct WaitForHandler {
    exec: ExecCommandHandler,
}

impl WaitForHandler {
    pub(crate) fn new(options: ExecCommandHandlerOptions) -> Self {
        Self {
            exec: ExecCommandHandler::new(options),
        }
    }
}

/// 拼成的后台脚本:每隔 interval 秒跑一次 check,成立退出 0,到时间退出 124。
pub(crate) fn wait_for_script(check: &str, interval: u64, timeout: u64) -> String {
    format!(
        "end=$((SECONDS+{timeout})); until {{ {check}\n}} >/dev/null 2>&1; do [ $SECONDS -ge $end ] && exit {WAIT_FOR_TIMEOUT_EXIT}; sleep {interval}; done; echo matched"
    )
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for WaitForHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain("wait_for")
    }

    fn spec(&self) -> ToolSpec {
        create_wait_for_tool()
    }

    async fn handle(
        &self,
        mut invocation: ToolInvocation,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let ToolPayload::Function { arguments } = &invocation.payload else {
            return Err(FunctionCallError::RespondToModel(
                "wait_for handler received unsupported payload".to_string(),
            ));
        };
        let args: WaitForArgs = parse_arguments(arguments)?;
        if args.check.trim().is_empty() {
            return Err(FunctionCallError::RespondToModel(
                "wait_for needs a non-empty `check` command".to_string(),
            ));
        }
        let interval = args.interval_seconds.unwrap_or(DEFAULT_INTERVAL_SECONDS).max(1);
        let timeout = args
            .timeout_seconds
            .unwrap_or(DEFAULT_TIMEOUT_SECONDS)
            .clamp(1, MAX_TIMEOUT_SECONDS);
        let description = args
            .description
            .filter(|text| !text.trim().is_empty())
            .unwrap_or_else(|| format!("等待：{}", args.check.trim()));
        let mut exec_args = serde_json::json!({
            "cmd": wait_for_script(&args.check, interval, timeout),
            "background": true,
            "description": description,
        });
        if let Some(workdir) = args.workdir {
            exec_args["workdir"] = serde_json::Value::String(workdir);
        }
        invocation.payload = ToolPayload::Function {
            arguments: exec_args.to_string(),
        };
        self.exec.handle(invocation).await
    }
}

impl CoreToolRuntime for WaitForHandler {
    fn matches_kind(&self, payload: &ToolPayload) -> bool {
        matches!(payload, ToolPayload::Function { .. })
    }

    fn pre_tool_use_payload(&self, _invocation: &ToolInvocation) -> Option<PreToolUsePayload> {
        None
    }
}

fn create_wait_for_tool() -> ToolSpec {
    let properties = BTreeMap::from([
        (
            "check".to_string(),
            JsonSchema::string(Some(
                "Shell command that succeeds (exit code 0) once the condition holds, e.g. `test -f out.zip` or `curl -sf localhost:3000`.".to_string(),
            )),
        ),
        (
            "interval_seconds".to_string(),
            JsonSchema::number(Some("Seconds between checks. Defaults to 5, minimum 1.".to_string())),
        ),
        (
            "timeout_seconds".to_string(),
            JsonSchema::number(Some(
                "Give up after this many seconds. Defaults to 600, maximum 3600.".to_string(),
            )),
        ),
        (
            "description".to_string(),
            JsonSchema::string(Some(
                "A short phrase saying what you are waiting for, shown to the user.".to_string(),
            )),
        ),
        (
            "workdir".to_string(),
            JsonSchema::string(Some("Working directory for the check. Defaults to the turn cwd.".to_string())),
        ),
    ]);
    ToolSpec::Function(ResponsesApiTool {
        name: "wait_for".to_string(),
        description: "Wait in the background until a condition holds. Runs `check` every `interval_seconds` and returns immediately with a session ID; you may end your turn. When the check succeeds you receive an `<exec_report status=\"matched\">`, or `status=\"timeout\"` if it never does. Use this instead of `sleep` or polling loops.".to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(properties, Some(vec!["check".to_string()]), Some(false.into())),
        output_schema: None,
    })
}

#[derive(Debug, Deserialize)]
struct ExecStopArgs {
    session_id: i32,
}

pub struct ExecStopHandler;

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for ExecStopHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain("exec_stop")
    }

    fn spec(&self) -> ToolSpec {
        let properties = BTreeMap::from([(
            "session_id".to_string(),
            JsonSchema::number(Some("Session ID of the background command to stop.".to_string())),
        )]);
        ToolSpec::Function(ResponsesApiTool {
            name: "exec_stop".to_string(),
            description: "Stop a command running in the background (started by `exec_command`, `wait_for`, or one that outlived its call). No `<exec_report>` follows for it.".to_string(),
            strict: false,
            defer_loading: None,
            parameters: JsonSchema::object(properties, Some(vec!["session_id".to_string()]), Some(false.into())),
            output_schema: None,
        })
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let ToolPayload::Function { arguments } = &invocation.payload else {
            return Err(FunctionCallError::RespondToModel(
                "exec_stop handler received unsupported payload".to_string(),
            ));
        };
        let args: ExecStopArgs = parse_arguments(arguments)?;
        let stopped = invocation
            .session
            .services
            .unified_exec_manager
            .stop_process(args.session_id, /*by_user*/ false)
            .await;
        let text = if stopped {
            format!("Stopped background command {}.", args.session_id)
        } else {
            format!("No running command with session ID {}.", args.session_id)
        };
        Ok(boxed_tool_output(FunctionToolOutput::from_text(text, Some(stopped))))
    }
}

impl CoreToolRuntime for ExecStopHandler {
    fn matches_kind(&self, payload: &ToolPayload) -> bool {
        matches!(payload, ToolPayload::Function { .. })
    }

    fn pre_tool_use_payload(&self, _invocation: &ToolInvocation) -> Option<PreToolUsePayload> {
        None
    }
}
