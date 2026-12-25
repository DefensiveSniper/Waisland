//! 岛内工具迁入内核的公共层:工具定义、调用方信息、Python 脚本调用与通用 handler。
//!
//! 这些工具原先由 Waisland 的岛内 MCP 提供。迁进内核后对模型是普通函数工具,
//! 但条目与审批卡仍按 MCP 工具(server `waisland`)出,岛上的显示与回放不用改。
//! 调用方身份和收尾目标随线程传入，避免共享守护进程中的会话相互影响。

use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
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

use super::island_policy::Role;
use crate::function_tool::FunctionCallError;
use crate::mcp_tool_call::handle_island_tool_call;
use crate::original_image_detail::can_request_original_image_detail;
use crate::session::session::Session;
use crate::session::turn_context::TurnContext;
use crate::tools::context::McpToolOutput;
use crate::tools::context::ToolCallSource;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;

pub(crate) const TOOLS_DIR_ENV: &str = "WAI_ISLAND_TOOLS_DIR";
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

/// 通知轮里对用户开口的工具名(见 island_notify)。
pub(crate) const TELL_USER: &str = "tell_user";

/// 仅当前任务轮持有，历史回放和下一轮不能继承本次提交。
struct JobResultSubmitted;

pub(crate) fn job_result_submitted(turn: &TurnContext) -> bool {
    turn.config.island_lane.as_deref() == Some("job")
        && turn.extension_data.get::<JobResultSubmitted>().is_some()
}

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

type IslandRegistration = (
    wai_features::Feature,
    Vec<IslandToolDef>,
    fn() -> Arc<dyn IslandGroup>,
);

// 规格只解析一次。执行器按回合创建，避免跨会话共享任务或记忆状态。
pub(crate) static ISLAND_GROUPS: std::sync::LazyLock<Vec<IslandRegistration>> =
    std::sync::LazyLock::new(|| {
        use wai_features::Feature;
        vec![
            (
                Feature::IslandMemory,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/memory.json"
                )),
                || Arc::new(super::island_memory::IslandMemory),
            ),
            (
                Feature::IslandSkills,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/skills.json"
                )),
                || Arc::new(super::island_skills::IslandSkills),
            ),
            (
                Feature::IslandJobs,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/jobs.json"
                )),
                || Arc::new(super::island_jobs::IslandJobs::new()),
            ),
            (
                Feature::IslandSidechats,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/sidechats.json"
                )),
                || Arc::new(super::island_forwarded::IslandForwarded),
            ),
            (
                Feature::IslandSessionMemory,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/session_memory.json"
                )),
                || Arc::new(super::island_session_memory::IslandSessionMemory::new()),
            ),
            (
                Feature::IslandTickets,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/tickets.json"
                )),
                || Arc::new(super::island_forwarded::IslandForwarded),
            ),
            (
                Feature::IslandBot,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/bot.json"
                )),
                || Arc::new(super::island_forwarded::IslandForwarded),
            ),
            (
                Feature::IslandCredentials,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/credentials.json"
                )),
                || Arc::new(super::island_credentials::IslandCredentials),
            ),
            (
                Feature::IslandBrowser,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/browser.json"
                )),
                || Arc::new(super::island_forwarded::IslandForwarded),
            ),
            (
                Feature::IslandSpaces,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/spaces.json"
                )),
                || Arc::new(super::island_spaces::IslandSpaces::new()),
            ),
            (
                Feature::IslandTerminal,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/terminal.json"
                )),
                || Arc::new(super::island_forwarded::IslandForwarded),
            ),
            (
                Feature::IslandNotify,
                parse_defs(include_str!(
                    "../../../../../app-desktop/tools/runtime/island_specs/notify.json"
                )),
                || Arc::new(super::island_notify::IslandNotify),
            ),
        ]
    });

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

/// 调用方会话:线程 id 与角色;标题按需再算(只有 remember 与会话记忆要用)。
/// 带着这一轮与调用 id,要岛执行的工具经 `forward` 交给岛。
#[derive(Clone)]
pub(crate) struct Caller {
    pub(crate) thread: String,
    pub(crate) role: Option<Role>,
    session: Option<Arc<Session>>,
    turn: Option<Arc<TurnContext>>,
    call_id: String,
    fixed_title: Option<String>,
    /// 非空 = 收尾整理分身,`thread` 与标题都是原侧聊的。
    pub(crate) wrapup: Option<WrapupFork>,
}

impl Caller {
    pub(crate) fn of(session: &Arc<Session>, turn: &Arc<TurnContext>, call_id: &str) -> Self {
        let wrapup = turn.config.island_wrapup.as_ref().map(|cfg| WrapupFork {
            thread: cfg.thread.clone(),
            title: if cfg.title.is_empty() {
                "新会话".to_string()
            } else {
                cfg.title.clone()
            },
            since: cfg.since.clone(),
        });
        let role = Role::parse(turn.config.island_lane.as_deref());
        Self {
            thread: wrapup
                .as_ref()
                .map(|fork| fork.thread.clone())
                .unwrap_or_else(|| session.thread_id.to_string()),
            role,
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
            role: Role::parse(Some(lane)),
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
        #[cfg(test)]
        if self.session.is_none() && matches!(tool, "jobs_add" | "jobs_update") {
            let created = serde_json::json!({
                "model": self.thread, "effort": "high", "wireApi": "chat",
                "providerID": "59AA096C-EC0F-4BC5-AABA-726D5A514EC4", "baseURL": "https://example.org"
            });
            let mut reply = serde_json::json!({"created": created});
            if arguments["model"] != "" {
                reply["selected"] = created;
                reply["selected"]["model"] = arguments["model"].clone();
            }
            return Ok(reply.to_string());
        }
        let (Some(session), Some(turn)) = (&self.session, &self.turn) else {
            return Err(NO_ISLAND.to_string());
        };
        let (tx, rx) = oneshot::channel();
        if !register_pending(session, &turn.sub_id, self.call_id.clone(), tx).await {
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

    pub(super) fn is_child(&self) -> bool {
        self.turn
            .as_ref()
            .is_some_and(|turn| turn.session_source.is_non_root_agent())
    }

    pub(super) fn job_id(&self) -> Option<&str> {
        self.turn.as_ref()?.config.island_job_id.as_deref()
    }

    /// 有自己会话记忆的角色:侧聊、科研会话与工单 bot。
    pub(crate) fn has_session_memory(&self) -> bool {
        matches!(self.role, Some(Role::Side | Role::Research | Role::Bot))
    }

    /// 与岛上会话条的标题同一规则:主会话固定;侧聊取 /rename 的名字,否则首条用户消息前 8 个字。
    pub(crate) async fn title(&self) -> String {
        if let Some(title) = &self.fixed_title {
            return title.clone();
        }
        if self.role == Some(Role::Main) {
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
    turn_id: &str,
    call_id: String,
    tx: oneshot::Sender<wai_protocol::dynamic_tools::DynamicToolResponse>,
) -> bool {
    let mut active = session.active_turn.lock().await;
    let Some(at) = active.as_mut() else {
        return false;
    };
    if at
        .task
        .as_ref()
        .is_some_and(|task| task.turn_context.sub_id != turn_id)
    {
        return false;
    }
    let mut state = at.turn_state.lock().await;
    state.try_register_island_call(call_id, tx)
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

#[derive(Deserialize)]
struct BrowserReply {
    text: String,
    feedback: JsonValue,
}

// 描述 exec 收到的文本和可选反馈，直调仍只返回正文。
fn browser_result_schema() -> JsonValue {
    serde_json::json!({
        "title": "BrowserResult",
        "type": "object",
        "required": ["content"],
        "properties": {
            "content": {"type": "array", "items": {
                "type": "object", "required": ["text"], "properties": {"text": {"type": "string"}}
            }},
            "isError": {"type": "boolean"},
            "structuredContent": {
                "type": "object",
                "required": ["execution"],
                "properties": {
                    "execution": {"enum": ["observed", "dispatched", "dispatchedAndRead", "closed", "blocked"]},
                    "tab": {"type": "string"},
                    "snapshot": {"enum": ["initial", "changed", "unchanged", "partial", "omitted", "unavailable"]},
                    "highlights": {"type": "array", "items": {"type": "string"}},
                    "documentReady": {"type": "boolean"},
                    "documentChanged": {"type": "boolean"},
                    "openedTabs": {"type": "array", "items": {"type": "string"}},
                    "sourceClosed": {"type": "boolean"},
                    "reason": {"type": "string"}, "ref": {"type": "string"}, "blocker": {"type": "string"},
                    "effect": {"type": "object", "properties": {
                        "status": {"enum": ["verified", "mismatch", "unknown"]},
                        "kind": {"type": "string"}, "matched": {"type": "boolean"}
                    }},
                    "screenshotId": {"type": "string"},
                    "imageWidth": {"type": "integer"}, "imageHeight": {"type": "integer"},
                    "viewportWidth": {"type": "number"}, "viewportHeight": {"type": "number"},
                    "scroll": {"type": "object", "required": ["y", "remaining", "atBottom"], "properties": {
                        "y": {"type": "integer"}, "remaining": {"type": "integer"}, "atBottom": {"type": "boolean"}
                    }}
                }
            }
        }
    })
}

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
        let mut tool = dynamic_tool_to_responses_api_tool(&DynamicToolSpec {
            namespace: None,
            name: def.name.clone(),
            description: def.description.clone(),
            input_schema: def.input_schema.clone(),
            defer_loading: false,
        })
        .unwrap_or_else(|err| panic!("island tool {} has an invalid schema: {err}", def.name));
        if def.name.starts_with("browser_") {
            tool.output_schema = Some(browser_result_schema());
        }
        let spec = ToolSpec::Function(tool);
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
        if self.def.name == TELL_USER || self.def.name == "read_session_reference" {
            ToolExposure::DirectModelOnly
        } else {
            ToolExposure::Direct
        }
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        self.def.approval == ApprovalClass::ReadOnly
            && !super::island_policy::serial_read(&self.def.name)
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
            source,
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
        let reference_id = call_id.clone();
        let references = Arc::clone(&turn.session_references);
        let mut feedback = None;
        let browser_feedback = &mut feedback;
        let mut result = handle_island_tool_call(
            Arc::clone(&session),
            &turn,
            call_id,
            self.def.name.clone(),
            args.clone(),
            self.def.approval.annotations(),
            move || async move {
                let text = match group.call(&name, &call_args, &caller).await {
                    Ok(text) => text,
                    Err(error) => {
                        if name.starts_with("browser_")
                            && let Ok(reply) = serde_json::from_str::<BrowserReply>(&error)
                            && reply.feedback["execution"] == "blocked"
                        {
                            *browser_feedback = Some(reply.feedback);
                            return Err(reply.text);
                        }
                        return Err(error);
                    }
                };
                if name == "read_session_reference" {
                    return references.store(reference_id, text);
                }
                if name.starts_with("browser_") {
                    let reply: BrowserReply = serde_json::from_str(&text)
                        .map_err(|_| "浏览器回执格式错误，请核对页面，勿重复操作".to_string())?;
                    *browser_feedback = Some(reply.feedback);
                    return Ok(reply.text);
                }
                Ok(text)
            },
        )
        .await;

        if self.def.name == TELL_USER
            && result.success()
            && turn.config.island_lane.as_deref() == Some("job")
            && !turn.session_source.is_non_root_agent()
        {
            turn.extension_data.insert(JobResultSubmitted);
        }

        // 直调会优先输出 structuredContent，只有 exec 同时保留原文与结构化反馈。
        if matches!(source, ToolCallSource::CodeMode { .. }) {
            result.structured_content = feedback;
        }
        Ok(boxed_tool_output(McpToolOutput {
            result,
            tool_input: args,
            wall_time: started.elapsed(),
            original_image_detail_supported: can_request_original_image_detail(&turn.model_info),
            truncation_policy: turn.truncation_policy,
        }))
    }
}

impl CoreToolRuntime for IslandToolHandler {
    fn is_island_tool(&self) -> bool {
        true
    }
}

#[cfg(test)]
#[path = "island_common_tests.rs"]
mod tests;
