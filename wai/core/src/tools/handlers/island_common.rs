//! 岛内工具迁入内核的公共层:工具定义、调用方信息、Python 脚本调用与通用 handler。
//!
//! 这些工具原先由 Waisland 的岛内 MCP 提供。迁进内核后对模型是普通函数工具,
//! 但条目与审批卡仍按 MCP 工具(server `waisland`)出,岛上的显示与回放不用改。
//! 岛经环境变量告诉内核脚本目录与本会话的角色:
//! `WAI_ISLAND_TOOLS_DIR`(app-desktop/tools 或 bundle 里的 tools)、`WAI_ISLAND_LANE`(main/side/worker)。

use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::LazyLock;
use std::time::Instant;

use rmcp::model::ToolAnnotations;
use serde::Deserialize;
use serde_json::Value as JsonValue;
use tokio::io::AsyncWriteExt;
use tokio::sync::oneshot;
use wai_protocol::dynamic_tools::DynamicToolCallOutputContentItem;
use wai_protocol::dynamic_tools::DynamicToolSpec;
use wai_protocol::dynamic_tools::IslandToolCallRequest;
use wai_protocol::protocol::EventMsg;
use wai_tools::ToolExposure;
use wai_tools::ToolName;
use wai_tools::ToolSpec;
use wai_tools::dynamic_tool_to_responses_api_tool;

use crate::function_tool::FunctionCallError;
use crate::mcp_tool_call::handle_island_tool_call;
use crate::original_image_detail::can_request_original_image_detail;
use crate::session::session::Session;
use crate::session::turn_context::TurnContext;
use crate::tools::context::McpToolOutput;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;

pub(crate) const TOOLS_DIR_ENV: &str = "WAI_ISLAND_TOOLS_DIR";
pub(crate) const LANE_ENV: &str = "WAI_ISLAND_LANE";
const WRAPUP_OF_ENV: &str = "WAI_ISLAND_WRAPUP_OF";
const WRAPUP_TITLE_ENV: &str = "WAI_ISLAND_WRAPUP_TITLE";
const WRAPUP_SINCE_ENV: &str = "WAI_ISLAND_WRAPUP_SINCE";
const NO_ISLAND: &str = "岛没有接住这次调用(岛可能正在重启),稍后再试。";

/// 这个进程是某条侧聊的收尾整理分身:岛另起一个内核,从侧聊的线程 fork 出临时线程跑一轮整理。
/// 记忆写回原侧聊,请求沿用原侧聊的缓存键,只放行记忆工具(没有人看着它)。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct WrapupFork {
    /// 原侧聊的线程 id、会话条标题。
    pub(crate) thread: String,
    pub(crate) title: String,
    /// 分身起来的时间(本地 ISO 8601):这之后原侧聊记下的笔记,整份重写时要留住。
    pub(crate) since: String,
}

pub(crate) static WRAPUP_FORK: LazyLock<Option<WrapupFork>> = LazyLock::new(|| {
    let var = |key: &str| std::env::var(key).ok().filter(|s| !s.is_empty());
    Some(WrapupFork {
        thread: var(WRAPUP_OF_ENV)?,
        title: var(WRAPUP_TITLE_ENV).unwrap_or_else(|| "新会话".to_string()),
        since: var(WRAPUP_SINCE_ENV).unwrap_or_default(),
    })
});

/// 通知轮里对用户开口的工具名(见 island_notify)。
pub(crate) const TELL_USER: &str = "tell_user";

/// 收尾整理分身能用的工具。模型看到的工具表与原侧聊一致(请求前缀才对得上缓存),在派发时拦。
pub(crate) fn allowed_in_wrapup(tool: &ToolName) -> bool {
    tool.namespace.is_none()
        && matches!(
            tool.name.as_str(),
            "exec"
                | "wait"
                | "remember"
                | "recall"
                | "memory_history"
                | "session_memory_read"
                | "session_memory_note"
                | "session_memory_organize"
        )
}

/// 审批档,与岛内 MCP 原先的注解一一对应。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ApprovalClass {
    /// 只读:不问。
    ReadOnly,
    /// 写入但不破坏既有数据:不问。
    SafeWrite,
    /// 删改既有数据:按档位询问。
    Destructive,
}

impl ApprovalClass {
    pub(crate) fn annotations(self) -> ToolAnnotations {
        // openWorldHint 缺省按 true 算且与 destructiveHint 取或,写类工具两个都要标才不问。
        let (read_only, destructive, open_world) = match self {
            ApprovalClass::ReadOnly => (Some(true), None, Some(false)),
            ApprovalClass::SafeWrite => (None, Some(false), Some(false)),
            ApprovalClass::Destructive => (None, Some(true), None),
        };
        ToolAnnotations::from_raw(
            /*title*/ None,
            read_only,
            destructive,
            /*idempotent_hint*/ None,
            open_world,
        )
    }
}

/// 一个岛内工具的定义,从 `island_specs/<组>.json` 读出(描述与参数沿用迁移前岛内 MCP 的原文)。
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct IslandToolDef {
    pub(crate) name: String,
    pub(crate) description: String,
    pub(crate) input_schema: JsonValue,
    pub(crate) approval: ApprovalClass,
}

pub(crate) fn parse_defs(json: &str) -> Vec<IslandToolDef> {
    serde_json::from_str(json).unwrap_or_else(|err| panic!("island tool specs are invalid: {err}"))
}

/// 调用方会话:线程 id、角色(main/side/worker);标题按需再算(只有 remember 与会话记忆要用)。
/// 带着这一轮与调用 id,要岛执行的工具经 `forward` 交给岛。
#[derive(Clone)]
pub(crate) struct Caller {
    pub(crate) thread: String,
    pub(crate) lane: String,
    session: Option<Arc<Session>>,
    turn: Option<Arc<TurnContext>>,
    call_id: String,
    fixed_title: Option<String>,
    /// 非空 = 收尾整理分身,`thread` 与标题都是原侧聊的。
    pub(crate) wrapup: Option<WrapupFork>,
}

impl Caller {
    pub(crate) fn of(session: &Arc<Session>, turn: &Arc<TurnContext>, call_id: &str) -> Self {
        let wrapup = turn
            .config
            .island_wrapup
            .as_ref()
            .map(|cfg| WrapupFork {
                thread: cfg.thread.clone(),
                title: if cfg.title.is_empty() {
                    "新会话".to_string()
                } else {
                    cfg.title.clone()
                },
                since: cfg.since.clone(),
            })
            .or_else(|| WRAPUP_FORK.clone());
        let lane = turn
            .config
            .island_lane
            .clone()
            .or_else(|| std::env::var(LANE_ENV).ok())
            .unwrap_or_default();
        Self {
            thread: wrapup
                .as_ref()
                .map(|fork| fork.thread.clone())
                .unwrap_or_else(|| session.thread_id.to_string()),
            lane,
            session: Some(Arc::clone(session)),
            turn: Some(Arc::clone(turn)),
            call_id: call_id.to_string(),
            fixed_title: wrapup.as_ref().map(|fork| fork.title.clone()),
            wrapup,
        }
    }

    #[cfg(test)]
    pub(crate) fn fixed(thread: &str, lane: &str, title: &str) -> Self {
        Self {
            thread: thread.to_string(),
            lane: lane.to_string(),
            session: None,
            turn: None,
            call_id: String::new(),
            fixed_title: Some(title.to_string()),
            wrapup: None,
        }
    }

    /// 请岛执行这次调用(app-server 的 `island/tool/call`),等它回结果。
    /// 这一轮被中止时请求随之作废。
    pub(crate) async fn forward(&self, tool: &str, arguments: &JsonValue) -> IslandResult {
        let (Some(session), Some(turn)) = (&self.session, &self.turn) else {
            return Err(NO_ISLAND.to_string());
        };
        let (tx, rx) = oneshot::channel();
        if !register_pending(session, self.call_id.clone(), tx).await {
            return Err(NO_ISLAND.to_string());
        }
        let event = EventMsg::IslandToolCallRequest(IslandToolCallRequest {
            call_id: self.call_id.clone(),
            turn_id: turn.sub_id.clone(),
            tool: tool.to_string(),
            arguments: arguments.clone(),
        });
        session.send_event(turn, event).await;
        let response = rx.await.map_err(|_| NO_ISLAND.to_string())?;
        let text = response
            .content_items
            .into_iter()
            .filter_map(|item| match item {
                DynamicToolCallOutputContentItem::InputText { text } => Some(text),
                DynamicToolCallOutputContentItem::InputImage { .. } => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        if response.success {
            Ok(text)
        } else {
            Err(text)
        }
    }

    /// 有自己会话记忆的角色:侧聊与工单 bot。
    pub(crate) fn has_session_memory(&self) -> bool {
        self.lane == "side" || self.lane == "bot"
    }

    /// 与岛上会话条的标题同一规则:主会话固定;侧聊取 /rename 的名字,否则首条用户消息前 8 个字。
    pub(crate) async fn title(&self) -> String {
        if let Some(title) = &self.fixed_title {
            return title.clone();
        }
        if self.lane == "main" {
            return "主会话".to_string();
        }
        let Some(session) = &self.session else {
            return "新会话".to_string();
        };
        if let Some(name) = session.current_thread_name().await {
            return name;
        }
        session
            .first_user_message_text()
            .await
            .map(|text| short_title(&text))
            .unwrap_or_else(|| "新会话".to_string())
    }
}

/// 不是岛内工具本身、但要岛在调用方会话里问用户一句时用(凭证占位符看不出网站时的确认卡)。
/// `call_id` 要与这一轮里别的调用都不同。
pub(crate) async fn ask_island(
    session: &Arc<Session>,
    turn: &Arc<TurnContext>,
    call_id: &str,
    tool: &str,
    arguments: &JsonValue,
) -> IslandResult {
    Caller::of(session, turn, call_id).forward(tool, arguments).await
}

/// 把回复通道挂到当前这一轮上(与动态工具共用一张表,`Op::DynamicToolResponse` 按 call id 投回)。
/// 没有进行中的轮次返回 false。
#[expect(
    clippy::await_holding_invalid_type,
    reason = "active turn checks and pending response registration must remain atomic"
)]
async fn register_pending(
    session: &Session,
    call_id: String,
    tx: oneshot::Sender<wai_protocol::dynamic_tools::DynamicToolResponse>,
) -> bool {
    let mut active = session.active_turn.lock().await;
    let Some(at) = active.as_mut() else {
        return false;
    };
    at.turn_state
        .lock()
        .await
        .insert_pending_dynamic_tool(call_id, tx);
    true
}

/// 与岛上会话条的标题同一规则:首条用户消息去换行,超过 8 个字截断加省略号。
pub(crate) fn short_title(text: &str) -> String {
    let one = text.replace('\n', " ");
    let one = one.trim();
    if one.chars().count() > 8 {
        format!("{}…", one.chars().take(8).collect::<String>())
    } else {
        one.to_string()
    }
}

pub(crate) fn tools_dir() -> Option<PathBuf> {
    std::env::var_os(TOOLS_DIR_ENV)
        .map(PathBuf::from)
        .filter(|dir| dir.is_dir())
}

pub(crate) fn wai_home() -> PathBuf {
    dirs::home_dir().unwrap_or_default().join(".wai")
}

/// 跑 tools 目录下的 Python 脚本:`/usr/bin/env python3 <script> <argv…>`,可选 stdin 喂 JSON。
/// 退出 0 且 stdout 非空才返回 stdout(去首尾空白),否则 None。与岛上原先的调用方式一致。
pub(crate) async fn run_python(
    script: &str,
    argv: &[String],
    stdin_json: Option<&JsonValue>,
) -> Option<String> {
    let path = tools_dir()?.join(script);
    if !path.is_file() {
        return None;
    }
    let mut command = tokio::process::Command::new("/usr/bin/env");
    command
        .arg("python3")
        .arg(&path)
        .args(argv)
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NO_PROXY", "127.0.0.1,localhost")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .stdin(if stdin_json.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .kill_on_drop(true);
    if let Ok(exe) = std::env::current_exe() {
        command.env("WAI_APP_SERVER", exe);
    }
    let mut child = command.spawn().ok()?;
    if let Some(payload) = stdin_json
        && let Some(mut stdin) = child.stdin.take()
    {
        let data = serde_json::to_vec(payload).ok()?;
        let _ = stdin.write_all(&data).await;
        drop(stdin);
    }
    let output = child.wait_with_output().await.ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    (!text.is_empty()).then_some(text)
}

/// 参数取值小工具:与岛上原先的宽松解析一致(字符串里的数字也认)。
pub(crate) struct Args<'a>(pub(crate) &'a JsonValue);

impl Args<'_> {
    /// 非空字符串(去首尾空白后)。
    pub(crate) fn str(&self, key: &str) -> Option<String> {
        self.0
            .get(key)
            .and_then(JsonValue::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    }

    /// 原样字符串(不去空白,空串也算有值)。
    pub(crate) fn raw_str(&self, key: &str) -> Option<String> {
        self.0
            .get(key)
            .and_then(JsonValue::as_str)
            .map(str::to_string)
    }

    pub(crate) fn int(&self, key: &str) -> Option<i64> {
        match self.0.get(key)? {
            JsonValue::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
            JsonValue::String(s) => s.trim().parse().ok(),
            _ => None,
        }
    }

    pub(crate) fn bool(&self, key: &str) -> Option<bool> {
        self.0.get(key).and_then(JsonValue::as_bool)
    }

    pub(crate) fn list(&self, key: &str) -> Vec<String> {
        self.0
            .get(key)
            .and_then(JsonValue::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    }
}

pub(crate) type IslandResult = Result<String, String>;

/// 一组岛内工具的执行入口。
#[async_trait::async_trait]
pub(crate) trait IslandGroup: Send + Sync + 'static {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult;
}

/// 通用 handler:一份定义加它所属的组。
pub(crate) struct IslandToolHandler {
    def: IslandToolDef,
    spec: ToolSpec,
    group: Arc<dyn IslandGroup>,
}

impl IslandToolHandler {
    pub(crate) fn new(def: IslandToolDef, group: Arc<dyn IslandGroup>) -> Self {
        let spec = dynamic_tool_to_responses_api_tool(&DynamicToolSpec {
            namespace: None,
            name: def.name.clone(),
            description: def.description.clone(),
            input_schema: def.input_schema.clone(),
            defer_loading: false,
        })
        .map(ToolSpec::Function)
        .unwrap_or_else(|err| panic!("island tool {} has an invalid schema: {err}", def.name));
        Self { def, spec, group }
    }

    pub(crate) fn all(defs: Vec<IslandToolDef>, group: Arc<dyn IslandGroup>) -> Vec<Self> {
        defs.into_iter()
            .map(|def| Self::new(def, Arc::clone(&group)))
            .collect()
    }
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for IslandToolHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(&self.def.name)
    }

    fn spec(&self) -> ToolSpec {
        self.spec.clone()
    }

    /// tell_user 不进 code mode 的 exec:rollout 里总是顶层调用,岛重建时按名字找得到。
    fn exposure(&self) -> ToolExposure {
        if self.def.name == TELL_USER {
            ToolExposure::DirectModelOnly
        } else {
            ToolExposure::Direct
        }
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        self.def.approval == ApprovalClass::ReadOnly
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            call_id,
            payload,
            ..
        } = invocation;
        let ToolPayload::Function { arguments } = payload else {
            return Err(FunctionCallError::RespondToModel(format!(
                "{} handler received unsupported payload",
                self.def.name
            )));
        };
        let args: JsonValue = if arguments.trim().is_empty() {
            JsonValue::Object(serde_json::Map::new())
        } else {
            serde_json::from_str(&arguments).map_err(|err| {
                FunctionCallError::RespondToModel(format!("failed to parse arguments: {err}"))
            })?
        };

        let started = Instant::now();
        let caller = Caller::of(&session, &turn, &call_id);
        let group = Arc::clone(&self.group);
        let name = self.def.name.clone();
        let call_args = args.clone();
        let result = handle_island_tool_call(
            Arc::clone(&session),
            &turn,
            call_id,
            self.def.name.clone(),
            args.clone(),
            self.def.approval.annotations(),
            move || async move { group.call(&name, &call_args, &caller).await },
        )
        .await;

        Ok(boxed_tool_output(McpToolOutput {
            result,
            tool_input: args,
            wall_time: started.elapsed(),
            original_image_detail_supported: can_request_original_image_detail(&turn.model_info),
            truncation_policy: turn.truncation_policy,
        }))
    }
}

impl CoreToolRuntime for IslandToolHandler {}

#[cfg(test)]
#[path = "island_common_tests.rs"]
mod tests;
