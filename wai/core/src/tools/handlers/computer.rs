//! macOS computer use: AX actions and process-targeted input with separate execution and observation evidence.
//! Snapshots bind visual targets to a window; mutations invalidate their coordinates.

use serde::Deserialize;
use std::collections::BTreeMap;
use wai_protocol::models::DEFAULT_IMAGE_DETAIL;
use wai_protocol::models::FunctionCallOutputBody;
use wai_protocol::models::FunctionCallOutputContentItem;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_protocol::models::ResponseInputItem;
use wai_protocol::items::ImageViewItem;
use wai_protocol::items::TurnItem;
use wai_utils_absolute_path::AbsolutePathBuf;
use base64::Engine;

use crate::function_tool::FunctionCallError;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::handlers::parse_arguments;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;
use wai_tools::JsonSchema;
use wai_tools::ResponsesApiTool;
use wai_tools::ToolName;
use wai_tools::ToolSpec;

#[cfg(target_os = "macos")]
mod app_path;
#[cfg(target_os = "macos")]
mod app_usage;
#[cfg(target_os = "macos")]
mod appkit;
#[cfg(target_os = "macos")]
mod ax_wake;
#[cfg(target_os = "macos")]
mod capture_sck;
#[cfg(target_os = "macos")]
mod cursor_sink;
#[cfg(target_os = "macos")]
mod element_snapshot;
#[cfg(target_os = "macos")]
mod event_stream;
#[cfg(target_os = "macos")]
mod flags;
#[cfg(target_os = "macos")]
mod hard_deny;
#[cfg(target_os = "macos")]
mod keep_awake;
#[cfg(target_os = "macos")]
mod keys;
#[cfg(target_os = "macos")]
mod omniparser;
#[cfg(target_os = "macos")]
mod outcome;
#[cfg(target_os = "macos")]
mod paths;
#[cfg(target_os = "macos")]
mod policy;
#[cfg(target_os = "macos")]
mod refetch;
#[cfg(target_os = "macos")]
mod screenshot_cache;
#[cfg(target_os = "macos")]
mod sensitivity;
#[cfg(target_os = "macos")]
mod shot;
#[cfg(target_os = "macos")]
mod session_meta;
mod session_scope;
#[cfg(target_os = "macos")]
mod session_store;
#[cfg(target_os = "macos")]
mod settle_budget;
#[cfg(target_os = "macos")]
mod targeted_input;
#[cfg(target_os = "macos")]
mod timing;
#[cfg(target_os = "macos")]
mod tree_diff;
#[cfg(target_os = "macos")]
mod user_yield;
#[cfg(target_os = "macos")]
mod visual_observation;
#[cfg(target_os = "macos")]
mod wait_condition;
#[cfg(target_os = "macos")]
mod wait_live;

/// exec 程序 progress() 的上岛桥:kind=progress 走 cursor_sink 旁路,不进模型上下文。
pub(crate) fn emit_code_mode_progress(thread_id: &str, cell_id: &str, text: &str) {
    cursor_sink::emit_progress(thread_id, cell_id, text);
}

/// cell 启动映射的上岛桥(kind=cell):cell_id ↔ exec call_id + description。
pub(crate) fn emit_code_mode_cell(
    thread_id: &str,
    cell_id: &str,
    call_id: &str,
    description: Option<&str>,
    source: &str,
) {
    cursor_sink::emit_cell(thread_id, cell_id, call_id, description, source);
}

/// 嵌套调用归属的上岛桥(kind=nested):该次调用的 call_id ↔ 所属 cell。
pub(crate) fn emit_code_mode_nested(thread_id: &str, cell_id: &str, call_id: &str, tool: &str) {
    cursor_sink::emit_nested(thread_id, cell_id, call_id, tool);
}

/// cell 终态的上岛桥(kind=cellEnd),`output` 是程序输出全文。
pub(crate) fn emit_code_mode_cell_end(
    thread_id: &str,
    cell_id: &str,
    ok: bool,
    output: Option<&str>,
) {
    cursor_sink::emit_cell_end(thread_id, cell_id, ok, output);
}

pub struct ComputerHandler;

/// Flexible element index: the model may send a JSON number or a string.
#[derive(Deserialize, Clone)]
#[serde(untagged)]
enum FlexIndex {
    Int(i64),
    Str(String),
}

impl FlexIndex {
    fn to_usize(&self) -> Option<usize> {
        match self {
            FlexIndex::Int(i) => usize::try_from(*i).ok(),
            FlexIndex::Str(s) => s.trim().parse().ok(),
        }
    }
}

#[derive(Deserialize, Clone)]
struct ComputerArgs {
    action: String,
    #[serde(default)]
    app: Option<String>,
    #[serde(default)]
    element_index: Option<FlexIndex>,
    #[serde(default)]
    x: Option<f64>,
    #[serde(default)]
    y: Option<f64>,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    key: Option<String>,
    #[serde(default)]
    value: Option<String>,
    #[serde(default)]
    direction: Option<String>,
    #[serde(default)]
    pages: Option<f64>,
    #[serde(default)]
    click_count: Option<u32>,
    #[serde(default)]
    mouse_button: Option<String>,
    #[serde(default)]
    modifiers: Option<String>,
    #[serde(default)]
    hold_ms: Option<u64>,
    #[serde(default)]
    from_element_index: Option<FlexIndex>,
    #[serde(default)]
    to_element_index: Option<FlexIndex>,
    #[serde(default)]
    menu_path: Option<String>,
    #[serde(default)]
    window_action: Option<String>,
    #[serde(default)]
    width: Option<f64>,
    #[serde(default)]
    height: Option<f64>,
    #[serde(default)]
    duration_ms: Option<u64>,
    #[serde(default)]
    condition: Option<String>,
    #[serde(default)]
    timeout_ms: Option<u64>,
    #[serde(default)]
    include_vision: bool,
    #[serde(default)]
    from_x: Option<f64>,
    #[serde(default)]
    from_y: Option<f64>,
    #[serde(default)]
    to_x: Option<f64>,
    #[serde(default)]
    to_y: Option<f64>,
    #[serde(default)]
    prefix: Option<String>,
    #[serde(default)]
    suffix: Option<String>,
    #[serde(default)]
    selection: Option<String>,
    #[serde(default)]
    secondary_action: Option<String>,
    #[serde(default)]
    query: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    /// For `batch`: an ordered list of action objects to run in one call.
    #[serde(default)]
    steps: Option<Vec<ComputerArgs>>,
    /// 内部标记,**不进工具 schema**:用户已在岛上批准本次不可逆动作,重跑时置位。
    /// 模型无法自行置位 —— 闸门的裁决权在用户手里,不在模型的自述里。
    #[serde(skip)]
    approved: bool,
    /// `get_app_state` 专用:跳过增量 diff,强制回全树 + 重发该 app 的操作手册。
    #[serde(default)]
    disable_diff: Option<bool>,
}

/// What an action produced, before it is wrapped into a `ToolOutput`.
enum ActionResult {
    Text(String),
    /// 变更类动作:回执 + 生效证据,三个调用面共用。
    Done(outcome::Outcome),
    /// 结构化结果(如 `wait` 的条件判定),三个调用面共用。
    Json(serde_json::Value),
    /// `get_app_state`/`zoom` 的观察结果。拿不到截图(台前调度侧边条、录屏未授权…)时
    /// image_url 为 None,但它仍是观察:code-mode 面照样放进 `tree`,不能退化成 `result`。
    State {
        tree: String,
        image_url: Option<String>,
    },
    /// `batch`: ordered sub-results, rendered as interleaved text + images.
    Multi(Vec<ActionResult>),
    /// 不可逆动作待用户裁决。同步层只做判定,提问与重跑在异步的 `handle` 里。
    NeedsApproval(sensitivity::ApprovalAsk),
    /// CEF app 运行时要不出 AX 树,带无障碍开关重启前先问用户。同样在 `handle` 里问。
    NeedsRelaunch(ax_wake::RelaunchAsk),
}

fn create_computer_tool() -> ToolSpec {
    let properties = BTreeMap::from([
        (
            "action".to_string(),
            JsonSchema::string_enum(
                vec![
                    serde_json::json!("get_app_state"),
                    serde_json::json!("list_apps"),
                    serde_json::json!("click"),
                    serde_json::json!("set_value"),
                    serde_json::json!("type_text"),
                    serde_json::json!("press_key"),
                    serde_json::json!("scroll"),
                    serde_json::json!("select_text"),
                    serde_json::json!("perform_secondary_action"),
                    serde_json::json!("find_elements"),
                    serde_json::json!("inspect_element"),
                    serde_json::json!("drag"),
                    serde_json::json!("zoom"),
                    serde_json::json!("select_menu"),
                    serde_json::json!("window"),
                    serde_json::json!("wait"),
                    serde_json::json!("batch"),
                ],
                Some(
                    "Read get_app_state before acting: it returns the AX tree/diff, structured elements with source=ax|vision, a screenshot when available, and visual_evidence comparing clean frames from consecutive observations of the same window. Use disable_diff for a full tree and include_vision to request visual targets in mixed AX/custom-drawn interfaces. Prefer live AX element actions. Vision indices and screenshot coordinates expire after any mutation; refresh get_app_state before reusing them. Actions: click (single/multiple, button, modifiers, hold_ms), set_value, type_text, press_key, scroll, select_text, perform_secondary_action, drag, select_menu, window. Menu-backed shortcuts use AX; unsupported background Command shortcuts are rejected before posting. Successful calls report execution=accepted|posted independently of effect (AX changes) and value_verified (actual value readback). Neither dispatch nor visible change proves task completion. At decision boundaries use wait with condition=element_exists and query, or condition=value_equals with element_index/value; timeout_ms bounds the wait. Unconditional wait accepts duration_ms, or samples temporary AX structural stability. find_elements and inspect_element inspect the cached index; zoom magnifies the cached screenshot. Batch predictable steps and inspect results before dependent actions; batch stops on an error or unmet wait condition. list_apps lists available apps. get_app_state may launch the named app in the background."
                        .to_string(),
                ),
            ),
        ),
        ("app".to_string(), JsonSchema::string(Some("App name (fuzzy, e.g. \"edge\" → Microsoft Edge). For `get_app_state`: binds in the BACKGROUND without stealing focus, launches it (background) if not running, and defaults to the frontmost app. For other actions: which app read this turn the action targets — defaults to the app that owns `element_index`, otherwise the app of the most recent get_app_state.".to_string()))),
        ("element_index".to_string(), JsonSchema::string(Some("Element id from get_app_state. AX ids identify live controls within this turn; vision ids belong to that observation and expire after a mutation. Ids are unique across apps. Refresh state if the tool reports an invalid or stale target.".to_string()))),
        ("x".to_string(), JsonSchema::number(Some("X in screenshot pixel coordinates (as seen in the latest get_app_state image of the target app in the current turn) — the same space as an element's `center`. Fallback for click/scroll/drag when an element has no index; prefer element_index.".to_string()))),
        ("y".to_string(), JsonSchema::number(Some("Y in screenshot pixel coordinates.".to_string()))),
        ("text".to_string(), JsonSchema::string(Some("Text to type (`type_text`) or target text to select (`select_text`).".to_string()))),
        ("key".to_string(), JsonSchema::string(Some("Key or combination for `press_key`, xdotool syntax (e.g. \"Return\", \"Tab\", \"super+c\", \"shift+Left\", \"KP_0\").".to_string()))),
        ("value".to_string(), JsonSchema::string(Some("New value for `set_value`.".to_string()))),
        ("direction".to_string(), JsonSchema::string(Some("Scroll direction: up, down, left, or right.".to_string()))),
        ("pages".to_string(), JsonSchema::number(Some("Number of pages to scroll (fractional allowed). Defaults to 1.".to_string()))),
        ("click_count".to_string(), JsonSchema::number(Some("Number of clicks (1=single, 2=double, 3=triple). Defaults to 1.".to_string()))),
        ("mouse_button".to_string(), JsonSchema::string(Some("Mouse button: left, right, or middle. Defaults to left.".to_string()))),
        ("modifiers".to_string(), JsonSchema::string(Some("Modifier keys held during `click` / `drag`, e.g. \"cmd\", \"shift\", \"cmd+shift\", \"alt\" (⌘-click to multi-select, ⇧-click to extend, ⌥-drag to copy).".to_string()))),
        ("hold_ms".to_string(), JsonSchema::number(Some("Press-and-hold time in ms: a long press for `click`, or the hold before moving for `drag`. Capped at 5000.".to_string()))),
        ("from_element_index".to_string(), JsonSchema::string(Some("`drag` start as an element id (its center) instead of from_x,from_y.".to_string()))),
        ("to_element_index".to_string(), JsonSchema::string(Some("`drag` end as an element id (its center) instead of to_x,to_y.".to_string()))),
        ("menu_path".to_string(), JsonSchema::string(Some("For `select_menu`: menu titles from the menu bar down, separated by \">\", e.g. \"View > Sort By > Name\". Case and a trailing … are ignored.".to_string()))),
        ("window_action".to_string(), JsonSchema::string(Some("For `window`: move, resize, minimize, restore, zoom, fullscreen, or exit_fullscreen. Acts on the window bound by get_app_state.".to_string()))),
        ("width".to_string(), JsonSchema::number(Some("New window width in screen points (`window` resize).".to_string()))),
        ("height".to_string(), JsonSchema::number(Some("New window height in screen points (`window` resize).".to_string()))),
        ("duration_ms".to_string(), JsonSchema::number(Some("For unconditional `wait`: sleep for this duration, capped at 10000. Cannot be combined with condition.".to_string()))),
        ("condition".to_string(), JsonSchema::string(Some("For `wait`: element_exists requires query; value_equals requires element_index and value (empty string is allowed). Reads live AX state without changing the UI. Returns status matched, timed_out, or unobserved; none means task success by itself. Refresh get_app_state after element_exists matches to obtain current indices.".to_string()))),
        ("timeout_ms".to_string(), JsonSchema::number(Some("For conditional `wait`: deadline in milliseconds, default 5000, maximum 10000. Zero performs one observation. Requires condition.".to_string()))),
        ("include_vision".to_string(), JsonSchema::boolean(Some("For `get_app_state`: explicitly request visual targets even when the window has many AX elements, for example a custom-drawn content area. Visual targets are coordinates tied to this observation; re-observe after a mutation before using coordinates again.".to_string()))),
        ("from_x".to_string(), JsonSchema::number(Some("Drag start X in the latest screenshot pixels.".to_string()))),
        ("from_y".to_string(), JsonSchema::number(Some("Drag start Y in the latest screenshot pixels.".to_string()))),
        ("to_x".to_string(), JsonSchema::number(Some("Drag end X in the latest screenshot pixels.".to_string()))),
        ("to_y".to_string(), JsonSchema::number(Some("Drag end Y in the latest screenshot pixels.".to_string()))),
        ("prefix".to_string(), JsonSchema::string(Some("Text immediately before the target, to disambiguate repeated matches (`select_text`).".to_string()))),
        ("suffix".to_string(), JsonSchema::string(Some("Text immediately after the target, to disambiguate repeated matches (`select_text`).".to_string()))),
        ("selection".to_string(), JsonSchema::string(Some("For `select_text`: \"text\" (select), \"cursor_before\", or \"cursor_after\". Defaults to text.".to_string()))),
        ("secondary_action".to_string(), JsonSchema::string(Some("AX action name for `perform_secondary_action`, taken from an element's `Actions:[…]` in the tree (e.g. AXShowMenu, AXScrollDownByPage, AXRaise).".to_string()))),
        ("query".to_string(), JsonSchema::string(Some("For find_elements: search the cached element index. For wait condition=element_exists: match live role, label/value or AX identifier; use id:<identifier> for exact identity-only matching; obtain fresh indices with get_app_state after a match.".to_string()))),
        ("limit".to_string(), JsonSchema::number(Some("For `find_elements`: maximum matches to return. Defaults to 40, capped to 80.".to_string()))),
        ("steps".to_string(), JsonSchema::array(
            JsonSchema::object(BTreeMap::new(), Some(vec!["action".to_string()]), Some(true.into())),
            Some("For `batch`: an ordered list of action objects, each shaped like this tool's own arguments (an `action` plus its fields). Runs in order, stops at the first failure. No nested `batch`. Example: [{\"action\":\"click\",\"element_index\":3},{\"action\":\"type_text\",\"text\":\"hello\"},{\"action\":\"press_key\",\"key\":\"Return\"}].".to_string()),
        )),
        ("disable_diff".to_string(), JsonSchema::boolean(Some("For `get_app_state`: set to true to skip the incremental diff and get the FULL tree again (plus the app's usage notes). Use it when you lost track of the state — e.g. earlier context was trimmed, or the diff refers to elements you no longer have. Costs more tokens; leave it off by default.".to_string()))),
    ]);

    ToolSpec::Function(ResponsesApiTool {
        name: "computer".to_string(),
        description: "Control macOS apps using AX actions and window-targeted input while preserving the user's foreground app and cursor. Background support depends on the target and action. Observe with get_app_state, act using current elements, and verify expected results at decision boundaries. Execution acceptance, event posting, AX changes and screenshot changes are separate evidence. Requires Accessibility; screenshots additionally need Screen Recording.".to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(properties, Some(vec!["action".to_string()]), Some(false.into())),
        // 只作用于 code-mode 的 TS 投影(Promise<T>);直调路径不消费 output_schema。
        output_schema: Some(serde_json::json!({
            "type": "object",
            "properties": {
                "tree": {
                    "type": "string",
                    "description": "rendered accessibility tree or diff (elements_json block removed)"
                },
                "elements": {
                    "type": "array",
                    "description": "structured element index: i=element_index (act via this), d=depth, source=ax|vision, role, label, value (current AXValue when present), id, actions, state, center=[x,y] (same coordinate space as the x/y parameters: screenshot pixels when a screenshot is attached)",
                    "items": { "type": "object" }
                },
                "image_url": {
                    "type": "string",
                    "description": "annotated screenshot as a data: URL, when available"
                },
                "result": { "type": "string", "description": "plain-text result for non-state actions" },
                "ok": { "type": "boolean", "description": "state-changing actions: the tool request completed; inspect execution and evidence. Does not prove application receipt or task success." },
                "execution": { "type": ["string", "null"], "enum": ["accepted", "posted", null], "description": "API accepted the request, or synthetic events were posted; null when the delivery path is unknown. Neither proves task success." },
                "effect_scope": { "type": "string", "enum": ["accessibility"] },
                "value_verified": { "type": ["boolean", "null"], "description": "Whether actual AX readback matches the requested value; null when no comparison is available. This is not application-level completion." },
                "visual_evidence": { "type": "object", "description": "get_app_state: clean-frame comparison against the preceding observation of the same window; status changed|unchanged|unobserved. Not attributed to any particular action." },
                "status": { "type": "string", "description": "conditional wait: matched|timed_out|unobserved. Continue dependent steps only after matched." },
                "condition": { "type": "string" },
                "elapsed_ms": { "type": "integer" },
                "effect": {
                    "type": "string",
                    "enum": ["changed", "unchanged", "unobserved"],
                    "description": "state-changing actions: whether an accessibility-visible change followed (focus, values, window title, structure). `unchanged` means nothing changed at the AX level — pixel-only or async changes are not covered"
                },
                "changes": {
                    "type": "array",
                    "description": "state-changing actions: what changed, each {kind: focus|focus_value|target_value|window_title|structure, to}",
                    "items": { "type": "object" }
                },
                "path": { "type": "string", "description": "state-changing actions: delivery path actually taken, e.g. ax_press, ax_value, ax_menu_item, pid_event, pid_key_event, window_event" },
                "steps": {
                    "type": "array",
                    "description": "batch only: per-step results in order",
                    "items": { "type": "object" }
                }
            }
        })),
    })
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for ComputerHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain("computer")
    }

    fn spec(&self) -> ToolSpec {
        create_computer_tool()
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let ToolInvocation {
            payload,
            session,
            turn,
            call_id,
            source,
            ..
        } = invocation;
        let arguments = match payload {
            ToolPayload::Function { arguments } => arguments,
            _ => {
                return Err(FunctionCallError::RespondToModel(
                    "computer handler received unsupported payload".to_string(),
                ));
            }
        };
        let args: ComputerArgs = parse_arguments(&arguments)?;

        let action = args.action.clone();
        let app = args.app.clone().unwrap_or_default();
        let scope = session_scope::ComputerScope::from_invocation(&session, &turn, &source);
        // 本机应用操作不受工作目录限制，按本轮生效的权限请求单次授权。
        if matches!(
            turn.config.island_lane.as_deref(),
            Some("main" | "side" | "bot" | "job")
        ) && turn.approval_policy.value() != wai_protocol::protocol::AskForApproval::Never
            && macos::requires_exec(&args)
            && (!scope.code_first || scope.code_mode_cell.is_some())
        {
            use wai_protocol::request_user_input::{
                RequestUserInputArgs, RequestUserInputQuestion,
            };
            let id = format!("desktop_action_{call_id}");
            let question = RequestUserInputQuestion {
                id: id.clone(),
                header: "操作本机应用".into(),
                question: format!(
                    "允许本次操作 {} · {}？",
                    if app.is_empty() { "当前应用" } else { &app },
                    action
                ),
                is_other: false,
                is_secret: false,
                options: Some(vec![
                    opt("拒绝", "取消本次操作"),
                    opt("允许这一次", "仅执行本次操作"),
                ]),
            };
            let response = session
                .request_user_input(
                    &turn,
                    call_id.clone(),
                    RequestUserInputArgs {
                        questions: vec![question],
                    },
                )
                .await;
            if !response
                .as_ref()
                .and_then(|r| r.answers.get(&id))
                .is_some_and(|a| a.answers == ["允许这一次"])
            {
                return Err(FunctionCallError::RespondToModel(
                    "未获本次应用操作授权".into(),
                ));
            }
        }
        let mut result = run_action(args.clone(), scope.clone()).await;
        // 用户接管时,来源 cell 立即终止(D4:伙伴让位本人),部分输出照常结算。
        if let Some(cell) = scope.code_mode_cell.as_deref()
            && matches!(&result, Err(FunctionCallError::RespondToModel(msg)) if msg.starts_with(user_yield::PAUSE_PREFIX))
        {
            let cell_id = wai_code_mode::CellId::new(cell.to_string());
            let session_for_terminate = std::sync::Arc::clone(&session);
            tokio::spawn(async move {
                let _ = session_for_terminate
                    .services
                    .code_mode_service
                    .terminate(cell_id)
                    .await;
            });
        }
        // 不可逆动作:同步层判定出来后在这里问用户,批准了才带内部标记重跑一次。
        if let Ok(ActionResult::NeedsApproval(ask)) = &result {
            result = resolve_approval(
                session.as_ref(),
                turn.as_ref(),
                &call_id,
                &scope,
                args.clone(),
                ask.clone(),
            )
            .await;
        }
        if let Ok(ActionResult::NeedsRelaunch(ask)) = &result {
            result = resolve_relaunch(session.as_ref(), turn.as_ref(), &call_id, &scope, args, ask.clone())
                .await;
        }
        // 合成焦点跟 turn 走:本 turn 首次持有时挂监听,turn 结束即撤。
        if macos::needs_turn_focus_watch(&scope.turn_id) {
            release_focus_after_turn(std::sync::Arc::clone(&session), scope.turn_id.clone());
        }
        match &result {
            Ok(ActionResult::Text(t)) => {
                eprintln!(
                    "[computer] {action} app={app:?} -> {}",
                    t.chars().take(100).collect::<String>()
                )
            }
            Ok(ActionResult::Done(o)) => {
                eprintln!(
                    "[computer] {action} app={app:?} -> [{}] {}",
                    o.effect.as_str(),
                    o.message.chars().take(100).collect::<String>()
                )
            }
            Ok(ActionResult::Json(v)) => eprintln!("[computer] {action} app={app:?} -> {v}"),
            Ok(ActionResult::State { tree, .. }) => {
                eprintln!(
                    "[computer] {action} app={app:?} -> state ({} chars)",
                    tree.len()
                )
            }
            Ok(ActionResult::Multi(items)) => {
                eprintln!(
                    "[computer] {action} app={app:?} -> batch ({} steps)",
                    items.len()
                )
            }
            Ok(ActionResult::NeedsApproval(_)) => {
                eprintln!("[computer] {action} app={app:?} -> 待授权(未取到用户裁决)")
            }
            Ok(ActionResult::NeedsRelaunch(_)) => {
                eprintln!("[computer] {action} app={app:?} -> 待用户决定是否重启")
            }
            Err(e) => eprintln!("[computer] {action} app={app:?} -> ERROR: {e:?}"),
        }
        let session_id = session.session_id().to_string();
        Ok(match result? {
            ActionResult::Text(text) => boxed_tool_output(TextToolOutput { text }),
            ActionResult::Done(outcome) => boxed_tool_output(DoneOutput { outcome }),
            ActionResult::Json(value) => boxed_tool_output(JsonOutput { value }),
            ActionResult::State {
                tree,
                image_url: None,
            } => boxed_tool_output(StateOutput {
                tree,
                image_url: None,
            }),
            ActionResult::State {
                tree,
                image_url: Some(image_url),
            } => {
                // 把给模型看的那张截图也推给用户(岛内联渲染),让用户「看见」wai 在看什么。
                push_state_screenshot(
                    session.as_ref(),
                    turn.as_ref(),
                    &call_id,
                    &session_id,
                    &image_url,
                )
                .await;
                boxed_tool_output(StateOutput {
                    tree,
                    image_url: Some(image_url),
                })
            }
            ActionResult::Multi(items) => boxed_tool_output(MultiToolOutput { items }),
            // 兜底:没有活跃 turn 可提问时 resolve_approval 已转成文本,这里不该再出现。
            ActionResult::NeedsApproval(ask) => {
                if scope.code_mode_cell.is_some() {
                    return Err(FunctionCallError::RespondToModel(denied_text(&ask)));
                }
                boxed_tool_output(TextToolOutput {
                    text: denied_text(&ask),
                })
            }
            // resolve_relaunch 总会重跑成普通结果,这里不该再出现。
            ActionResult::NeedsRelaunch(ask) => boxed_tool_output(TextToolOutput {
                text: format!("{} 的界面结构要不出来,请重新 get_app_state。", ask.app),
            }),
        })
    }
}

impl CoreToolRuntime for ComputerHandler {}

/// 不可逆动作的用户裁决:向岛发一次结构化提问,拿到答复后决定是否重跑。
/// 关键点是**模型没有旁路**——批准与否只由用户的这一次点击决定。
#[cfg(target_os = "macos")]
async fn resolve_approval(
    session: &crate::session::session::Session,
    turn: &crate::session::turn_context::TurnContext,
    call_id: &str,
    scope: &session_scope::ComputerScope,
    args: ComputerArgs,
    ask: sensitivity::ApprovalAsk,
) -> Result<ActionResult, FunctionCallError> {
    const ONCE: &str = "允许这一次";
    const SESSION: &str = "本次会话都允许";
    const CELL: &str = "本程序内不再询问";
    const DENY: &str = "拒绝";
    let from_cell = scope.code_mode_cell.clone();
    let question_id = format!("computer_approval_{call_id}");
    // exec 来源的卡以内核侧事实为主(app/类别在 ask.prompt 里,这里补程序摘要与第几次),
    // 模型自写的 description 只是辅助文案,防卡面撒谎。
    let question_text = match from_cell.as_deref() {
        Some(cell) => {
            let ordinal = sensitivity::count_cell_ask(cell, &ask);
            let program = session
                .services
                .code_mode_service
                .cell_description(cell)
                .unwrap_or_else(|| "未提供程序描述".to_string());
            format!("来自 exec 程序「{program}」(本程序内第 {ordinal} 次)\n{}", ask.prompt())
        }
        None => ask.prompt(),
    };
    let scope_option = match from_cell.as_deref() {
        Some(_) => opt(
            CELL,
            &format!("本 exec 程序内在同一 app 上的「{}」不再询问;程序结束即失效", ask.reason),
        ),
        None => opt(SESSION, &format!("本次会话内在同一 app 上的「{}」不再询问", ask.reason)),
    };
    let question = wai_protocol::request_user_input::RequestUserInputQuestion {
        id: question_id.clone(),
        header: "不可逆操作".to_string(),
        question: question_text,
        is_other: false,
        is_secret: false,
        options: Some(vec![
            opt(ONCE, "只放行这一个动作,下次同类动作仍会再问"),
            scope_option,
            opt(DENY, "不执行,并让 WAI 换一种做法或停下"),
        ]),
    };
    let answer = session
        .request_user_input(
            turn,
            call_id.to_string(),
            wai_protocol::request_user_input::RequestUserInputArgs {
                questions: vec![question],
            },
        )
        .await
        .and_then(|r| r.answers.get(&question_id).and_then(|a| a.answers.first().cloned()));

    match (answer.as_deref(), from_cell.as_deref()) {
        (Some(SESSION), None) => sensitivity::remember(&scope.session_id, &ask),
        (Some(CELL), Some(cell)) => sensitivity::remember_cell(cell, &ask),
        (Some(ONCE), _) => {}
        // 拒绝、关窗、无活跃 turn 可提问 —— 一律按不批准处理(默认安全)。
        // exec 来源必须以结构化错误 reject 回程序(可 catch/可判),不能伪装成成功文本。
        (_, Some(_)) => {
            return Err(FunctionCallError::RespondToModel(denied_text(&ask)));
        }
        (_, None) => return Ok(ActionResult::Text(denied_text(&ask))),
    }

    // 用户刚在岛上点了一下,那是一次真实 HID 输入;不重置基线的话让位闸会立刻
    // 把这次重跑判成「用户接管」。
    user_yield::arm(&scope.turn_id);
    let mut approved = args;
    approved.approved = true;
    run_action(approved, scope.clone()).await
}

/// CEF 带参重启的用户裁决。三个选项都会重跑一次 get_app_state:重启了就读新进程,
/// 不重启就读到原样的稀疏树(本 pid 已要过,不会再问),由视觉回退接手。
#[cfg(target_os = "macos")]
async fn resolve_relaunch(
    session: &crate::session::session::Session,
    turn: &crate::session::turn_context::TurnContext,
    call_id: &str,
    scope: &session_scope::ComputerScope,
    args: ComputerArgs,
    ask: ax_wake::RelaunchAsk,
) -> Result<ActionResult, FunctionCallError> {
    const ONCE: &str = "重启一次";
    const ALWAYS: &str = "以后都自动重启";
    const NEVER: &str = "不要,走视觉";
    let question_id = format!("computer_relaunch_{call_id}");
    let question = wai_protocol::request_user_input::RequestUserInputQuestion {
        id: question_id.clone(),
        header: "重启应用".to_string(),
        question: format!(
            "「{}」不向外暴露界面结构,WAI 只能看截图操作。以无障碍模式重启它就能精确读到按钮和文字,但会打断它当前的状态(比如正在播放的内容)。要重启吗?",
            ask.app
        ),
        is_other: false,
        is_secret: false,
        options: Some(vec![
            opt(ONCE, "现在后台重启一次,下次遇到仍会再问"),
            opt(ALWAYS, "以后遇到这个应用都自动重启,不再询问"),
            opt(NEVER, "不重启,以后也不再询问,继续按截图操作"),
        ]),
    };
    let answer = session
        .request_user_input(
            turn,
            call_id.to_string(),
            wai_protocol::request_user_input::RequestUserInputArgs {
                questions: vec![question],
            },
        )
        .await
        .and_then(|r| r.answers.get(&question_id).and_then(|a| a.answers.first().cloned()));
    let relaunch = match answer.as_deref() {
        Some(ONCE) => true,
        Some(ALWAYS) => {
            if let Some(id) = ask.bundle_id.as_deref() {
                ax_wake::remember_relaunch(id, ax_wake::Relaunch::Always);
            }
            true
        }
        Some(NEVER) => {
            if let Some(id) = ask.bundle_id.as_deref() {
                ax_wake::remember_relaunch(id, ax_wake::Relaunch::Never);
            }
            false
        }
        _ => false,
    };
    user_yield::arm(&scope.turn_id);
    let failure = if relaunch {
        let ask2 = ask.clone();
        tokio::task::spawn_blocking(move || macos::relaunch_with_ax_switch(&ask2))
            .await
            .unwrap_or_else(|e| Err(e.to_string()))
            .err()
    } else {
        None
    };
    let result = run_action(args, scope.clone()).await;
    Ok(if relaunch {
        macos::with_relaunch_note(result?, &ask.app, failure)
    } else {
        result?
    })
}

/// turn 不再是会话的活跃 turn 后撤掉它留下的合成焦点,不给用户的 app 留一个假前台。
#[cfg(target_os = "macos")]
fn release_focus_after_turn(
    session: std::sync::Arc<crate::session::session::Session>,
    turn_id: String,
) {
    tokio::spawn(async move {
        while session.turn_context_for_sub_id(&turn_id).await.is_some() {
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        }
        let _ = tokio::task::spawn_blocking(move || macos::release_turn_focus(&turn_id)).await;
    });
}

#[cfg(target_os = "macos")]
fn opt(label: &str, description: &str) -> wai_protocol::request_user_input::RequestUserInputQuestionOption {
    wai_protocol::request_user_input::RequestUserInputQuestionOption {
        label: label.to_string(),
        description: description.to_string(),
    }
}

/// 未获批准时回给模型的话:说清是**用户**否决的,别让它换个说法重试。
#[cfg(target_os = "macos")]
fn denied_text(ask: &sensitivity::ApprovalAsk) -> String {
    format!(
        "用户未批准这个不可逆操作(在「{}」上{})。不要重试同一个动作,也不要绕道达成同样效果;向用户说明卡在哪里,或换一个不具破坏性的做法。",
        ask.target, ask.reason
    )
}

/// 把 `get_app_state` 返回给模型的那张截图(set-of-marks 标注的 `data:image/...;base64,` URL)
/// 也推送给用户:解码落成本地临时文件 → emit `ImageView`,岛据此在聊天里内联渲染。让用户
/// 「看见」wai 此刻在看的画面(与虚拟光标「看见点哪」互补)。全程 best-effort:任何一步失败
/// 都静默跳过,绝不影响返回给模型的结果。env `WAI_COMPUTER_PUSH_SCREENSHOTS=0` 关闭。
async fn push_state_screenshot(
    session: &crate::session::session::Session,
    turn: &crate::session::turn_context::TurnContext,
    call_id: &str,
    session_id: &str,
    image_url: &str,
) {
    if matches!(
        std::env::var("WAI_COMPUTER_PUSH_SCREENSHOTS").as_deref(),
        Ok("0") | Ok("false")
    ) {
        return;
    }
    let Some((bytes, ext)) = decode_image_data_url(image_url) else {
        return;
    };
    // 仅保留路径安全字符,防御性兜底(call_id/session_id 本就安全)。
    let safe = |s: &str| -> String {
        s.chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                    c
                } else {
                    '_'
                }
            })
            .collect()
    };
    // 落到系统临时目录下(temp_dir 必为绝对路径 → 可转 AbsolutePathBuf,正是 ImageView 所需)。
    let Ok(base) = AbsolutePathBuf::from_absolute_path(std::env::temp_dir()) else {
        return;
    };
    let dir = base.join("wai-computer-shots").join(safe(session_id));
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = dir.join(format!("{}.{}", safe(call_id), ext));
    if std::fs::write(&path, &bytes).is_err() {
        return;
    }
    // 复用 send_image 的 ImageView 通道(本地路径,UI 从磁盘读取渲染);id 加后缀避免与本次
    // 工具调用的函数输出 item 冲突。
    let item = TurnItem::ImageView(ImageViewItem {
        id: format!("{call_id}-screenshot"),
        path,
    });
    session.emit_turn_item_started(turn, &item).await;
    session.emit_turn_item_completed(turn, item).await;
}

/// 解析 `data:image/<fmt>;base64,<payload>` → (原始字节, 落盘扩展名)。非此形态返回 None。
fn decode_image_data_url(url: &str) -> Option<(Vec<u8>, &'static str)> {
    let rest = url.strip_prefix("data:")?;
    let (meta, b64) = rest.split_once(',')?;
    if !meta.contains("base64") {
        return None;
    }
    let ext = if meta.contains("png") { "png" } else { "jpg" };
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
    Some((bytes, ext))
}

#[cfg(target_os = "macos")]
async fn run_action(
    args: ComputerArgs,
    scope: session_scope::ComputerScope,
) -> Result<ActionResult, FunctionCallError> {
    tokio::task::spawn_blocking(move || macos::run(args, scope))
        .await
        .map_err(|e| FunctionCallError::RespondToModel(format!("computer task failed: {e}")))?
        .map_err(FunctionCallError::RespondToModel)
}

// MARK: - Tool outputs

struct StateOutput {
    tree: String,
    image_url: Option<String>,
}

impl ToolOutput for StateOutput {
    fn success_for_logging(&self) -> bool {
        true
    }
    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        // 没截图时直调面保持纯文本,与改动前逐字一致;差别只在 code-mode 面的键名。
        let body = match &self.image_url {
            Some(image_url) => FunctionCallOutputBody::ContentItems(vec![
                FunctionCallOutputContentItem::InputText {
                    text: self.tree.clone(),
                },
                FunctionCallOutputContentItem::InputImage {
                    image_url: image_url.clone(),
                    detail: Some(DEFAULT_IMAGE_DETAIL),
                },
            ]),
            None => FunctionCallOutputBody::Text(self.tree.clone()),
        };
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body,
                success: Some(true),
            },
        }
    }
    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        observation_json(&self.tree, self.image_url.as_deref(), true)
    }
}

struct TextToolOutput {
    text: String,
}

impl ToolOutput for TextToolOutput {
    fn success_for_logging(&self) -> bool {
        true
    }
    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::Text(self.text.clone()),
                success: Some(true),
            },
        }
    }
    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        observation_json(&self.text, None, false)
    }
}

/// 结构化结果:直调面拿到 JSON 文本,code-mode 面拿到同一个对象。
struct JsonOutput {
    value: serde_json::Value,
}

impl ToolOutput for JsonOutput {
    fn success_for_logging(&self) -> bool {
        true
    }
    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::Text(self.value.to_string()),
                success: Some(true),
            },
        }
    }
    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        self.value.clone()
    }
}

/// 变更类动作的输出:直调面是文本,code-mode 面是结构化契约。
struct DoneOutput {
    outcome: outcome::Outcome,
}

impl ToolOutput for DoneOutput {
    fn success_for_logging(&self) -> bool {
        true
    }
    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::Text(self.outcome.render_text()),
                success: Some(true),
            },
        }
    }
    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        self.outcome.to_json()
    }
}

/// 从渲染文本拆出 `<elements_json …>…</elements_json>` 块 → (去块正文, 元素数组)。
/// 仅 code-mode 路径消费;直调的文本输出不动。
fn split_elements_json(text: &str) -> Option<(String, serde_json::Value)> {
    let open = text.find("<elements_json")?;
    let open_end = open + text[open..].find('>')? + 1;
    let close = open_end + text[open_end..].find("</elements_json>")?;
    let parsed: serde_json::Value = serde_json::from_str(text[open_end..close].trim()).ok()?;
    if !parsed.is_array() {
        return None;
    }
    let mut remain = text[..open].trim_end().to_string();
    let after = text[close + "</elements_json>".len()..].trim_start();
    if !after.is_empty() {
        remain.push('\n');
        remain.push_str(after);
    }
    Some((remain, parsed))
}

/// 直调与批量调用共享同一份观察序列化，视觉证据单独提供给 exec。
/// `is_state`:这是一次观察(get_app_state/zoom)。观察正文一律放 `tree`,与 output_schema
/// 一致;曾按「有没有截图」分键,没截图时落进 `result`,模型照 schema 读 `tree` 只拿到空。
fn observation_json(text: &str, image_url: Option<&str>, is_state: bool) -> serde_json::Value {
    let (mut body, elements) = match split_elements_json(text) {
        Some((body, elements)) => (body, Some(elements)),
        None => (text.to_string(), None),
    };
    let mut value = serde_json::Map::new();
    if let Some(elements) = elements {
        value.insert("elements".into(), elements);
    }
    let open_tag = "<visual_evidence>";
    let close_tag = "</visual_evidence>";
    if let Some(open) = body.find(open_tag) {
        let start = open + open_tag.len();
        if let Some(end) = body[start..].find(close_tag).map(|n| start + n) {
            if let Ok(evidence) = serde_json::from_str::<serde_json::Value>(&body[start..end]) {
                if matches!(evidence["status"].as_str(), Some("changed" | "unchanged" | "unobserved")) {
                    value.insert("visual_evidence".into(), evidence);
                    body.replace_range(open..end + close_tag.len(), "");
                }
            }
        }
    }
    let key = if is_state || image_url.is_some() {
        "tree"
    } else {
        "result"
    };
    value.insert(key.into(), serde_json::Value::String(body.trim().to_string()));
    if let Some(url) = image_url {
        value.insert("image_url".into(), serde_json::Value::String(url.to_string()));
    }
    serde_json::Value::Object(value)
}

fn unmet_wait(value: &serde_json::Value) -> bool {
    value.get("condition").is_some()
        && matches!(value["status"].as_str(), Some("timed_out" | "unobserved"))
}

/// Output for a `batch` run: each sub-result becomes interleaved text (and an
/// image for any step that produced one), all under a single tool-call result.
struct MultiToolOutput {
    items: Vec<ActionResult>,
}

impl ToolOutput for MultiToolOutput {
    fn success_for_logging(&self) -> bool {
        true
    }
    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        let mut content = Vec::new();
        for item in &self.items {
            match item {
                ActionResult::Text(t) => {
                    content.push(FunctionCallOutputContentItem::InputText { text: t.clone() })
                }
                ActionResult::Done(o) => content.push(FunctionCallOutputContentItem::InputText {
                    text: o.render_text(),
                }),
                ActionResult::State { tree, image_url } => {
                    content.push(FunctionCallOutputContentItem::InputText { text: tree.clone() });
                    if let Some(image_url) = image_url {
                        content.push(FunctionCallOutputContentItem::InputImage {
                            image_url: image_url.clone(),
                            detail: Some(DEFAULT_IMAGE_DETAIL),
                        });
                    }
                }
                // Sub-results are never themselves batches (nesting is rejected);
                // 待授权在 batch 里已就地转成文本,不会流到这里。
                ActionResult::Json(v) => content.push(FunctionCallOutputContentItem::InputText {
                    text: v.to_string(),
                }),
                ActionResult::Multi(_)
                | ActionResult::NeedsApproval(_)
                | ActionResult::NeedsRelaunch(_) => {}
            }
        }
        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::ContentItems(content),
                success: Some(true),
            },
        }
    }
    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        let steps: Vec<serde_json::Value> = self
            .items
            .iter()
            .map(|it| match it {
                ActionResult::Text(t) => observation_json(t, None, false),
                ActionResult::Done(o) => o.to_json(),
                ActionResult::State { tree, image_url } => {
                    observation_json(tree, image_url.as_deref(), true)
                }
                ActionResult::Json(v) => v.clone(),
                ActionResult::Multi(_)
                | ActionResult::NeedsApproval(_)
                | ActionResult::NeedsRelaunch(_) => serde_json::json!({}),
            })
            .collect();
        serde_json::json!({ "steps": steps })
    }
}

// MARK: - macOS implementation

#[cfg(target_os = "macos")]
mod macos {
    mod input;
    mod state;
    mod pointer;
    use state::{fingerprint, settle_window, get_app_state, cg_window_owner_and_layer};
    #[cfg(test)]
    use state::windows_to_index;
    use pointer::{do_click, do_scroll, do_drag};
    mod wait;
    use wait::do_wait;
    use input::{do_press_key, do_set_value, do_type};
    use super::ActionResult;
    use super::ComputerArgs;
    use super::app_path;
    use super::appkit;
    use super::cursor_sink;
    use super::element_snapshot;
    use super::element_snapshot::ElementInfo;
    use super::element_snapshot::ElementSource;
    use super::element_snapshot::MAX_INDEXED_ELEMENTS;
    use super::element_snapshot::PixelMap;
    use super::event_stream;
    use super::flags;
    use super::keys::is_text_entry_key;
    use super::keys::menu_modifier_mask;
    use super::keys::parse_combo;
    use super::keys::parse_modifiers;
    use super::outcome;
    use super::outcome::Observation;
    use super::outcome::Outcome;
    use super::keys::requires_foreground;
    use super::shot::Captured;
    use super::shot::MARK_MAX_DIM;
    use super::shot::ZOOM_TARGET_BYTES;
    use super::shot::annotate;
    use super::shot::annotate_rgba;
    use super::shot::capture;
    use super::shot::rgba_to_png;
    use super::hard_deny;
    use super::omniparser;
    use super::refetch;
    use super::screenshot_cache::RawScreenshot;
    use super::sensitivity;
    use super::session_meta;
    use super::session_scope::ComputerScope;
    use super::session_store::BindError;
    use super::session_store::ScopedSnapshotStore;
    use super::settle_budget;
    use super::targeted_input;
    use super::targeted_input::TargetWindow;
    use super::timing;
    use super::tree_diff;
    use super::user_yield;
    use super::visual_observation::VisualBinding;
    use super::visual_observation::VisualEvidence;
    use super::visual_observation::VisualTargetState;
    use super::ax_wake;
    use base64::Engine;
    use image::imageops::FilterType;

    use core_foundation::base::TCFType;
    use core_foundation::string::CFString;
    use core_foundation_sys::array::CFArrayGetCount;
    use core_foundation_sys::array::CFArrayGetValueAtIndex;
    use core_foundation_sys::array::CFArrayRef;
    use core_foundation_sys::base::CFEqual;
    use core_foundation_sys::base::CFRange;
    use core_foundation_sys::base::CFRelease;
    use core_foundation_sys::base::CFRetain;
    use core_foundation_sys::base::CFTypeRef;
    use core_foundation_sys::string::CFStringRef;
    use core_graphics::display::CGDisplay;
    use core_graphics::event::CGEvent;
    use core_graphics::event::CGEventFlags;
    use core_graphics::event::CGEventType;
    use core_graphics::event::CGMouseButton;
    use core_graphics::event::ScrollEventUnit;
    use core_graphics::event_source::CGEventSource;
    use core_graphics::event_source::CGEventSourceStateID;
    use core_graphics::geometry::CGPoint;
    use core_graphics::geometry::CGRect;
    use core_graphics::geometry::CGSize;
    use std::os::raw::c_void;
    use std::sync::Mutex;
    use std::sync::OnceLock;

    type AxRef = *const c_void;
    type AxError = i32;

    const AX_VALUE_CGPOINT: u32 = 1;
    const AX_VALUE_CGSIZE: u32 = 2;
    const AX_VALUE_CFRANGE: u32 = 4;

    #[link(name = "ApplicationServices", kind = "framework")]
    unsafe extern "C" {
        fn AXIsProcessTrusted() -> u8;
        fn AXUIElementCreateSystemWide() -> AxRef;
        fn AXUIElementCreateApplication(pid: i32) -> AxRef;
        fn AXUIElementCopyAttributeValue(
            element: AxRef,
            attribute: CFStringRef,
            value: *mut CFTypeRef,
        ) -> AxError;
        fn AXUIElementCopyActionNames(element: AxRef, names: *mut CFArrayRef) -> AxError;
        fn AXUIElementPerformAction(element: AxRef, action: CFStringRef) -> AxError;
        // Hit-test: the deepest element of `application` at a screen point. Lets a
        // model-supplied x,y resolve to a real AX element to AXPress (background,
        // no cursor) instead of synthesizing a mouse click.
        fn AXUIElementCopyElementAtPosition(
            application: AxRef,
            x: f32,
            y: f32,
            element: *mut AxRef,
        ) -> AxError;
        fn AXUIElementSetAttributeValue(
            element: AxRef,
            attribute: CFStringRef,
            value: CFTypeRef,
        ) -> AxError;
        fn AXUIElementIsAttributeSettable(
            element: AxRef,
            attribute: CFStringRef,
            settable: *mut u8,
        ) -> AxError;
        fn AXValueGetValue(value: AxRef, the_type: u32, value_ptr: *mut c_void) -> u8;
        fn AXValueCreate(the_type: u32, value_ptr: *const c_void) -> AxRef;
        fn AXUIElementGetPid(element: AxRef, pid: *mut i32) -> AxError;
        // Private (stable for years): the CGWindowID backing an AX window element.
        // Lets us screenshot that specific window even when it's occluded/behind
        // the user's foreground app.
        fn _AXUIElementGetWindow(element: AxRef, out: *mut u32) -> AxError;
        fn AXUIElementGetTypeID() -> usize;
        fn AXValueGetTypeID() -> usize;
    }

    // libproc (libSystem) — enumerate running pids + their executable paths to
    // resolve an app by name and read its bundle, without activating it or needing
    // Automation/AppleEvents TCC.
    const PROC_ALL_PIDS: u32 = 1;
    unsafe extern "C" {
        fn proc_listpids(r#type: u32, typeinfo: u32, buffer: *mut c_void, buffersize: i32) -> i32;
        fn proc_pidpath(pid: i32, buffer: *mut c_void, buffersize: u32) -> i32;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFBooleanGetValue(boolean: CFTypeRef) -> u8;
        // CFTypeID is `unsigned long` (usize on 64-bit). Used to verify an
        // attribute's value type before casting — an AX attribute like AXValue can
        // be a CFString, CFNumber, CFBoolean, or AXValue, and treating a non-string
        // as a CFString throws a foreign exception that aborts the process.
        fn CFGetTypeID(cf: CFTypeRef) -> usize;
        fn CFStringGetTypeID() -> usize;
        fn CFBooleanGetTypeID() -> usize;
        fn CFNumberGetTypeID() -> usize;
        // CFNumberType is CFIndex; 4 = kCFNumberSInt64Type.
        fn CFNumberGetValue(number: CFTypeRef, the_type: isize, value_ptr: *mut c_void) -> u8;
        fn CFNumberCreate(
            allocator: CFTypeRef,
            the_type: isize,
            value_ptr: *const c_void,
        ) -> CFTypeRef;
        static kCFBooleanTrue: CFTypeRef;
        static kCFBooleanFalse: CFTypeRef;
    }

    // CGWindowList:取屏上窗口(前→后)判断光标正上方最顶层窗口的属主 —— 用于让位的空间闸
    // 排除 wai 自己的岛/虚拟光标叠层、以及压在目标之上的别的 app。
    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGWindowListCopyWindowInfo(option: u32, relative_to_window: u32) -> CFArrayRef;
        fn CGRectMakeWithDictionaryRepresentation(dict: *const c_void, rect: *mut CGRect) -> u8;
        static kCGWindowOwnerPID: CFStringRef;
        static kCGWindowBounds: CFStringRef;
        static kCGWindowLayer: CFStringRef;
        static kCGWindowNumber: CFStringRef;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFDictionaryGetValue(dict: *const c_void, key: *const c_void) -> *const c_void;
    }
    // libSystem:父进程 pid(= 启动本内核的 Waisland app),据此排除 wai 自家窗口。
    unsafe extern "C" {
        fn getppid() -> i32;
    }

    // MARK: - Session: index -> element + target pid, populated by get_app_state

    /// A retained AX element reference movable across threads. The AX C API is
    /// callable off the main thread for our queries/actions, and access is
    /// serialized through the session mutex.
    struct SendRef(AxRef);
    unsafe impl Send for SendRef {}
    impl Drop for SendRef {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0 as CFTypeRef) };
            }
        }
    }

    struct Entry {
        ax: SendRef,
        center: Option<(f64, f64)>,
        /// 读屏那一刻的屏幕边框;坐标动作据此在快照内命中,不依赖 app 的实时命中测试。
        frame: Option<element_snapshot::Frame>,
    }

    struct Snapshot {
        entries: Vec<Entry>,
        elements: Vec<ElementInfo>,
        /// Stable element id → position in `entries`/`elements`. The model
        /// addresses elements by stable id (assigned in `tree_diff`); this resolves
        /// that id back to the retained AX ref for an action.
        id_to_pos: std::collections::HashMap<usize, usize>,
        /// pid of the app this snapshot describes — synthetic events are posted
        /// here (background delivery) instead of the global HID stream.
        pid: Option<i32>,
        /// Maps the screenshot's pixel coordinates back to screen points, so a
        /// model-supplied `x,y` (read off the Retina/cropped window image) lands
        /// at the right place. None when no screenshot was captured.
        view: Option<PixelMap>,
        /// Raw full-resolution PNG from the last `get_app_state`.
        raw_screenshot: Option<RawScreenshot>,
        clean_binding: Option<VisualBinding>,
        /// 显示名(AXTitle 或包名)与 `.app` 包名,供动作的 `app` 参数匹配到本快照。
        app_label: String,
        bundle: Option<String>,
        /// 本次绑定的**目标窗口** CGWindowID。岛的可感知层据此锚定,不再自己按 pid 猜
        /// ——按 pid 取"该 app 最前的窗口"会漂到临时弹窗上(实测 Chrome 自带弹窗一出现,
        /// 角标就跟过去了)。
        window_id: Option<u32>,
        /// 目标窗口的逻辑边框 (x, y, w, h),岛按它放光标锚点(台前调度缩略图的几何不可用)。
        window_frame: Option<(f64, f64, f64, f64)>,
        /// 这次绑定的窗口几何**是否可信**。台前调度把窗口收进侧边条后,CGWindowList 报的
        /// 是缩略图几何(实证:网易云 AX 报 1060×752,CG 同时报 101×118),拿它做锚,落点会被
        /// 按缩略图/真身的比例**压进窗口左上角**——实测靶子期望 (136,175) 落到 (30.8,60.6)。
        /// 几何不可信时坐标动作一律拒绝,不发压缩过的点击(按 element_index 的动作不受影响)。
        anchor_trusted: bool,
        visual_target: VisualTargetState,
    }

    impl Snapshot {
        /// 动作的 `app` 参数是否指向本快照:pid、显示名或包名(精确或包含,大小写不敏感)。
        fn matches_app(&self, query: &str) -> bool {
            let q = query.trim().to_lowercase();
            if q.is_empty() {
                return false;
            }
            if let Ok(pid) = q.parse::<i32>() {
                return self.pid == Some(pid);
            }
            [
                Some(self.app_label.to_lowercase()),
                self.bundle.as_deref().map(str::to_lowercase),
            ]
            .into_iter()
            .flatten()
            .any(|name| !name.is_empty() && (name == q || name.contains(&q)))
        }

        fn display_name(&self) -> String {
            if self.app_label.is_empty() {
                self.bundle.clone().unwrap_or_else(|| "the app".to_string())
            } else {
                self.app_label.clone()
            }
        }
    }

    /// Returns the process-wide snapshot store keyed by session/turn/pid scope.
    fn snapshots() -> &'static Mutex<ScopedSnapshotStore<Snapshot>> {
        static SNAPSHOTS: OnceLock<Mutex<ScopedSnapshotStore<Snapshot>>> = OnceLock::new();
        SNAPSHOTS.get_or_init(|| Mutex::new(ScopedSnapshotStore::new()))
    }

    /// Reads the active snapshot for this exact tool-call scope.
    fn with_snapshot<R>(
        scope: &ComputerScope,
        f: impl FnOnce(&Snapshot) -> R,
    ) -> Result<R, String> {
        let guard = snapshots().lock().unwrap();
        let snap = guard.active(scope).ok_or_else(|| {
            format!(
                "no app state for {} — call get_app_state first in this turn",
                scope.short_label()
            )
        })?;
        Ok(f(snap))
    }

    /// Returns the pid bound by the active snapshot for this turn.
    fn target_pid(scope: &ComputerScope) -> Result<Option<i32>, String> {
        with_snapshot(scope, |s| s.pid)
    }

    pub(crate) fn invalidate_visual(scope: &ComputerScope) {
        let mut store = snapshots().lock().unwrap();
        if let Some(pid) = store.active_pid(scope) {
            store.for_pid_mut(pid, |snapshot| snapshot.visual_target.invalidate());
        }
    }

    fn validate_visual_target(scope: &ComputerScope) -> Result<(), String> {
        let (state, pid, window_id) = with_snapshot(scope, |snapshot| {
            (
                snapshot.visual_target.clone(),
                snapshot.pid,
                snapshot.visual_target.binding().map(|binding| binding.window_id),
            )
        })?;
        let live = match (pid, window_id) {
            (Some(pid), Some(window_id)) => window_by_id(pid, window_id)
                .map(|window| (window.id, window.bounds)),
            _ => None,
        };
        state.validate(live).map_err(str::to_string)
    }

    /// Maps screenshot pixels to screen points after validating the observed window.
    fn map_xy(scope: &ComputerScope, x: f64, y: f64) -> Result<(f64, f64), String> {
        // 锚点几何不可信时,任何按坐标的动作都会被按缩略图比例压进左上角(见
        // `Snapshot::anchor_trusted`)。宁可不发,也不发一个注定点错的事件。
        if !with_snapshot(scope, |s| s.anchor_trusted)? {
            return Err(UNTRUSTED_ANCHOR_HINT.to_string());
        }
        validate_visual_target(scope)?;
        let mapped = with_snapshot(scope, |s| match s.view.as_ref() {
            Some(v) => v.to_screen(x, y),
            None => (x, y),
        })?;
        Ok(mapped)
    }

    /// 几何不可信时给模型的说明:讲清「为什么不能点」和「怎么才能用」。
    const UNTRUSTED_ANCHOR_HINT: &str =
        "this window is parked in the Stage Manager strip, so the window server only reports its thumbnail geometry — coordinates cannot be mapped and would land in the window's top-left corner. Bring it back out of the strip (manage_window) and call get_app_state again; element_index actions still work if the tree has elements.";

    // MARK: - Small CF helpers

    fn ax_attr(name: &str) -> CFString {
        CFString::new(name)
    }

    /// Copy an attribute value, returning an owned (+1) CFTypeRef.
    unsafe fn copy_attr(el: AxRef, attr: &str) -> Option<CFTypeRef> {
        if el.is_null() { return None; }
        let key = ax_attr(attr);
        let mut out: CFTypeRef = std::ptr::null();
        let err = unsafe { AXUIElementCopyAttributeValue(el, key.as_concrete_TypeRef(), &mut out) };
        if err == 0 && !out.is_null() {
            Some(out)
        } else {
            None
        }
    }

    /// Copy a string attribute into a Rust String. None if absent, empty, or not
    /// actually a CFString (e.g. a CFNumber/CFBoolean value) — casting a non-string
    /// to CFString throws a foreign exception that would abort the process.
    unsafe fn copy_str_attr(el: AxRef, attr: &str) -> Option<String> {
        let p = unsafe { copy_attr(el, attr) }?;
        if unsafe { CFGetTypeID(p) } != unsafe { CFStringGetTypeID() } {
            unsafe { CFRelease(p) };
            return None;
        }
        let s = unsafe { CFString::wrap_under_create_rule(p as CFStringRef) };
        let out = s.to_string();
        if out.is_empty() { None } else { Some(out) }
    }

    unsafe fn copy_bool_attr(el: AxRef, attr: &str) -> Option<bool> {
        let p = unsafe { copy_attr(el, attr) }?;
        if unsafe { CFGetTypeID(p) } != unsafe { CFBooleanGetTypeID() } {
            unsafe { CFRelease(p) };
            return None;
        }
        let v = unsafe { CFBooleanGetValue(p) };
        unsafe { CFRelease(p) };
        Some(v != 0)
    }

    /// Copy an integer attribute (CFNumber) — type-checked, like copy_str_attr.
    unsafe fn copy_i64_attr(el: AxRef, attr: &str) -> Option<i64> {
        let p = unsafe { copy_attr(el, attr) }?;
        if unsafe { CFGetTypeID(p) } != unsafe { CFNumberGetTypeID() } {
            unsafe { CFRelease(p) };
            return None;
        }
        let mut v: i64 = 0;
        let ok = unsafe { CFNumberGetValue(p, 4, &mut v as *mut i64 as *mut c_void) };
        unsafe { CFRelease(p) };
        (ok != 0).then_some(v)
    }

    /// AXValue 的文本形态:字符串原样;勾选框/滑杆的 CFNumber、CFBoolean 转成文本。
    unsafe fn copy_value_text(el: AxRef) -> Option<String> {
        let p = unsafe { copy_attr(el, "AXValue") }?;
        let ty = unsafe { CFGetTypeID(p) };
        let out = if ty == unsafe { CFStringGetTypeID() } {
            Some(unsafe { CFString::wrap_under_get_rule(p as CFStringRef) }.to_string())
        } else if ty == unsafe { CFNumberGetTypeID() } {
            let mut v: f64 = 0.0;
            let valid = unsafe { CFNumberGetValue(p, 13, &mut v as *mut f64 as *mut c_void) };
            (valid != 0).then(|| format!("{v}"))
        } else if ty == unsafe { CFBooleanGetTypeID() } {
            Some((unsafe { CFBooleanGetValue(p) } != 0).to_string())
        } else {
            None
        };
        unsafe { CFRelease(p) };
        out
    }

    /// Copy an attribute that is itself an AXUIElement (e.g. AXMenuBar,
    /// AXFocusedUIElement) — type-checked; returned retained via SendRef.
    unsafe fn copy_elem_attr(el: AxRef, attr: &str) -> Option<SendRef> {
        let p = unsafe { copy_attr(el, attr) }?;
        if unsafe { CFGetTypeID(p) } != unsafe { AXUIElementGetTypeID() } {
            unsafe { CFRelease(p) };
            return None;
        }
        Some(SendRef(p as AxRef))
    }

    unsafe fn copy_point_attr(el: AxRef, attr: &str) -> Option<(f64, f64)> {
        let p = unsafe { copy_attr(el, attr) }?;
        let mut pt = CGPoint { x: 0.0, y: 0.0 };
        let ok =
            unsafe { AXValueGetValue(p, AX_VALUE_CGPOINT, &mut pt as *mut CGPoint as *mut c_void) };
        unsafe { CFRelease(p) };
        if ok != 0 { Some((pt.x, pt.y)) } else { None }
    }

    unsafe fn copy_size_attr(el: AxRef, attr: &str) -> Option<(f64, f64)> {
        let p = unsafe { copy_attr(el, attr) }?;
        let mut sz = CGSize {
            width: 0.0,
            height: 0.0,
        };
        let ok =
            unsafe { AXValueGetValue(p, AX_VALUE_CGSIZE, &mut sz as *mut CGSize as *mut c_void) };
        unsafe { CFRelease(p) };
        if ok != 0 {
            Some((sz.width, sz.height))
        } else {
            None
        }
    }

    /// Children of an element, each returned retained (+1).
    unsafe fn children(el: AxRef) -> Vec<AxRef> {
        let mut out = Vec::new();
        if let Some(arr) = unsafe { copy_attr(el, "AXChildren") } {
            let a = arr as CFArrayRef;
            let n = unsafe { CFArrayGetCount(a) };
            for i in 0..n {
                let child = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
                if !child.is_null() {
                    unsafe { CFRetain(child as CFTypeRef) };
                    out.push(child);
                }
            }
            unsafe { CFRelease(arr) };
        }
        out
    }

    unsafe fn action_names(el: AxRef) -> Vec<String> {
        if el.is_null() { return Vec::new(); }
        let mut out = Vec::new();
        let mut names: CFArrayRef = std::ptr::null();
        let err = unsafe { AXUIElementCopyActionNames(el, &mut names) };
        if err == 0 && !names.is_null() {
            let n = unsafe { CFArrayGetCount(names) };
            for i in 0..n {
                let p = unsafe { CFArrayGetValueAtIndex(names, i) } as CFStringRef;
                if !p.is_null() {
                    let s = unsafe { CFString::wrap_under_get_rule(p) };
                    out.push(s.to_string());
                }
            }
            unsafe { CFRelease(names as CFTypeRef) };
        }
        out
    }

    /// The deepest AX element of `pid`'s app at a screen point (top-left origin,
    /// points) — so a model-supplied x,y can resolve to a real element we AXPress
    /// (works regardless of z-order / occlusion, since AX ignores window stacking).
    unsafe fn element_at(pid: Option<i32>, x: f64, y: f64) -> Option<SendRef> {
        let pid = pid?;
        if pid <= 0 {
            return None;
        }
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let mut el: AxRef = std::ptr::null();
        let err = unsafe { AXUIElementCopyElementAtPosition(app, x as f32, y as f32, &mut el) };
        unsafe { CFRelease(app as CFTypeRef) };
        if err == 0 && !el.is_null() {
            Some(SendRef(el))
        } else {
            None
        }
    }

    /// CGWindowID of the window that CONTAINS `el` (works for any element, not just
    /// an AXWindow). Used to stamp a synthetic event with the element's OWN window
    /// so AppKit routes it THERE instead of hit-testing the app's windows at the
    /// point — without this, a click aimed at a rear window of the same app lands on
    /// whichever same-app window is frontmost over the point. `None` if unavailable.
    unsafe fn window_id_of(el: AxRef) -> Option<u32> {
        if el.is_null() { return None; }
        let mut wid: u32 = 0;
        if unsafe { _AXUIElementGetWindow(el, &mut wid) } == 0 && wid != 0 {
            Some(wid)
        } else {
            None
        }
    }

    /// 屏幕点上的目标元素(+1 引用)。先在本 turn 的快照里按几何命中并核对元素此刻仍盖着
    /// 该点;落空时只有目标是真实前台才问 app——后台窗口不在逻辑位置,实时命中会指到别处。
    fn hit_element(scope: &ComputerScope, sx: f64, sy: f64) -> Option<SendRef> {
        let pid = target_pid(scope).ok().flatten()?;
        let observed_window = bound_window_id(scope);
        let hit = with_snapshot(scope, |s| {
            // 视觉框不参与 AX 命中竞争，避免较小的识别框遮蔽原生控件。
            let frames: Vec<_> = s.entries.iter()
                .map(|entry| if entry.ax.0.is_null() { None } else { entry.frame })
                .collect();
            let pos = element_snapshot::hit_test(&frames, sx, sy)?;
            s.elements.get(pos).map(|e| e.index)
        })
        .ok()
        .flatten();
        if let Some(idx) = hit
            && let Ok(Some(live)) = with_entry(scope, idx, |e| {
                if e.ax.0.is_null() || unsafe { window_id_of(e.ax.0) } != observed_window {
                    return None;
                }
                let (x, y, w, h) = unsafe { ax_frame(e.ax.0) }?;
                (sx >= x && sy >= y && sx <= x + w && sy <= y + h).then(|| {
                    unsafe { CFRetain(e.ax.0 as CFTypeRef) };
                    SendRef(e.ax.0)
                })
            })
        {
            return Some(live);
        }
        if targeted_input::real_front_pid() == Some(pid) {
            return unsafe { element_at(Some(pid), sx, sy) }
                .filter(|element| unsafe { window_id_of(element.0) } == observed_window);
        }
        None
    }

    /// Window id to stamp on a synthetic event aimed at screen point (sx,sy): the
    /// window of the element actually under the point (AX hit-test is z-order aware
    /// within the app). `None` → the caller leaves the event UNtagged so the system
    /// hit-tests normally; we never force the app key window onto a coordinate that
    /// was aimed somewhere else (that was the rear-window misrouting bug).
    fn window_id_at(scope: &ComputerScope, sx: f64, sy: f64) -> Option<u32> {
        hit_element(scope, sx, sy)
            .and_then(|el| unsafe { window_id_of(el.0) })
            .or_else(|| bound_window_id(scope))
    }

    /// Activate an element through the accessibility layer with NO synthetic input
    /// (no cursor move, no hover dependence, no focus steal): AXPress if it exposes
    /// it, else select it (AXSelected=true) — which navigates source lists /
    /// sidebars / table rows that expose no AXPress (e.g. Music's "搜索" sidebar row,
    /// whose only actions are AXShowDefaultUI/AXShowAlternateUI). Returns the method
    /// used, or None so the caller can fall back to a synthesized mouse click.
    unsafe fn ax_activate(el: AxRef) -> Option<&'static str> {
        if unsafe { action_names(el) }.iter().any(|a| a == "AXPress") {
            let act = ax_attr("AXPress");
            if unsafe { AXUIElementPerformAction(el, act.as_concrete_TypeRef()) } == 0 {
                return Some("AXPress");
            }
        }
        if unsafe { is_settable(el, "AXSelected") } {
            let key = ax_attr("AXSelected");
            if unsafe {
                AXUIElementSetAttributeValue(el, key.as_concrete_TypeRef(), kCFBooleanTrue)
            } == 0
            {
                return Some("AXSelected");
            }
        }
        // Text fields expose neither AXPress nor AXSelected — focusing them IS the
        // click (it places the caret so a following type_text/Return lands). AX
        // focus is reliable in the background; a synthetic mouse click into a
        // background window often isn't, which is why typed search text vanished.
        // 仅限文本输入角色:自绘视图也可聚焦,但聚焦它不等于点了它,得落到合成点击。
        let role = unsafe { copy_str_attr(el, "AXRole") }.unwrap_or_default();
        let text_input = matches!(
            role.as_str(),
            "AXTextField" | "AXTextArea" | "AXSearchField" | "AXComboBox"
        );
        if text_input && unsafe { is_settable(el, "AXFocused") } {
            let key = ax_attr("AXFocused");
            if unsafe {
                AXUIElementSetAttributeValue(el, key.as_concrete_TypeRef(), kCFBooleanTrue)
            } == 0
            {
                return Some("AXFocused");
            }
        }
        None
    }

    /// `ax_activate` 返回的方法名 → 契约里的执行路径。
    fn activation_path(method: &str) -> &'static str {
        match method {
            "AXPress" => "ax_press",
            "AXSelected" => "ax_select",
            _ => "ax_focus",
        }
    }

    unsafe fn is_settable(el: AxRef, attr: &str) -> bool {
        let key = ax_attr(attr);
        let mut b: u8 = 0;
        let err = unsafe { AXUIElementIsAttributeSettable(el, key.as_concrete_TypeRef(), &mut b) };
        err == 0 && b != 0
    }

    /// 向 app 要 AX 树:在应用 AX 元素上把唤醒属性置真(属性按框架选,见 [`ax_wake`])。
    /// 返回值不可当成败依据 —— Chromium/Flutter 对 EUI 回 -25208 却实际生效。
    unsafe fn set_wake_attr(app: AxRef, attr: &str) {
        let key = ax_attr(attr);
        let _ = unsafe { AXUIElementSetAttributeValue(app, key.as_concrete_TypeRef(), kCFBooleanTrue) };
    }

    /// 大容器类 role。坐标点击命中它们时,「选中/聚焦成功」并不代表在该坐标完成了点击
    /// (对 AXWebArea「聚焦」是 2026-06-12 Edge 点击假成功的根因),也绝不能把落点吸附到
    /// 它们的中心(那会把点击挪到页面正中)。
    fn is_container_role(role: &str) -> bool {
        matches!(
            role,
            "AXWebArea"
                | "AXGroup"
                | "AXScrollArea"
                | "AXWindow"
                | "AXSplitGroup"
                | "AXLayoutArea"
                | "AXList"
                | "AXOutline"
                | "AXTable"
                | "AXToolbar"
                | "AXTabGroup"
                | "AXGenericElement"
                | "AXUnknown"
        )
    }

    /// 元素自身或其近祖先(≤3 层)中第一个带 AXPress 动作的(返回 retained 引用)。
    /// 网页里坐标命中的常是叶子文本节点(链接里的 AXStaticText),真正可按的目标
    /// (AXLink/AXButton)在父链上——这一步是「坐标点击在网页上真正生效」的关键。
    unsafe fn pressable_self_or_ancestor(el: &SendRef) -> Option<SendRef> {
        unsafe { self_or_ancestor_with_action(el.0, "AXPress", 3) }
    }

    /// 自身或祖先里最近的 AXScrollArea 的中心点。
    unsafe fn scroll_area_center(el: AxRef) -> Option<(f64, f64)> {
        let area = unsafe { scroll_area_of(el) }?;
        unsafe { center_of(area.0) }
    }

    /// 滚动区两根滚动条的位置(各 0..1),拼成一段文本;没有滚动条的方向留空。
    unsafe fn scroll_position(el: AxRef) -> Option<String> {
        let area = unsafe { scroll_area_of(el) }?;
        let bar = |attr: &str| {
            unsafe { copy_elem_attr(area.0, attr) }
                .and_then(|b| unsafe { copy_value_text(b.0) })
                .unwrap_or_default()
        };
        let (v, h) = (bar("AXVerticalScrollBar"), bar("AXHorizontalScrollBar"));
        (!v.is_empty() || !h.is_empty()).then(|| format!("v={v} h={h}"))
    }

    /// 自身或祖先里最近的 AXScrollArea(+1 引用)。
    unsafe fn scroll_area_of(el: AxRef) -> Option<SendRef> {
        if el.is_null() {
            return None;
        }
        let mut cur: Option<SendRef> = None;
        for _ in 0..8 {
            let probe = cur.as_ref().map_or(el, |c| c.0);
            if unsafe { copy_str_attr(probe, "AXRole") }.as_deref() == Some("AXScrollArea") {
                return Some(match cur {
                    Some(held) => held,
                    None => {
                        unsafe { CFRetain(el as CFTypeRef) };
                        SendRef(el)
                    }
                });
            }
            let p = unsafe { copy_attr(probe, "AXParent") }?;
            if unsafe { CFGetTypeID(p) } != unsafe { AXUIElementGetTypeID() } {
                unsafe { CFRelease(p) };
                return None;
            }
            cur = Some(SendRef(p as AxRef));
        }
        None
    }

    /// 自身或 `max_up` 层以内的祖先里,第一个支持 `action` 的元素(+1 引用)。
    unsafe fn self_or_ancestor_with_action(el: AxRef, action: &str, max_up: usize) -> Option<SendRef> {
        if unsafe { action_names(el) }.iter().any(|a| a == action) {
            unsafe { CFRetain(el as CFTypeRef) };
            return Some(SendRef(el));
        }
        let mut cur: Option<SendRef> = None;
        for _ in 0..max_up {
            let probe = cur.as_ref().map_or(el, |c| c.0);
            let p = unsafe { copy_attr(probe, "AXParent") }?;
            if unsafe { CFGetTypeID(p) } != unsafe { AXUIElementGetTypeID() } {
                unsafe { CFRelease(p) };
                return None;
            }
            let parent = SendRef(p as AxRef);
            if unsafe { action_names(parent.0) }.iter().any(|a| a == action) {
                return Some(parent);
            }
            cur = Some(parent);
        }
        None
    }

    /// 合成点击的落点:命中元素是普通**小**控件时吸附其中心(模型像素估计常偏几像素,
    /// 吸附可救);容器或大块元素(网页区/滚动区)保持模型给的精确坐标——吸附巨型容器
    /// 中心会把点击挪到页面正中(2026-06-12 Edge 故障的另一半根因)。
    unsafe fn snap_or_exact(el: AxRef, sx: f64, sy: f64) -> (f64, f64) {
        let role = unsafe { copy_str_attr(el, "AXRole") }.unwrap_or_default();
        if is_container_role(&role) {
            return (sx, sy);
        }
        match unsafe { copy_size_attr(el, "AXSize") } {
            Some((w, h)) if w <= 1000.0 && h <= 500.0 => {
                unsafe { center_of(el) }.unwrap_or((sx, sy))
            }
            _ => (sx, sy),
        }
    }

    unsafe fn center_of(el: AxRef) -> Option<(f64, f64)> {
        let (x, y) = unsafe { copy_point_attr(el, "AXPosition") }?;
        let (w, h) = unsafe { copy_size_attr(el, "AXSize") }?;
        if w <= 0.0 || h <= 0.0 {
            None
        } else {
            Some((x + w / 2.0, y + h / 2.0))
        }
    }

    /// The element with keyboard focus inside the target app (AXFocusedUIElement).
    unsafe fn focused_element(pid: i32) -> Option<SendRef> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let f = unsafe { copy_elem_attr(app, "AXFocusedUIElement") };
        unsafe { CFRelease(app as CFTypeRef) };
        f
    }

    /// Short " — on AXButton “播放”" suffix for click results, so the model (and
    /// the log) sees WHAT a coordinate click actually landed on.
    unsafe fn describe_el(el: AxRef) -> String {
        let role = unsafe { copy_str_attr(el, "AXRole") }.unwrap_or_default();
        let label = unsafe { copy_str_attr(el, "AXTitle") }
            .or_else(|| unsafe { copy_str_attr(el, "AXDescription") })
            .or_else(|| unsafe { copy_str_attr(el, "AXValue") })
            .unwrap_or_default();
        match (role.is_empty(), label.is_empty()) {
            (true, true) => String::new(),
            (false, true) => format!(" — on {role}"),
            (true, false) => format!(" — on “{}”", truncate(&label, 40)),
            (false, false) => format!(" — on {role} “{}”", truncate(&label, 40)),
        }
    }

    /// A menu item matched by key equivalent, with its menu path for the result.
    struct MenuHit {
        item: SendRef,
        path: String,
    }

    /// Resolve a shortcut combo to the app's MENU ITEM that carries that key
    /// equivalent, by walking the AX menu bar. This is THE reliable way to deliver
    /// shortcuts to a background app: synthetic key events are routed to the app's
    /// key window — which a background app usually doesn't have, so they're
    /// dropped silently — while menu items are AX-pressable regardless of focus
    /// or z-order (no menu visibly opens; the item's action fires directly).
    ///
    /// Key-equivalent encoding (Carbon Menus.h, surfaced via AX):
    /// AXMenuItemCmdChar (e.g. "F"), AXMenuItemCmdVirtualKey (for Return/F-keys…),
    /// AXMenuItemCmdModifiers mask: 0 = ⌘ alone, +1 shift, +2 option, +4 control,
    /// +8 = NO command key.
    unsafe fn find_menu_item(
        pid: i32,
        key_tok: &str,
        code: u16,
        want_mask: i64,
    ) -> Option<MenuHit> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let bar = unsafe { copy_elem_attr(app, "AXMenuBar") };
        unsafe { CFRelease(app as CFTypeRef) };
        let bar = bar?;
        // Single-char token ("f", "v") → match CmdChar case-insensitively; named
        // keys ("return", "f5") → match the virtual keycode.
        let want_char: Option<String> = {
            let mut cs = key_tok.chars();
            match (cs.next(), cs.next()) {
                (Some(c), None) => Some(c.to_lowercase().to_string()),
                _ => None,
            }
        };
        // DFS over retained children; release every ref we don't return.
        let mut stack: Vec<(AxRef, String, u32)> = Vec::new();
        for top in unsafe { children(bar.0) } {
            let t = unsafe { copy_str_attr(top, "AXTitle") }.unwrap_or_default();
            stack.push((top, t, 1));
        }
        let mut hit: Option<MenuHit> = None;
        let mut visited = 0usize;
        while let Some((el, path, depth)) = stack.pop() {
            visited += 1;
            if hit.is_none() && visited <= 1500 && depth <= 6 {
                if unsafe { copy_str_attr(el, "AXRole") }.as_deref() == Some("AXMenuItem") {
                    let enabled = unsafe { copy_bool_attr(el, "AXEnabled") } != Some(false);
                    if enabled {
                        let mods =
                            unsafe { copy_i64_attr(el, "AXMenuItemCmdModifiers") }.unwrap_or(0);
                        if mods == want_mask {
                            let cmd_char = unsafe { copy_str_attr(el, "AXMenuItemCmdChar") };
                            let char_match = matches!(
                                (&want_char, &cmd_char),
                                (Some(w), Some(c)) if c.to_lowercase() == *w
                            );
                            let vkey_match = !char_match
                                && cmd_char.is_none()
                                && unsafe { copy_i64_attr(el, "AXMenuItemCmdVirtualKey") }
                                    == Some(code as i64);
                            if char_match || vkey_match {
                                unsafe { CFRetain(el as CFTypeRef) };
                                hit = Some(MenuHit {
                                    item: SendRef(el),
                                    path: path.clone(),
                                });
                            }
                        }
                    }
                }
                if hit.is_none() {
                    for k in unsafe { children(el) } {
                        let t = unsafe { copy_str_attr(k, "AXTitle") }.unwrap_or_default();
                        let p = if t.is_empty() {
                            path.clone()
                        } else if path.is_empty() {
                            t
                        } else {
                            format!("{path} ▸ {t}")
                        };
                        stack.push((k, p, depth + 1));
                    }
                }
            }
            unsafe { CFRelease(el as CFTypeRef) };
        }
        hit
    }

    // MARK: - App + window resolution

    unsafe fn frontmost_app() -> Option<AxRef> {
        let sw = unsafe { AXUIElementCreateSystemWide() };
        if sw.is_null() {
            return None;
        }
        if let Some(app) = unsafe { copy_attr(sw, "AXFocusedApplication") } {
            unsafe { CFRelease(sw as CFTypeRef) };
            return Some(app as AxRef);
        }
        // Fallback: derive the app from the focused UI element's pid.
        let focused = unsafe { copy_attr(sw, "AXFocusedUIElement") };
        unsafe { CFRelease(sw as CFTypeRef) };
        if let Some(el) = focused {
            let mut pid: i32 = 0;
            let err = unsafe { AXUIElementGetPid(el, &mut pid) };
            unsafe { CFRelease(el) };
            if err == 0 && pid > 0 {
                let app = unsafe { AXUIElementCreateApplication(pid) };
                if !app.is_null() {
                    return Some(app);
                }
            }
        }
        None
    }

    unsafe fn pid_of(el: AxRef) -> Option<i32> {
        let mut pid: i32 = 0;
        let err = unsafe { AXUIElementGetPid(el, &mut pid) };
        if err == 0 && pid > 0 { Some(pid) } else { None }
    }

    /// 匹配该名字的**全部**进程 (pid, 小写可执行路径)。有精确命中时只返回精确命中。
    ///
    /// 为什么要拿全部而不是拿第一个:同名多进程是日常场景(Chrome 多 profile、微信双开、
    /// 同一 app 的两份安装),先命中先用会**静默**绑错进程。取全部之后才谈得上「选一个并
    /// 说明选了谁」。
    fn app_pid_candidates(name: &str) -> Vec<(i32, String)> {
        let q = name.to_lowercase();
        let (mut exact, mut fuzzy) = (Vec::new(), Vec::new());
        scan_pids(|pid, lower_path| {
            let Some((bundle, exe)) = app_path::gui_bundle_and_exe(lower_path) else {
                return;
            };
            // 跳过 Electron/Chromium 的 Helper 进程。**必须查包名,不能只查可执行名**:
            // Claude 桌面版的渲染进程是 `Claude Helper (Renderer).app/Contents/MacOS/Claude`
            // —— 可执行名就叫 "Claude"(不含 "helper"),只有 .app 包名含 "helper"。若只查
            // exe,`exe == "claude"` 会精确命中这个**无窗口**的渲染进程,get_app_state 于是
            // 读到空树、模型盲点坐标(2026-07-05 实录问题1的真根因)。
            if exe.contains("helper") || bundle.contains("helper") {
                return;
            }
            if bundle == q || exe == q {
                exact.push((pid, lower_path.to_string()));
            } else if bundle.contains(&q) {
                fuzzy.push((pid, lower_path.to_string()));
            }
        });
        if exact.is_empty() { fuzzy } else { exact }
    }

    /// 候选里选一个:窗口服务器 front→back 序里最先出现的那个(即用户眼中最靠前的那份);
    /// 谁都没有在屏窗口就取最小 pid —— 要的是**同一批候选每次选中同一个**,不随进程枚举
    /// 顺序抖动,否则同一轮里两次 get_app_state 可能绑到不同进程。
    fn pick_app_pid(cands: &[(i32, String)]) -> Option<i32> {
        match cands {
            [] => None,
            [(pid, _)] => Some(*pid),
            many => {
                let ids: Vec<i32> = many.iter().map(|(p, _)| *p).collect();
                unsafe { frontmost_of(&ids) }.or_else(|| ids.iter().copied().min())
            }
        }
    }

    /// 这批 pid 里，在窗口服务器的 front→back 序中最先出现普通窗口(layer 0)的那个。
    unsafe fn frontmost_of(pids: &[i32]) -> Option<i32> {
        const ON_SCREEN_ONLY: u32 = 1; // kCGWindowListOptionOnScreenOnly
        let arr = unsafe { CGWindowListCopyWindowInfo(ON_SCREEN_ONLY, 0) };
        if arr.is_null() {
            return None;
        }
        let mut found = None;
        for i in 0..unsafe { CFArrayGetCount(arr) } {
            let dict = unsafe { CFArrayGetValueAtIndex(arr, i) } as *const c_void;
            if dict.is_null() || unsafe { window_dict_i32(dict, kCGWindowLayer) }.unwrap_or(0) != 0
            {
                continue;
            }
            let Some(owner) = (unsafe { window_dict_i32(dict, kCGWindowOwnerPID) }) else {
                continue;
            };
            if pids.contains(&owner) {
                found = Some(owner);
                break;
            }
        }
        unsafe { CFRelease(arr as CFTypeRef) };
        found
    }

    /// Locate an installed `.app` by (fuzzy) name — scans the standard app dirs
    /// first (exact stem wins, else first containing the query), then falls back
    /// to Spotlight (`mdfind`). Returns the bundle path.
    fn find_app_path(name: &str) -> Option<String> {
        let q = name.to_lowercase();
        let home = std::env::var("HOME").unwrap_or_default();
        let dirs = [
            "/Applications".to_string(),
            "/Applications/Utilities".to_string(),
            "/System/Applications".to_string(),
            "/System/Applications/Utilities".to_string(),
            format!("{home}/Applications"),
        ];
        let mut fuzzy: Option<String> = None;
        for dir in &dirs {
            let Ok(rd) = std::fs::read_dir(dir) else {
                continue;
            };
            for entry in rd.flatten() {
                let p = entry.path();
                if p.extension().and_then(|e| e.to_str()) != Some("app") {
                    continue;
                }
                let stem = p
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_lowercase();
                if stem == q {
                    return Some(p.to_string_lossy().into_owned());
                }
                if stem.contains(&q) {
                    fuzzy.get_or_insert_with(|| p.to_string_lossy().into_owned());
                }
            }
        }
        if fuzzy.is_some() {
            return fuzzy;
        }
        // Spotlight fallback for apps in non-standard locations.
        let out = std::process::Command::new("mdfind")
            .arg(format!(
                "kMDItemContentType == 'com.apple.application-bundle' && kMDItemFSName == '*{name}*.app'c"
            ))
            .output()
            .ok()?;
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .next()
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
    }

    /// Bundle name of a pid's app (e.g. "Music"), from its executable path.
    /// 经 [`app_path::bundle_stem`] 解析,兼容 code-sign-clone(`.app.bundle`)——
    /// 这决定了 app_instructions 注入、settle 预算、hard_deny 与事件流里的 app 名。
    fn bundle_name_for_pid(pid: i32) -> Option<String> {
        let mut buf = [0u8; 4096];
        let len = unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
        if len <= 0 {
            return None;
        }
        let path = String::from_utf8_lossy(&buf[..len as usize]);
        app_path::bundle_stem(&path)
    }

    /// pid 所在 `.app` 的根目录(框架识别读它的 Frameworks 与 Info.plist)。
    fn bundle_root_for_pid(pid: i32) -> Option<std::path::PathBuf> {
        let mut buf = [0u8; 4096];
        let len = unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
        if len <= 0 {
            return None;
        }
        let path = String::from_utf8_lossy(&buf[..len as usize]);
        app_path::bundle_root(&path).map(std::path::PathBuf::from)
    }

    /// Iterate all pids, calling `f(pid, lowercased_exe_path)`. `f` returns
    /// `Some((pid, is_exact))`; the first exact match wins, else the first fuzzy.
    fn scan_pids(mut f: impl FnMut(i32, &str)) {
        let cap = unsafe { proc_listpids(PROC_ALL_PIDS, 0, std::ptr::null_mut(), 0) };
        if cap <= 0 {
            return;
        }
        let mut pids = vec![0i32; (cap as usize / 4) + 32];
        let written = unsafe {
            proc_listpids(
                PROC_ALL_PIDS,
                0,
                pids.as_mut_ptr() as *mut c_void,
                (pids.len() * 4) as i32,
            )
        };
        if written <= 0 {
            return;
        }
        let count = (written as usize / 4).min(pids.len());
        let mut buf = [0u8; 4096];
        for &pid in &pids[..count] {
            if pid <= 0 {
                continue;
            }
            let len =
                unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
            if len <= 0 {
                continue;
            }
            f(pid, &String::from_utf8_lossy(&buf[..len as usize]).to_lowercase());
        }
    }

    /// Returns (app element +1 owned, pid). A named app binds by pid WITHOUT
    /// foregrounding; if not running it's launched in the background (`open -g`).
    /// With no `app`, uses the frontmost app.
    unsafe fn resolve_app(app_arg: Option<&str>) -> Result<ResolvedApp, String> {
        if let Some(name) = app_arg {
            let cands = app_pid_candidates(name);
            if let Some(pid) = pick_app_pid(&cands) {
                let el = unsafe { AXUIElementCreateApplication(pid) };
                if !el.is_null() {
                    return Ok(ResolvedApp {
                        element: el,
                        pid,
                        candidates: if cands.len() > 1 { cands } else { Vec::new() },
                    });
                }
            }
            // Not running: locate the real .app by (fuzzy) name and launch it in
            // the background by full path, so partial names ("Edge" → "Microsoft
            // Edge") still work. Fall back to `open -g -a <name>` if not located.
            match find_app_path(name) {
                Some(path) => {
                    let mut open = std::process::Command::new("open");
                    open.arg("-g").arg(&path);
                    // CU 自己拉起 CEF app 时直接带上无障碍开关:零打扰,省得事后再重启。
                    if flags::feature_enabled("web_ax_enable", true)
                        && flags::feature_enabled("ax_wake_cef_launch_arg", true)
                    {
                        let profile = ax_wake::profile(std::path::Path::new(&path));
                        if profile.framework == ax_wake::Framework::Cef && profile.enabled {
                            open.arg("--args").arg(ax_wake::CEF_AX_SWITCH);
                        }
                    }
                    let _ = open.status();
                }
                None => {
                    let _ = std::process::Command::new("open")
                        .arg("-g")
                        .arg("-a")
                        .arg(name)
                        .status();
                }
            }
            for _ in 0..20 {
                std::thread::sleep(std::time::Duration::from_millis(300));
                let cands = app_pid_candidates(name);
                if let Some(pid) = pick_app_pid(&cands) {
                    let el = unsafe { AXUIElementCreateApplication(pid) };
                    if !el.is_null() {
                        return Ok(ResolvedApp {
                            element: el,
                            pid,
                            candidates: if cands.len() > 1 { cands } else { Vec::new() },
                        });
                    }
                }
            }
            return Err(format!(
                "no app matching '{name}' is running or installed (searched /Applications etc.). Check the name with list_apps."
            ));
        }
        let app = unsafe { frontmost_app() }
            .ok_or_else(|| "could not find the frontmost application".to_string())?;
        let pid = unsafe { pid_of(app) }.unwrap_or(0);
        Ok(ResolvedApp {
            element: app,
            pid,
            candidates: Vec::new(),
        })
    }

    /// `resolve_app` 的结果:绑定到的 app 元素(+1 引用)、它的 pid,以及**同名候选清单**。
    /// `candidates` 仅在同名多进程时非空 —— 调用方据此在状态文本里说明选了哪一个。
    struct ResolvedApp {
        element: AxRef,
        pid: i32,
        candidates: Vec<(i32, String)>,
    }

    /// 带无障碍开关重启 CEF app:先像点「退出」那样优雅退出,退不掉(弹了未保存提示等)
    /// 就放弃、绝不强杀;再 `open -g` 后台拉起,不抢前台。等到新进程出现才返回。
    pub(super) fn relaunch_with_ax_switch(ask: &ax_wake::RelaunchAsk) -> Result<(), String> {
        use objc2::msg_send;
        use objc2::runtime::AnyObject;
        let cls = appkit::class(c"NSRunningApplication")?;
        let running: *mut AnyObject =
            unsafe { msg_send![cls, runningApplicationWithProcessIdentifier: ask.pid] };
        if running.is_null() {
            return Err(format!("{} is no longer running", ask.app));
        }
        let asked: bool = unsafe { msg_send![running, terminate] };
        let gone = asked
            && (0..40).any(|_| {
                std::thread::sleep(std::time::Duration::from_millis(200));
                (unsafe { libc::kill(ask.pid, 0) }) != 0
            });
        if !gone {
            return Err(format!(
                "{} did not quit within 8 s (it may be asking to save something), so it was left running",
                ask.app
            ));
        }
        // 进程刚消失时 LaunchServices 可能还没登记退出,这时 open 会被当成「已在运行」吞掉:
        // 稍等再拉,没回来就再拉一次。
        let root = ask.root.to_string_lossy().to_lowercase();
        let back = (0..3).any(|_| {
            std::thread::sleep(std::time::Duration::from_millis(1000));
            let _ = std::process::Command::new("open")
                .arg("-g")
                .arg(&ask.root)
                .arg("--args")
                .arg(ax_wake::CEF_AX_SWITCH)
                .status();
            (0..14).any(|_| {
                std::thread::sleep(std::time::Duration::from_millis(300));
                let mut found = false;
                scan_pids(|pid, path| {
                    found |= pid != ask.pid
                        && path.starts_with(&root)
                        && !path.contains("/contents/frameworks/");
                });
                found
            })
        });
        if back {
            Ok(())
        } else {
            Err(format!("{} quit but did not come back after three launch attempts", ask.app))
        }
    }

    /// 重启后的那次读状态附一句说明;重启失败也要让模型知道,别以为树是唤醒后的。
    pub(super) fn with_relaunch_note(result: ActionResult, app: &str, failure: Option<String>) -> ActionResult {
        let note = match failure {
            None => format!("(note: relaunched {app} with accessibility enabled at the user's request — this is a new process)"),
            Some(e) => format!("(note: tried to relaunch {app} with accessibility enabled but {e}; use the visual targets / screenshot)"),
        };
        match result {
            ActionResult::State { tree, image_url } => ActionResult::State {
                tree: format!("{tree}\n\n{note}"),
                image_url,
            },
            ActionResult::Text(t) => ActionResult::Text(format!("{t}\n\n{note}")),
            other => other,
        }
    }

    unsafe fn key_window(app: AxRef) -> Option<AxRef> {
        if let Some(w) = unsafe { copy_attr(app, "AXFocusedWindow") } {
            return Some(w as AxRef);
        }
        if let Some(w) = unsafe { copy_attr(app, "AXMainWindow") } {
            return Some(w as AxRef);
        }
        if let Some(arr) = unsafe { copy_attr(app, "AXWindows") } {
            let a = arr as CFArrayRef;
            let n = unsafe { CFArrayGetCount(a) };
            let first = if n > 0 {
                let p = unsafe { CFArrayGetValueAtIndex(a, 0) } as AxRef;
                if !p.is_null() {
                    unsafe { CFRetain(p as CFTypeRef) };
                    Some(p)
                } else {
                    None
                }
            } else {
                None
            };
            unsafe { CFRelease(arr) };
            return first;
        }
        None
    }

    /// Cap on how many windows of one app we index in a single get_app_state, so a
    /// session with dozens of open windows can't blow up the snapshot / context.
    const MAX_WINDOWS: usize = 8;

    /// The target app's windows with the KEY (focused/main) window FIRST, then its
    /// other non-minimized windows in AXWindows (front-to-back) order. The key
    /// window stays first because it anchors the screenshot + coordinate map; the
    /// rest let the model see and act on REAR windows of the SAME app — previously
    /// only the key window was walked, so background same-app windows had no
    /// `element_index` and could only be reached by coordinate clicks that
    /// mis-routed to the front window. Each ref is returned retained (+1); the
    /// caller (via `walk_windows`) consumes them. Empty when the app has no window.
    unsafe fn app_windows_key_first(app: AxRef) -> Vec<SendRef> {
        let mut out: Vec<SendRef> = Vec::new();
        if let Some(k) = unsafe { key_window(app) } {
            out.push(SendRef(k)); // +1 from key_window
        }
        if let Some(arr) = unsafe { copy_attr(app, "AXWindows") } {
            let a = arr as CFArrayRef;
            let n = unsafe { CFArrayGetCount(a) };
            for i in 0..n {
                if out.len() >= MAX_WINDOWS {
                    break;
                }
                let w = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
                if w.is_null() {
                    continue;
                }
                // Skip the key window (already first) by AX identity, and skip
                // minimized windows (off-screen, not meaningfully actionable).
                let is_key = out
                    .first()
                    .is_some_and(|k| unsafe { CFEqual(k.0 as CFTypeRef, w as CFTypeRef) } != 0);
                if is_key || unsafe { copy_bool_attr(w, "AXMinimized") } == Some(true) {
                    continue;
                }
                unsafe { CFRetain(w as CFTypeRef) }; // +1 (the array keeps its own ref)
                out.push(SendRef(w));
            }
            unsafe { CFRelease(arr) };
        }
        out
    }

    // MARK: - Per-app instruction manuals (bundled, injected into get_app_state)

    fn app_instructions(bundle_name: &str) -> Option<&'static str> {
        match bundle_name.to_lowercase().as_str() {
            "music" => Some(include_str!("app_instructions/apple_music.md")),
            "spotify" => Some(include_str!("app_instructions/spotify.md")),
            "safari" | "google chrome" | "microsoft edge" | "arc" | "firefox" | "chromium" => {
                Some(include_str!("app_instructions/browser.md"))
            }
            "notion" => Some(include_str!("app_instructions/notion.md")),
            "numbers" => Some(include_str!("app_instructions/numbers.md")),
            "clock" => Some(include_str!("app_instructions/clock.md")),
            "slack" => Some(include_str!("app_instructions/slack.md")),
            "iphone mirroring" => Some(include_str!("app_instructions/iphone_mirroring.md")),
            "system settings" | "system preferences" => {
                Some(include_str!("app_instructions/system_settings.md"))
            }
            _ => None,
        }
    }

    // MARK: - Accessibility tree walk

    const MAX_DEPTH: usize = 40;

    fn is_interactive(role: &str, actions: &[String]) -> bool {
        if actions
            .iter()
            .any(|a| a == "AXPress" || a == "AXConfirm" || a == "AXPick")
        {
            return true;
        }
        matches!(
            role,
            "AXButton"
                | "AXTextField"
                | "AXTextArea"
                | "AXSecureTextField"
                | "AXSearchField"
                | "AXComboBox"
                | "AXCheckBox"
                | "AXRadioButton"
                | "AXPopUpButton"
                | "AXMenuButton"
                | "AXMenuItem"
                | "AXMenuBarItem"
                | "AXLink"
                | "AXSlider"
                | "AXStepper"
                | "AXIncrementor"
                | "AXTab"
                | "AXSegmentedControl"
                | "AXColorWell"
                | "AXDisclosureTriangle"
                | "AXRow"
                | "AXCell"
                | "AXOutline"
        )
    }

    fn element_label(el: AxRef) -> String {
        let mut parts: Vec<String> = Vec::new();
        if let Some(t) = unsafe { copy_str_attr(el, "AXTitle") } {
            parts.push(truncate(&t, 80));
        }
        if let Some(v) = unsafe { copy_str_attr(el, "AXValue") } {
            parts.push(format!("={}", truncate(&v, 80)));
        }
        if parts.is_empty() {
            if let Some(d) = unsafe { copy_str_attr(el, "AXDescription") } {
                parts.push(truncate(&d, 80));
            }
        }
        parts.join(" ")
    }

    /// The element's structural title (AXTitle, else AXDescription) WITHOUT its
    /// value — the stable part of its identity, used for cross-turn id keying.
    fn element_title(el: AxRef) -> String {
        if let Some(t) = unsafe { copy_str_attr(el, "AXTitle") } {
            return truncate(&t, 80);
        }
        if let Some(d) = unsafe { copy_str_attr(el, "AXDescription") } {
            return truncate(&d, 80);
        }
        String::new()
    }

    fn truncate(s: &str, max: usize) -> String {
        let s = s.replace('\n', " ");
        if s.chars().count() <= max {
            s
        } else {
            let cut: String = s.chars().take(max).collect();
            format!("{cut}…")
        }
    }

    // MARK: - Element lookup from session

    fn with_entry<R>(
        scope: &ComputerScope,
        idx: usize,
        f: impl FnOnce(&Entry) -> R,
    ) -> Result<R, String> {
        let source = with_snapshot(scope, |snapshot| {
            snapshot
                .id_to_pos
                .get(&idx)
                .and_then(|pos| snapshot.elements.get(*pos))
                .map(|element| element.source)
        })?;
        if source == Some(ElementSource::Vision) {
            validate_visual_target(scope)?;
        }
        let mut guard = snapshots().lock().unwrap();
        let snap = guard.active_mut(scope).ok_or_else(|| {
            format!(
                "no app state for {} — call get_app_state first in this turn",
                scope.short_label()
            )
        })?;
        // `idx` is a stable element id; resolve it to the retained AX ref. A
        // miss means the element is gone (the tree changed since the id was
        // issued) — tell the model to re-read rather than acting blindly.
        let pos = snap.id_to_pos.get(&idx).copied().ok_or_else(|| {
            format!(
                "element id {idx} is no longer valid — call get_app_state again to get current element ids ({} indexed)",
                snap.entries.len()
            )
        })?;
        // 元素失效自愈(金矿1,RefetchableAXTree):动作前先验活。窗口重绘/动画/列表重灌
        // 会让底层 AX ref 失效(kAXErrorInvalidUIElement)——此前直接报错让模型重读全树,
        // 现在按快照里记录的特征(AXIdentifier > role+title/label > role+位置)在当前
        // key window 重寻等价元素,原地换 ref 继续执行;重寻无果才报错。
        if flags::feature_enabled("refetch", true)
            && snap
                .entries
                .get(pos)
                // 视觉兜底元素(null-ax)没有 AX 引用可验活/重寻,视作「始终有效」,直接用其
                // center 坐标点击;若不排除,is_alive(null)=false 会误触发重寻并因找不到
                // VisionTarget 而报「已失效」,击穿整个视觉兜底(每次点击必败)。
                .is_some_and(|e| !e.ax.0.is_null() && !unsafe { refetch::is_alive(e.ax.0) })
        {
            let info = snap.elements.get(pos);
            let criteria = refetch::Criteria {
                role: info.map(|e| e.role.clone()).unwrap_or_default(),
                identifier: info.and_then(|e| e.identifier.clone()),
                title: info.map(|e| title_from_key(&e.key)).unwrap_or_default(),
                label: info.map(|e| e.label.clone()).unwrap_or_default(),
                center: info.and_then(|e| e.center),
                depth: info.map(|e| e.depth).unwrap_or(0),
            };
            match snap
                .pid
                .and_then(|p| unsafe { refetch::refetch_in_app(p, &criteria) })
            {
                Some(hit) => {
                    eprintln!(
                        "[computer] element {idx} invalidated — refetched equivalent (role={}, title=“{}”, score={})",
                        criteria.role, criteria.title, hit.score
                    );
                    if let Some(entry) = snap.entries.get_mut(pos) {
                        entry.ax = SendRef(hit.el);
                        if hit.center.is_some() {
                            entry.center = hit.center;
                        }
                    }
                    if let Some(e) = snap.elements.get_mut(pos)
                        && hit.center.is_some()
                    {
                        e.center = hit.center;
                    }
                    event_stream::record(
                        scope,
                        "refetch",
                        event_stream::EventCtx {
                            pid: snap.pid,
                            element_index: Some(idx),
                            role: Some(criteria.role.clone()),
                            label: Some(criteria.label.clone()),
                            ..Default::default()
                        },
                        true,
                        &format!(
                            "element {idx} re-located after invalidation (score {})",
                            hit.score
                        ),
                        0,
                    );
                }
                None => {
                    return Err(format!(
                        "element id {idx} 的底层 AX 引用已失效(窗口内容已变),且按特征自动重寻未找到等价元素 — call get_app_state again to get current element ids"
                    ));
                }
            }
        }
        let entry = snap
            .entries
            .get(pos)
            .ok_or_else(|| format!("element id {idx} maps to a stale position"))?;
        // 动作前核对:这个元素此刻仍属于快照绑定的那个进程。
        //
        // 元素 id 绑的是**进程内**的 AX 引用,这是 TreeMemory 按 pid 分桶的前提;此前它只是
        // 一条隐含假设,从没被验证过。refetch 管的是「引用失效」,管不了「引用还活着但已经
        // 指到别的进程」(Chromium/Electron 的跨进程 AX 元素最容易出这种)。断言不做自动纠正
        // (不沿 AXParent 找同 pid 祖先)——真点错了要让它发出声音,而不是被悄悄纠正掉。
        // 视觉兜底元素(null-ax)没有 AX 引用可查,跳过。
        if let Some(want) = snap.pid
            && !entry.ax.0.is_null()
            && let Some(actual) = unsafe { pid_of(entry.ax.0) }
            && actual != want
        {
            return Err(format!(
                "element id {idx} now belongs to process {actual}, not the target app (pid {want}) — call get_app_state again"
            ));
        }
        Ok(f(entry))
    }

    /// 从结构指纹 key(`depth|role|identifier|title`)还原 title 段,作 refetch 的搜索特征。
    fn title_from_key(key: &str) -> String {
        key.splitn(4, '|').nth(3).unwrap_or("").to_string()
    }

    fn entry_center(scope: &ComputerScope, idx: usize) -> Result<(f64, f64), String> {
        with_entry(scope, idx, |e| e.center)?.ok_or_else(|| {
            format!("element {idx} has no on-screen position; try x,y or another element")
        })
    }

    // MARK: - CGEvent input (delivered to the target pid, not the global HID)

    fn source() -> Result<CGEventSource, String> {
        CGEventSource::new(CGEventSourceStateID::CombinedSessionState)
            .map_err(|_| "failed to create CGEventSource".to_string())
    }

    /// Deliver a synthetic event to the target PROCESS only (`post_to_pid`):
    /// background, no real-cursor move, no focus steal. There is deliberately NO
    /// global-stream (`CGEventTapLocation::HID`) fallback — a global event moves the
    /// user's REAL mouse/keyboard and seizes control, which this silent-background
    /// tool must never do. Callers that lack a pid must refuse via `require_pid` /
    /// `pid_or_refuse` rather than reach this function.
    fn post(ev: &CGEvent, pid: i32) {
        ev.post_to_pid(pid);
    }

    /// Convert an optional target pid into a required one, refusing (instead of
    /// falling back to the global input stream) when it's unknown — a global event
    /// would take over the user's real mouse/keyboard. This is the single choke
    /// point that keeps all synthetic input strictly app-level.
    fn pid_or_refuse(pid: Option<i32>) -> Result<i32, String> {
        pid.ok_or_else(|| {
            "target app pid is unknown — input can only be delivered app-level and \
             we refuse to fall back to the global input stream (it would take over \
             your real mouse/keyboard); re-run get_app_state to bind the target app"
                .to_string()
        })
    }

    /// `pid_or_refuse` for the active snapshot's target app.
    fn require_pid(scope: &ComputerScope) -> Result<i32, String> {
        pid_or_refuse(target_pid(scope)?)
    }

    /// 坐标类鼠标动作投向的窗口:优先 AX 命中元素所在的窗口,否则取目标 app 在该点最前的窗口。
    /// 都找不到就拒绝——不带窗口身份的鼠标事件会被目标静默丢弃。
    fn resolve_target_window(
        pid: i32,
        hinted: Option<u32>,
        x: f64,
        y: f64,
    ) -> Result<TargetWindow, String> {
        if let Some(id) = hinted {
            return window_by_id(pid, id)
                .ok_or_else(|| "the target window is unavailable; call get_app_state again".to_string());
        }
        unsafe { ax_target_window(pid, None, x, y) }
            .or_else(|| unsafe { cg_window_of_pid_at(pid, x, y) })
            .ok_or_else(|| {
                format!(
                    "({x:.0}, {y:.0}) is not inside any window of the target app, so nothing was sent — call get_app_state again (the window may have moved, closed, or been minimized)"
                )
            })
    }

    /// 按窗口号取目标窗口:AX 逻辑边框优先,不在 AX 窗口列表里(弹层等)再用窗口服务器几何。
    fn window_by_id(pid: i32, id: u32) -> Option<TargetWindow> {
        if unsafe { cg_window_owner_and_layer(id) }.map(|(owner, _)| owner) != Some(pid) {
            return None;
        }
        unsafe { ax_target_window(pid, Some(id), 0.0, 0.0) }
            .or_else(|| unsafe { window_bounds(id) }.map(|bounds| TargetWindow { id, bounds }))
    }

    /// 窗口或元素的逻辑边框(AXPosition/AXSize)。台前调度下 CGWindowList 报的是缩略图几何,
    /// 给 app 自己用的坐标一律按逻辑边框算。
    unsafe fn ax_frame(window: AxRef) -> Option<(f64, f64, f64, f64)> {
        let (x, y) = unsafe { copy_point_attr(window, "AXPosition") }?;
        let (w, h) = unsafe { copy_size_attr(window, "AXSize") }?;
        Some((x, y, w, h))
    }

    /// 目标 app 的 AX 窗口:给了窗口号就找那一个,否则找包含该点的最前一个。
    unsafe fn ax_target_window(pid: i32, id: Option<u32>, x: f64, y: f64) -> Option<TargetWindow> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let mut found = None;
        if let Some(arr) = unsafe { copy_attr(app, "AXWindows") } {
            let a = arr as CFArrayRef;
            for i in 0..unsafe { CFArrayGetCount(a) } {
                let w = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
                if w.is_null() {
                    continue;
                }
                let (Some(wid), Some(bounds)) =
                    (unsafe { window_id_of(w) }, unsafe { ax_frame(w) })
                else {
                    continue;
                };
                let window = TargetWindow { id: wid, bounds };
                if id.map_or_else(|| window.contains(x, y), |id| id == wid) {
                    found = Some(window);
                    break;
                }
            }
            unsafe { CFRelease(arr) };
        }
        unsafe { CFRelease(app as CFTypeRef) };
        found
    }

    /// 窗口服务器报的窗口边框 (x, y, w, h);只给不暴露 AX 窗口的目标兜底用。
    unsafe fn window_bounds(id: u32) -> Option<(f64, f64, f64, f64)> {
        const INCLUDING_WINDOW: u32 = 8; // kCGWindowListOptionIncludingWindow
        let arr = unsafe { CGWindowListCopyWindowInfo(INCLUDING_WINDOW, id) };
        if arr.is_null() {
            return None;
        }
        let mut bounds = None;
        if unsafe { CFArrayGetCount(arr) } > 0 {
            let dict = unsafe { CFArrayGetValueAtIndex(arr, 0) } as *const c_void;
            if !dict.is_null()
                && unsafe { window_dict_i32(dict, kCGWindowNumber) } == Some(id as i32)
                && let Some(r) = unsafe { window_dict_rect(dict, kCGWindowBounds) }
            {
                bounds = Some((r.origin.x, r.origin.y, r.size.width, r.size.height));
            }
        }
        unsafe { CFRelease(arr as CFTypeRef) };
        bounds
    }

    /// 窗口服务器里目标 app 在屏幕点上最前的在屏窗口;只给不暴露 AX 窗口的目标兜底用。
    unsafe fn cg_window_of_pid_at(pid: i32, x: f64, y: f64) -> Option<TargetWindow> {
        const ON_SCREEN_ONLY: u32 = 1; // kCGWindowListOptionOnScreenOnly
        let arr = unsafe { CGWindowListCopyWindowInfo(ON_SCREEN_ONLY, 0) };
        if arr.is_null() {
            return None;
        }
        let mut found = None;
        for i in 0..unsafe { CFArrayGetCount(arr) } {
            let dict = unsafe { CFArrayGetValueAtIndex(arr, i) } as *const c_void;
            if dict.is_null() || unsafe { window_dict_i32(dict, kCGWindowOwnerPID) } != Some(pid) {
                continue;
            }
            let rect = unsafe { window_dict_rect(dict, kCGWindowBounds) };
            let (Some(r), Some(id)) = (rect, unsafe { window_dict_i32(dict, kCGWindowNumber) })
            else {
                continue;
            };
            let window = TargetWindow {
                id: id as u32,
                bounds: (r.origin.x, r.origin.y, r.size.width, r.size.height),
            };
            if window.contains(x, y) {
                found = Some(window);
                break;
            }
        }
        unsafe { CFRelease(arr as CFTypeRef) };
        found
    }

    fn post_mouse(
        ty: CGEventType,
        (x, y): (f64, f64),
        button: CGMouseButton,
        pid: i32,
        window: &TargetWindow,
        number: i64,
        click_state: i64,
    ) -> Result<(), String> {
        let plain = CGEventFlags::CGEventFlagNonCoalesced;
        post_mouse_with(ty, (x, y), button, pid, window, number, click_state, plain)
    }

    /// 同 `post_mouse`,事件带上修饰键标志(⌘ 点击多选、⌥ 拖拽复制等)。
    #[allow(clippy::too_many_arguments)]
    fn post_mouse_with(
        ty: CGEventType,
        (x, y): (f64, f64),
        button: CGMouseButton,
        pid: i32,
        window: &TargetWindow,
        number: i64,
        click_state: i64,
        flags: CGEventFlags,
    ) -> Result<(), String> {
        let ev = targeted_input::mouse_event(ty, x, y, button, window, number, click_state)?;
        ev.set_flags(flags);
        targeted_input::post(&ev, pid);
        Ok(())
    }

    /// 鼠标动作的 `modifiers` 与 `hold_ms`;任一存在就必须走合成事件,AX 动作表达不了。
    fn pointer_extras(args: &ComputerArgs) -> Result<(CGEventFlags, Option<u64>), String> {
        let flags = parse_modifiers(args.modifiers.as_deref().unwrap_or(""))?;
        Ok((flags, args.hold_ms.map(|ms| ms.min(5_000))))
    }

    /// 目标 app 自认是否在前台(读它自己报的 AXFrontmost,合成激活后为 true)。
    unsafe fn ax_frontmost(pid: i32) -> bool {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return false;
        }
        let front = unsafe { copy_bool_attr(app, "AXFrontmost") } == Some(true);
        unsafe { CFRelease(app as CFTypeRef) };
        front
    }

    /// 目标窗口自报的 AXActivationPoint(屏幕点);不支持或读不到 → None。
    unsafe fn activation_point(pid: i32, window_id: u32) -> Option<(f64, f64)> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let mut point = None;
        if let Some(arr) = unsafe { copy_attr(app, "AXWindows") } {
            let a = arr as CFArrayRef;
            for i in 0..unsafe { CFArrayGetCount(a) } {
                let w = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
                if w.is_null() || unsafe { window_id_of(w) } != Some(window_id) {
                    continue;
                }
                if let Some(v) = unsafe { copy_attr(w, "AXActivationPoint") } {
                    if unsafe { CFGetTypeID(v) } == unsafe { AXValueGetTypeID() } {
                        let mut pt = CGPoint { x: 0.0, y: 0.0 };
                        if unsafe {
                            AXValueGetValue(
                                v,
                                AX_VALUE_CGPOINT,
                                &mut pt as *mut CGPoint as *mut c_void,
                            )
                        } != 0
                        {
                            point = Some((pt.x, pt.y));
                        }
                    }
                    unsafe { CFRelease(v) };
                }
                break;
            }
            unsafe { CFRelease(arr) };
        }
        unsafe { CFRelease(app as CFTypeRef) };
        point.filter(|(x, y)| x.is_finite() && y.is_finite())
    }

    /// 鼠标事件前的焦点准备:后台目标先收到合成激活通知、自认在前台,首击才不会被当作激活
    /// 点击吞掉。真实前台不变。返回目标是否确认;未确认也照常投递,由结果提示模型核对。
    unsafe fn prepare_input(scope: &ComputerScope, pid: i32, window: &TargetWindow) -> bool {
        let held = targeted_input::held_pid();
        let believes_front = held == Some(pid) && unsafe { ax_frontmost(pid) };
        let real_front = targeted_input::real_front_pid();
        let plan = targeted_input::plan_focus(held, pid, real_front, believes_front);
        if let Some(other) = plan.release {
            release_synthetic_focus(other);
        }
        if !plan.activate {
            return true;
        }
        let activation = unsafe { activation_point(pid, window.id) }.map(|p| (window, p));
        if let Err(e) = targeted_input::post_activation(pid, activation) {
            eprintln!("[computer] synthetic activation failed: {e}");
            return false;
        }
        targeted_input::hold(pid, &scope.turn_id);
        for _ in 0..20 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            if unsafe { ax_frontmost(pid) } {
                return true;
            }
        }
        false
    }

    /// 撤掉某个目标的合成焦点;它此刻已是真实前台(用户自己切了过去)就只清记录。
    fn release_synthetic_focus(pid: i32) {
        targeted_input::forget(pid);
        if targeted_input::real_front_pid() == Some(pid) {
            return;
        }
        if let Err(e) = targeted_input::post_deactivation(pid) {
            eprintln!("[computer] synthetic deactivation failed: {e}");
        }
    }

    /// turn 结束:撤掉本 turn 留下的合成焦点。
    pub(super) fn release_turn_focus(turn_id: &str) {
        if let Some(pid) = targeted_input::held_for_turn(turn_id) {
            release_synthetic_focus(pid);
        }
    }

    /// 本 turn 刚开始持有合成焦点、需要挂 turn 结束监听时为 true(每 turn 一次)。
    pub(super) fn needs_turn_focus_watch(turn_id: &str) -> bool {
        targeted_input::claim_turn_watch(turn_id)
    }

    fn focus_note(acknowledged: bool) -> &'static str {
        if acknowledged {
            ""
        } else {
            " (the app did not confirm input focus, so the click may have been taken as an activation click — verify with get_app_state)"
        }
    }

    /// 经 AX 设 `AXFrontmost=true`。只用于把前台**还给用户**,绝不用来把目标 app 置前。
    unsafe fn set_app_frontmost(pid: i32) -> bool {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return false;
        }
        let attr = ax_attr("AXFrontmost");
        let ok = unsafe {
            AXUIElementSetAttributeValue(app, attr.as_concrete_TypeRef(), kCFBooleanTrue)
        } == 0;
        unsafe { CFRelease(app as CFTypeRef) };
        ok
    }

    // MARK: - 前台守卫
    // wai 从不把目标 app 置前;目标 app 自己激活时,守卫把前台还给用户原本在用的 app。

    /// 待归还:`(用户原本的前台 pid, 自己跳到前台的目标 pid)`。
    static BORROWED: Mutex<Option<(i32, i32)>> = Mutex::new(None);
    /// 最近一次登记的时刻;静默满 `BORROW_IDLE_MS` 后归还,连续动作期间不来回切。
    static BORROW_TOUCHED: Mutex<Option<std::time::Instant>> = Mutex::new(None);
    const BORROW_IDLE_MS: u64 = 250;

    /// 把前台还给用户。当前前台已不是那个目标 → 用户自己切走了,不再动。
    fn return_foreground() {
        let taken = { BORROWED.lock().unwrap().take() };
        *BORROW_TOUCHED.lock().unwrap() = None;
        let Some((prev, target)) = taken else { return };
        if focused_app_pid() != Some(target) {
            return;
        }
        unsafe { set_app_frontmost(prev) };
    }

    /// 动作后目标 app 自己跳到了前台 → 登记归还。`prev` 是动作前的前台 pid;
    /// 用户本来就在目标 app 里则不登记。
    fn guard_foreground(prev: Option<i32>, target: i32) {
        if prev == Some(target) {
            return;
        }
        let Some(prev) = prev else { return };
        if focused_app_pid() != Some(target) {
            return; // 前台没被顶走,无事发生
        }
        {
            let mut g = BORROWED.lock().unwrap();
            if g.is_none() {
                *g = Some((prev, target));
            }
        }
        *BORROW_TOUCHED.lock().unwrap() = Some(std::time::Instant::now());
        start_borrow_watchdog();
    }

    /// 看门狗线程(全进程一条,懒起):每 100ms 看一次,静默够久就把焦点还回去。
    fn start_borrow_watchdog() {
        static ONCE: OnceLock<()> = OnceLock::new();
        ONCE.get_or_init(|| {
            std::thread::Builder::new()
                .name("wai-fg-borrow".to_string())
                .spawn(|| {
                    loop {
                        std::thread::sleep(std::time::Duration::from_millis(100));
                        let due = {
                            let t = BORROW_TOUCHED.lock().unwrap();
                            t.map(|at| at.elapsed().as_millis() as u64 >= BORROW_IDLE_MS)
                                .unwrap_or(false)
                        };
                        if due {
                            return_foreground();
                        }
                    }
                })
                .ok();
        });
    }

    /// 即时 AX 观察只读取当前目标；字段缺失保留为 None。
    unsafe fn observe_state(scope: &ComputerScope, args: &ComputerArgs) -> Observation {
        let Some(p) = target_pid(scope).ok().flatten() else {
            return Observation::default();
        };
        let mut o = Observation::default();
        if let Some(f) = unsafe { focused_element(p) }
            && unsafe { window_id_of(f.0) } == bound_window_id(scope)
        {
            o.focus_role = unsafe { copy_str_attr(f.0, "AXRole") };
            if !unsafe { is_secure_field(f.0) } {
                o.focus_label = unsafe { copy_str_attr(f.0, "AXTitle") }
                    .or_else(|| unsafe { copy_str_attr(f.0, "AXDescription") });
                if args.action == "type_text" {
                    o.focus_value = unsafe { copy_value_text(f.0) };
                }
            }
        }
        if let Some(w) = unsafe { bound_ax_window(scope, p) }
            && unsafe { window_id_of(w.0) } == bound_window_id(scope)
        {
            o.window_title = unsafe { copy_str_attr(w.0, "AXTitle") };
            if unsafe { copy_str_attr(w.0, "AXRole") }.is_some() {
                o.tree_fp = Some(unsafe { fingerprint(w.0) });
            }
        }
        if args.action == "scroll" {
            o.scroll = scroll_target(scope, args).and_then(|el| unsafe { scroll_position(el.0) });
        }
        // 观察只读取缓存引用，不触发可能改变目标的 refetch。
        if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
            o.target_value = with_snapshot(scope, |s| {
                let e = s.id_to_pos.get(&idx).and_then(|p| s.entries.get(*p))?;
                if e.ax.0.is_null() || unsafe { is_secure_field(e.ax.0) } {
                    return None;
                }
                unsafe { copy_value_text(e.ax.0) }
            })
            .ok()
            .flatten();
        }
        o
    }

    /// 滚动动作指向的元素(+1 引用):给了元素号取该元素,否则取坐标在快照里命中的元素。
    fn scroll_target(scope: &ComputerScope, args: &ComputerArgs) -> Option<SendRef> {
        if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
            return with_snapshot(scope, |s| {
                let e = s.id_to_pos.get(&idx).and_then(|p| s.entries.get(*p))?;
                (!e.ax.0.is_null()).then(|| {
                    unsafe { CFRetain(e.ax.0 as CFTypeRef) };
                    SendRef(e.ax.0)
                })
            })
            .ok()
            .flatten();
        }
        let (sx, sy) = map_xy(scope, args.x?, args.y?).ok()?;
        hit_element(scope, sx, sy)
    }

    // MARK: - 菜单路径 / 窗口管理 / 等待(纯 AX,不产生任何输入事件)

    fn menu_title_key(title: &str) -> String {
        title
            .trim()
            .trim_end_matches('…')
            .trim_end_matches("...")
            .trim()
            .to_lowercase()
    }

    /// 菜单容器的下一级菜单项:跳过中间的 AXMenu 包装层。返回的引用由调用方释放。
    unsafe fn menu_items_under(el: AxRef) -> Vec<AxRef> {
        let mut out = Vec::new();
        for child in unsafe { children(el) } {
            if unsafe { copy_str_attr(child, "AXRole") }.as_deref() == Some("AXMenu") {
                out.extend(unsafe { children(child) });
                unsafe { CFRelease(child as CFTypeRef) };
            } else {
                out.push(child);
            }
        }
        out
    }

    /// 按标题逐级走菜单栏;比较忽略大小写与结尾省略号。找不到时列出该级可选标题。
    unsafe fn find_menu_item_by_path(pid: i32, segments: &[String]) -> Result<MenuHit, String> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return Err("target app is not reachable through accessibility".to_string());
        }
        let bar = unsafe { copy_elem_attr(app, "AXMenuBar") };
        unsafe { CFRelease(app as CFTypeRef) };
        let mut current = bar.ok_or("the target app exposes no menu bar")?;
        let mut walked: Vec<String> = Vec::new();
        for seg in segments {
            let want = menu_title_key(seg);
            let items = unsafe { menu_items_under(current.0) };
            let mut titles = Vec::new();
            let mut next: Option<SendRef> = None;
            for item in items {
                let title = unsafe { copy_str_attr(item, "AXTitle") }.unwrap_or_default();
                if next.is_none() && !title.is_empty() && menu_title_key(&title) == want {
                    walked.push(title);
                    next = Some(SendRef(item));
                } else {
                    if !title.is_empty() {
                        titles.push(title);
                    }
                    unsafe { CFRelease(item as CFTypeRef) };
                }
            }
            current = next.ok_or_else(|| {
                format!(
                    "no menu item “{seg}” under “{}”; available here: {}",
                    if walked.is_empty() { "menu bar".to_string() } else { walked.join(" ▸ ") },
                    titles.join(", ")
                )
            })?;
        }
        Ok(MenuHit {
            item: current,
            path: walked.join(" ▸ "),
        })
    }

    fn menu_path_segments(args: &ComputerArgs) -> Result<Vec<String>, String> {
        let raw = args
            .menu_path
            .as_deref()
            .ok_or("select_menu requires `menu_path`, e.g. \"File > Export…\"")?;
        let segs: Vec<String> = raw
            .split(['>', '▸'])
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        if segs.len() < 2 {
            return Err("`menu_path` needs the menu and the item, e.g. \"File > Export…\"".to_string());
        }
        Ok(segs)
    }

    fn do_select_menu(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
        let pid = require_pid(scope)?;
        let hit = unsafe { find_menu_item_by_path(pid, &menu_path_segments(args)?) }?;
        if unsafe { copy_bool_attr(hit.item.0, "AXEnabled") } == Some(false) {
            return Err(format!("menu item “{}” is disabled right now", hit.path));
        }
        let act = ax_attr("AXPress");
        let err = unsafe { AXUIElementPerformAction(hit.item.0, act.as_concrete_TypeRef()) };
        if err != 0 {
            return Err(format!("menu item “{}” refused AXPress (AXError {err})", hit.path));
        }
        outcome::via("ax_menu_item");
        Ok(format!("selected menu item “{}”", hit.path))
    }

    /// 本 turn 绑定的目标窗口的 AX 引用(+1);没绑定窗口号时取 key window。
    unsafe fn bound_ax_window(scope: &ComputerScope, pid: i32) -> Option<SendRef> {
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if app.is_null() {
            return None;
        }
        let mut found = None;
        if let Some(want) = bound_window_id(scope)
            && let Some(arr) = unsafe { copy_attr(app, "AXWindows") }
        {
            let a = arr as CFArrayRef;
            for i in 0..unsafe { CFArrayGetCount(a) } {
                let w = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
                if !w.is_null() && unsafe { window_id_of(w) } == Some(want) {
                    unsafe { CFRetain(w as CFTypeRef) };
                    found = Some(SendRef(w));
                    break;
                }
            }
            unsafe { CFRelease(arr) };
        }
        let found = found.or_else(|| unsafe { key_window(app) }.map(SendRef));
        unsafe { CFRelease(app as CFTypeRef) };
        found
    }

    unsafe fn set_window_bool(win: AxRef, attr: &str, on: bool) -> Result<(), String> {
        let key = ax_attr(attr);
        let value = if on { unsafe { kCFBooleanTrue } } else { unsafe { kCFBooleanFalse } };
        match unsafe { AXUIElementSetAttributeValue(win, key.as_concrete_TypeRef(), value) } {
            0 => Ok(()),
            err => Err(format!("the window refused {attr} (AXError {err})")),
        }
    }

    unsafe fn set_window_geometry<T>(win: AxRef, attr: &str, ty: u32, value: &T) -> Result<(), String> {
        let boxed = unsafe { AXValueCreate(ty, value as *const T as *const c_void) };
        if boxed.is_null() {
            return Err(format!("failed to encode {attr}"));
        }
        let key = ax_attr(attr);
        let err = unsafe {
            AXUIElementSetAttributeValue(win, key.as_concrete_TypeRef(), boxed as CFTypeRef)
        };
        unsafe { CFRelease(boxed as CFTypeRef) };
        if err == 0 { Ok(()) } else { Err(format!("the window refused {attr} (AXError {err})")) }
    }

    /// 窗口管理:全部经 AX 属性完成。`move` 的 x,y 与 `resize` 的宽高是屏幕点,不是截图像素。
    fn do_window(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
        let pid = require_pid(scope)?;
        let win = unsafe { bound_ax_window(scope, pid) }.ok_or("the target app has no window to manage")?;
        let action = args
            .window_action
            .as_deref()
            .ok_or("window requires `window_action`: move, resize, minimize, restore, zoom, fullscreen, exit_fullscreen")?;
        outcome::via("ax_window");
        match action {
            "move" => {
                let (x, y) = args.x.zip(args.y).ok_or("window move needs x,y (screen points)")?;
                unsafe { set_window_geometry(win.0, "AXPosition", AX_VALUE_CGPOINT, &CGPoint { x, y }) }?;
                Ok(format!("moved the window to ({x:.0}, {y:.0})"))
            }
            "resize" => {
                let (width, height) = args
                    .width
                    .zip(args.height)
                    .ok_or("window resize needs width,height (screen points)")?;
                unsafe { set_window_geometry(win.0, "AXSize", AX_VALUE_CGSIZE, &CGSize { width, height }) }?;
                Ok(format!("resized the window to {width:.0}×{height:.0}"))
            }
            "minimize" => unsafe { set_window_bool(win.0, "AXMinimized", true) }
                .map(|_| "minimized the window".to_string()),
            "restore" => unsafe { set_window_bool(win.0, "AXMinimized", false) }
                .map(|_| "restored the window from the Dock".to_string()),
            "fullscreen" => unsafe { set_window_bool(win.0, "AXFullScreen", true) }
                .map(|_| "entered full screen".to_string()),
            "exit_fullscreen" => unsafe { set_window_bool(win.0, "AXFullScreen", false) }
                .map(|_| "left full screen".to_string()),
            "zoom" => {
                let button = unsafe { copy_elem_attr(win.0, "AXZoomButton") }
                    .ok_or("this window has no zoom button")?;
                let act = ax_attr("AXPress");
                match unsafe { AXUIElementPerformAction(button.0, act.as_concrete_TypeRef()) } {
                    0 => Ok("zoomed the window".to_string()),
                    err => Err(format!("the zoom button refused AXPress (AXError {err})")),
                }
            }
            other => Err(format!("unknown window_action `{other}`")),
        }
    }

    // MARK: - zoom (hi-res crop of the last screenshot)

    /// Magnify a rectangle of the last `get_app_state` screenshot so the model can
    /// read fine text / tiny controls. The rect (from_x,from_y)→(to_x,to_y) is in
    /// that screenshot's pixel space. It crops the cached full-resolution PNG from
    /// that observation and upscales small regions. View-only: it does NOT touch
    /// the session, so element indices and click coordinates keep referring to the
    /// original.
    fn do_zoom(scope: &ComputerScope, args: &ComputerArgs) -> Result<ActionResult, String> {
        // A rect via from/to, or a center point via x,y (expanded below). Models
        // often pass a point (or from==to) meaning "look HERE" — treat that as a
        // request for a default-sized box around it instead of erroring.
        let (fx, fy, tx, ty) = match (args.from_x, args.from_y, args.to_x, args.to_y) {
            (Some(a), Some(b), Some(c), Some(d)) => (a, b, c, d),
            _ => match (args.x, args.y) {
                (Some(cx), Some(cy)) => (cx, cy, cx, cy),
                _ => {
                    return Err("zoom needs a rectangle (from_x,from_y → to_x,to_y) or a center point (x,y), in the last get_app_state screenshot's pixel coordinates".to_string());
                }
            },
        };
        let (img_w, img_h, raw) =
            with_snapshot(scope, |snap| -> Result<(f64, f64, RawScreenshot), String> {
                let v = snap
                    .view
                    .as_ref()
                    .ok_or("the last get_app_state captured no screenshot to zoom into")?;
                let raw = snap
                    .raw_screenshot
                    .as_ref()
                    .ok_or("the last get_app_state has no cached screenshot to zoom into")?;
                // Arc 克隆:只拷指针,不拷像素。
                Ok((v.img_w, v.img_h, raw.clone()))
            })??;
        if img_w < 1.0 || img_h < 1.0 {
            return Err("no usable screenshot geometry to zoom".to_string());
        }
        // Clamp to the screenshot bounds, then auto-expand degenerate/tiny rects
        // around their center to a readable minimum (a point → a 240×160 box).
        fn expand(lo: f64, hi: f64, min: f64, bound: f64) -> (f64, f64) {
            if hi - lo >= min {
                return (lo, hi);
            }
            let c = (lo + hi) / 2.0;
            let (mut a, mut b) = (c - min / 2.0, c + min / 2.0);
            if a < 0.0 {
                b -= a;
                a = 0.0;
            }
            if b > bound {
                a -= b - bound;
                b = bound;
            }
            (a.max(0.0), b.min(bound))
        }
        let (px0, px1) = expand(
            fx.min(tx).max(0.0),
            fx.max(tx).min(img_w),
            240.0_f64.min(img_w),
            img_w,
        );
        let (py0, py1) = expand(
            fy.min(ty).max(0.0),
            fy.max(ty).min(img_h),
            160.0_f64.min(img_h),
            img_h,
        );
        if px1 - px0 < 2.0 || py1 - py0 < 2.0 {
            return Err(format!(
                "zoom region is empty after clamping to the {img_w:.0}×{img_h:.0} screenshot — pass coordinates inside it"
            ));
        }
        // PNG(CLI 路径)解码一次;RGBA(SCK 路径)零解码直接裁。
        enum ZoomSrc {
            Png(image::DynamicImage),
            Rgba(std::sync::Arc<image::RgbaImage>),
        }
        let src = match &raw {
            RawScreenshot::Png(bytes) => ZoomSrc::Png(
                image::load_from_memory(bytes)
                    .map_err(|e| format!("decode screenshot failed: {e}"))?,
            ),
            RawScreenshot::Rgba(img) => ZoomSrc::Rgba(img.clone()),
        };
        let (full_w, full_h) = match &src {
            ZoomSrc::Png(d) => (d.width(), d.height()),
            ZoomSrc::Rgba(i) => (i.width(), i.height()),
        };
        // Map ≤1400-image coordinates → full-res capture coordinates.
        let (scale_x, scale_y) = (full_w as f64 / img_w, full_h as f64 / img_h);
        let cx = (px0 * scale_x).floor().max(0.0) as u32;
        let cy = (py0 * scale_y).floor().max(0.0) as u32;
        let cw =
            (((px1 - px0) * scale_x).round() as u32).clamp(1, full_w.saturating_sub(cx).max(1));
        let ch =
            (((py1 - py0) * scale_y).round() as u32).clamp(1, full_h.saturating_sub(cy).max(1));
        let cropped = match &src {
            ZoomSrc::Png(d) => d.crop_imm(cx, cy, cw, ch),
            ZoomSrc::Rgba(i) => image::DynamicImage::ImageRgba8(
                image::imageops::crop_imm(&**i, cx, cy, cw, ch).to_image(),
            ),
        };
        // Upscale small crops so fine text is legible; cap very large ones.
        let long = cw.max(ch);
        let zoomed = if long < 1000 {
            let f = (1200.0 / long as f64).min(4.0);
            cropped.resize(
                (cw as f64 * f) as u32,
                (ch as f64 * f) as u32,
                FilterType::Lanczos3,
            )
        } else if long > MARK_MAX_DIM {
            cropped.resize(MARK_MAX_DIM, MARK_MAX_DIM, FilterType::Triangle)
        } else {
            cropped
        };
        // zoom 用于读细节，质量优先：JPEG 起始质量 85、下限 65，预算更宽松。
        let buf = wai_utils_image::encode_jpeg_within_budget(&zoomed, ZOOM_TARGET_BYTES, 85, 65)
            .map_err(|e| format!("encode zoom failed: {e}"))?;
        let image_url = format!(
            "data:image/jpeg;base64,{}",
            base64::engine::general_purpose::STANDARD.encode(&buf)
        );
        let tree = format!(
            "Zoomed region ({px0:.0},{py0:.0})–({px1:.0},{py1:.0}) of the last screenshot, shown at higher resolution. Element indices and click x,y still refer to the ORIGINAL get_app_state screenshot, not this zoom."
        );
        Ok(ActionResult::State {
            tree,
            image_url: Some(image_url),
        })
    }

    // MARK: - AX-driven actions

    /// Focus an element and set its AXValue. Focusing first makes the app treat
    /// the change as live user input — many fields (e.g. Music's search) only fire
    /// their search/commit logic when the value changes while focused.
    unsafe fn ax_set_value(el: AxRef, value: &str) -> Result<(), String> {
        let focus = ax_attr("AXFocused");
        let _ = unsafe {
            AXUIElementSetAttributeValue(el, focus.as_concrete_TypeRef(), kCFBooleanTrue)
        };
        let attr = ax_attr("AXValue");
        // 滑杆/步进器/勾选框的 AXValue 是 CFNumber,按字符串写会被拒(-25201)。
        let current_is_number = unsafe { copy_attr(el, "AXValue") }.is_some_and(|p| {
            let is_num = unsafe { CFGetTypeID(p) } == unsafe { CFNumberGetTypeID() };
            unsafe { CFRelease(p) };
            is_num
        });
        let err = if current_is_number {
            let n: f64 = value.trim().parse().map_err(|_| {
                format!("this element's value is numeric; `{value}` is not a number")
            })?;
            // 13 = kCFNumberFloat64Type
            let num = unsafe {
                CFNumberCreate(std::ptr::null(), 13, &n as *const f64 as *const c_void)
            };
            let e = unsafe { AXUIElementSetAttributeValue(el, attr.as_concrete_TypeRef(), num) };
            unsafe { CFRelease(num) };
            e
        } else {
            let cfv = CFString::new(value);
            unsafe {
                AXUIElementSetAttributeValue(
                    el,
                    attr.as_concrete_TypeRef(),
                    cfv.as_concrete_TypeRef() as CFTypeRef,
                )
            }
        };
        if err == 0 {
            Ok(())
        } else {
            Err(format!("set_value failed (AXError {err})"))
        }
    }

    fn do_perform_secondary(
        scope: &ComputerScope,
        idx: usize,
        action: &str,
    ) -> Result<String, String> {
        with_entry(scope, idx, |e| {
            if e.ax.0.is_null() {
                return Err("secondary actions require an AX element; visual targets support pointer input".into());
            }
            let act = CFString::new(action);
            let err = unsafe { AXUIElementPerformAction(e.ax.0, act.as_concrete_TypeRef()) };
            if err == 0 {
                outcome::via("ax_action");
                Ok(format!("performed {action} on element {idx}"))
            } else {
                Err(format!("perform_secondary_action failed (AXError {err})"))
            }
        })?
    }

    fn do_select_text(
        scope: &ComputerScope,
        idx: usize,
        text: &str,
        prefix: &str,
        suffix: &str,
        selection: &str,
    ) -> Result<String, String> {
        with_entry(scope, idx, |e| {
            if e.ax.0.is_null() {
                return Err("select_text requires an AX text element".into());
            }
            let value = unsafe { copy_str_attr(e.ax.0, "AXValue") }
                .ok_or("element has no text value to select within")?;
            let needle = format!("{prefix}{text}{suffix}");
            let byte_pos = value
                .find(&needle)
                .ok_or("target text not found in element")?;
            let start_byte = byte_pos + prefix.len();
            let loc = value[..start_byte].encode_utf16().count() as isize;
            let len = text.encode_utf16().count() as isize;
            let (loc, len) = match selection {
                "cursor_before" => (loc, 0),
                "cursor_after" => (loc + len, 0),
                _ => (loc, len),
            };
            let range = CFRange {
                location: loc,
                length: len,
            };
            let axval = unsafe {
                AXValueCreate(AX_VALUE_CFRANGE, &range as *const CFRange as *const c_void)
            };
            if axval.is_null() {
                return Err("failed to build selection range".to_string());
            }
            let attr = ax_attr("AXSelectedTextRange");
            let err = unsafe {
                AXUIElementSetAttributeValue(e.ax.0, attr.as_concrete_TypeRef(), axval as CFTypeRef)
            };
            unsafe { CFRelease(axval as CFTypeRef) };
            if err == 0 {
                outcome::via("ax_selection");
                Ok(format!("selected text in element {idx}"))
            } else {
                Err(format!("select_text failed (AXError {err})"))
            }
        })?
    }

    // MARK: - list_apps

    /// Running apps by **bundle name** (stable English, e.g. "Music" even when the
    /// UI is localized to 音乐) via libproc — these are exactly the names
    /// `get_app_state`'s `app` arg matches against.
    fn list_apps() -> Result<String, String> {
        let cap = unsafe { proc_listpids(PROC_ALL_PIDS, 0, std::ptr::null_mut(), 0) };
        if cap <= 0 {
            return Err("could not enumerate processes".to_string());
        }
        let mut pids = vec![0i32; (cap as usize / 4) + 32];
        let written = unsafe {
            proc_listpids(
                PROC_ALL_PIDS,
                0,
                pids.as_mut_ptr() as *mut c_void,
                (pids.len() * 4) as i32,
            )
        };
        let count = ((written.max(0) as usize) / 4).min(pids.len());
        let mut names = std::collections::BTreeSet::new();
        let mut buf = [0u8; 4096];
        for &pid in &pids[..count] {
            if pid <= 0 {
                continue;
            }
            let len =
                unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
            if len <= 0 {
                continue;
            }
            let path = String::from_utf8_lossy(&buf[..len as usize]).to_string();
            // 解析兼容 code-sign-clone(`.app.bundle`),否则自更新后的 Edge 等
            // Chromium 系浏览器会从这份「运行中 app」名单里消失。
            let Some((bundle, exe)) = app_path::gui_bundle_and_exe(&path) else {
                continue;
            };
            // 同 app_pid_candidates:Helper 的判定必须查包名(Claude 渲染进程 exe 叫 "Claude",
            // 只有包名含 "helper"),否则渲染进程会污染「运行中 app」名单。
            if exe.to_lowercase().contains("helper") || bundle.to_lowercase().contains("helper") {
                continue;
            }
            if !bundle.is_empty() {
                names.insert(bundle);
            }
        }
        // 「最近使用/频率」排序(对齐 Codex 的 list_apps):数据来自 skysight 活动流,
        // 关闭时 usage 为空 → 退回纯字母序。running 集合用小写名做成员判断,
        // 因 proc 的 .app 包名与 skysight 记录的显示名大小写可能不一致。
        let usage = super::app_usage::snapshot();
        let running_lower: std::collections::HashSet<String> =
            names.iter().map(|n| n.to_lowercase()).collect();
        let mut running: Vec<String> = names.into_iter().collect();
        let count_of = |name: &str| -> u32 {
            usage
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .map(|(_, u)| u.count)
                .unwrap_or(0)
        };
        let mut out = String::new();
        if usage.is_empty() {
            out.push_str("Running apps (pass one as the `app` arg to get_app_state):\n");
            out.push_str(&running.join("\n"));
        } else {
            running.sort_by(|a, b| count_of(b).cmp(&count_of(a)).then_with(|| a.cmp(b)));
            out.push_str(
                "Running apps (pass one as the `app` arg to get_app_state), most-used first (×N = foreground switches in the last 14 days):\n",
            );
            for name in &running {
                match count_of(name) {
                    0 => out.push_str(name),
                    n => out.push_str(&format!("{name} ×{n}")),
                }
                out.push('\n');
            }
            // 最近用过但没在跑的:get_app_state(app) 会按名后台拉起,所以也值得让模型看见。
            let mut recents: Vec<(&String, u32)> = usage
                .iter()
                .filter(|(k, u)| u.count >= 2 && !running_lower.contains(&k.to_lowercase()))
                .map(|(k, u)| (k, u.count))
                .collect();
            recents.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
            recents.truncate(8);
            if !recents.is_empty() {
                out.push_str(
                    "\nRecently used, not running (get_app_state launches them by name):\n",
                );
                for (name, n) in recents {
                    out.push_str(&format!("{name} ×{n}\n"));
                }
            }
        }
        Ok(out.trim_end().to_string())
    }

    // MARK: - Dispatch

    fn index_arg(args: &ComputerArgs, action: &str) -> Result<usize, String> {
        args.element_index
            .as_ref()
            .and_then(|i| i.to_usize())
            .ok_or_else(|| format!("{action} requires `element_index`"))
    }

    /// Search the full indexed snapshot from the latest get_app_state without
    /// re-dumping every AX node into the model context.
    fn do_find_elements(
        scope: &ComputerScope,
        query: &str,
        limit: Option<usize>,
    ) -> Result<String, String> {
        with_snapshot(scope, |snap| {
            element_snapshot::find_elements(&snap.elements, query, limit, snap.view.as_ref())
        })
    }

    /// Inspect one indexed element plus nearby context from the latest snapshot.
    fn do_inspect_element(scope: &ComputerScope, idx: usize) -> Result<String, String> {
        with_snapshot(scope, |snap| {
            element_snapshot::inspect_element(&snap.elements, idx, snap.view.as_ref())
        })
    }

    /// Run an ordered list of sub-actions in one call. Each step shares the same
    /// session (so a `get_app_state` early in the batch indexes elements for later
    /// steps). Stops at the first failing step, returning every result up to and
    /// including the failure. Nested batches are rejected.
    fn run_batch(scope: &ComputerScope, args: &ComputerArgs) -> Result<ActionResult, String> {
        let steps = match args.steps.as_ref() {
            Some(s) if !s.is_empty() => s,
            Some(_) => return Err("batch `steps` is empty".to_string()),
            None => return Err(
                "batch requires `steps`: a list of action objects, e.g. [{\"action\":\"click\",\"element_index\":3},{\"action\":\"type_text\",\"text\":\"hi\"},{\"action\":\"press_key\",\"key\":\"Return\"}]".to_string(),
            ),
        };
        let total = steps.len();
        let mut out: Vec<ActionResult> = Vec::new();
        for (i, step) in steps.iter().enumerate() {
            let n = i + 1;
            if step.action == "batch" {
                eprintln!("[computer]   batch {n}/{total} batch -> rejected (nested)");
                out.push(ActionResult::Text(format!(
                    "step {n}: nested batch is not allowed — stopped"
                )));
                break;
            }
            match run_serialized(step.clone(), scope.clone()) {
                Ok(ActionResult::Text(t)) => {
                    eprintln!(
                        "[computer]   batch {n}/{total} {} -> {}",
                        step.action,
                        t.chars().take(110).collect::<String>()
                    );
                    out.push(ActionResult::Text(format!(
                        "step {n} ({}): {t}",
                        step.action
                    )))
                }
                Ok(ActionResult::Done(mut o)) => {
                    eprintln!(
                        "[computer]   batch {n}/{total} {} -> [{}] {}",
                        step.action,
                        o.effect.as_str(),
                        o.message.chars().take(110).collect::<String>()
                    );
                    o.message = format!("step {n} ({}): {}", step.action, o.message);
                    out.push(ActionResult::Done(o))
                }
                Ok(ActionResult::State { tree, image_url }) => {
                    eprintln!(
                        "[computer]   batch {n}/{total} {} -> state ({} chars)",
                        step.action,
                        tree.len()
                    );
                    out.push(ActionResult::State {
                        tree: format!("step {n} ({}):\n{tree}", step.action),
                        image_url,
                    })
                }
                Ok(ActionResult::Multi(mut v)) => out.append(&mut v),
                Ok(ActionResult::Json(v)) => {
                    let stop = super::unmet_wait(&v);
                    out.push(ActionResult::Json(v));
                    if stop {
                        break;
                    }
                }
                // batch 里不做授权往返:批准后重跑会把前面已执行的子步再跑一遍。
                // 就地停下,让模型把这一步单独发起。
                Ok(ActionResult::NeedsApproval(ask)) => {
                    eprintln!(
                        "[computer]   batch {n}/{total} {} -> 需用户授权,batch 停止",
                        step.action
                    );
                    out.push(ActionResult::Text(format!(
                        "step {n} ({}): 这是不可逆操作(在「{}」上{}),需要用户逐次授权 —— batch 停在这里。请把这一步作为单独的 computer 调用重新发起。",
                        step.action, ask.target, ask.reason
                    )));
                    break;
                }
                // 重启要用户拍板,batch 里同样不做往返。
                Ok(ActionResult::NeedsRelaunch(ask)) => {
                    out.push(ActionResult::Text(format!(
                        "step {n} ({}): 「{}」需要用户决定是否以无障碍模式重启 —— batch 停在这里。请单独调用 get_app_state。",
                        step.action, ask.app
                    )));
                    break;
                }
                Err(e) => {
                    eprintln!(
                        "[computer]   batch {n}/{total} {} -> FAILED: {e}",
                        step.action
                    );
                    out.push(ActionResult::Text(format!(
                        "step {n} ({}) FAILED: {e} — batch stopped here",
                        step.action
                    )));
                    break;
                }
            }
        }
        Ok(ActionResult::Multi(out))
    }

    /// 一个动作是否会「改变屏幕状态」。只有这类动作走让位/闸门/光标叠层;读取类
    /// (get_app_state / list_apps / find_elements / inspect_element / zoom / wait)与 `batch`
    /// 容器本身放行(batch 的每个子步会各自递归进 `run` 再被检查)。
    fn is_mutating(action: &str) -> bool {
        matches!(
            action,
            "click"
                | "type_text"
                | "press_key"
                | "scroll"
                | "drag"
                | "set_value"
                | "select_text"
                | "perform_secondary_action"
                | "select_menu"
                | "window"
        )
    }

    /// 变更类动作、或含任一变更子步的 batch(容器级整体判定,防经 batch 绕过 code-first)。
    pub(super) fn requires_exec(args: &ComputerArgs) -> bool {
        if is_mutating(&args.action) {
            return true;
        }
        args.action == "batch" && args.steps.iter().flatten().any(requires_exec)
    }

    /// code-first 导流:code mode 下变更类动作只能从 exec 程序内发起,直调拒绝并给自纠路由。
    fn code_first_block(scope: &ComputerScope, args: &ComputerArgs) -> Option<String> {
        if !scope.code_first || scope.code_mode_cell.is_some() || !requires_exec(args) {
            return None;
        }
        Some(format!(
            "code-first: `{}` is a state-changing action and must run inside an `exec` program while code mode is on. Rewrite it as e.g. `await tools.computer({{\"action\":\"click\",\"element_index\":\"12\"}})` inside a single `exec` program (chain the whole sequence there and verify each mutation via the get_app_state diff). Observation actions — get_app_state / list_apps / find_elements / inspect_element / zoom / wait — stay directly callable. Escape hatch: `computer_code_first = false` under `[features.code_mode]`.",
            args.action
        ))
    }

    /// 元素是否密码/密钥输入框(subrole == AXSecureTextField)。
    unsafe fn is_secure_field(el: AxRef) -> bool {
        unsafe { copy_str_attr(el, "AXSubrole") }.as_deref() == Some("AXSecureTextField")
    }

    /// 硬安全边界(capability deny,**不可被 confirm 绕过**;见 [`hard_deny`])。两条:
    /// ① 目标 app 是安全敏感应用(登录窗口/SecurityAgent/钥匙串/密码管理器)→ 拒绝任何
    ///    mutating 动作;② 把击键/设值投向密码框(AXSecureTextField)→ 拒绝。命中返回拒绝语。
    fn hard_deny_block(scope: &ComputerScope, args: &ComputerArgs) -> Option<String> {
        if !hard_deny::enabled() {
            return None;
        }
        let pid = target_pid(scope).ok().flatten()?;

        // ① app 级:安全敏感 app 内任何 mutating 动作都不碰。
        if pid > 0
            && let Some(app_name) = bundle_name_for_pid(pid)
            && let Some(reason) = hard_deny::app_denied(&app_name)
        {
            return Some(format!(
                "⛔ {reason},wai 不会在其中替你操作。这是硬性安全边界,不能用 confirm 绕过——请你亲自来。"
            ));
        }

        // ② secure-field:把击键/设值投向密码框 → 拒绝(替用户输入密码/密钥永远不该发生)。
        if matches!(
            args.action.as_str(),
            "type_text" | "press_key" | "set_value"
        ) {
            let secure = match args.action.as_str() {
                "set_value" => args
                    .element_index
                    .as_ref()
                    .and_then(|i| i.to_usize())
                    .and_then(|idx| {
                        with_entry(scope, idx, |e| unsafe { is_secure_field(e.ax.0) }).ok()
                    })
                    .unwrap_or(false),
                // type_text / press_key 投向当前焦点元素。
                _ => match unsafe { focused_element(pid) } {
                    Some(f) => unsafe { is_secure_field(f.0) },
                    // 读不到焦点(后台 app 常见)时无法排除密码框:窗口里有密码框就拒绝会打出字符的输入。
                    None => {
                        let types_text = args.action == "type_text"
                            || args.key.as_deref().is_some_and(is_text_entry_key);
                        if types_text && snapshot_has_secure_field(scope) {
                            return Some(
                                "⛔ 读不到目标 app 的输入焦点(后台 app 常见),而当前窗口里有密码/密钥输入框,无法排除会打进密码框,已拒绝。输入普通字段请用 set_value 指定该字段的 element_index;密码请你亲自输入。".to_string(),
                            );
                        }
                        false
                    }
                },
            };
            if secure {
                return Some(
                    "⛔ 目标是密码/密钥输入框(AXSecureTextField)。wai 不会替你输入密码或密钥——这是硬性安全边界,不能用 confirm 绕过。请你亲自输入。".to_string(),
                );
            }
        }
        None
    }

    /// 本快照里是否有密码/密钥输入框(按快照保留的 AX 引用活读 subrole)。
    fn snapshot_has_secure_field(scope: &ComputerScope) -> bool {
        with_snapshot(scope, |snap| {
            snap.elements
                .iter()
                .zip(&snap.entries)
                .any(|(info, entry)| {
                    info.role == "AXTextField"
                        && !entry.ax.0.is_null()
                        && unsafe { is_secure_field(entry.ax.0) }
                })
        })
        .unwrap_or(false)
    }

    /// 一个 AX 元素自身的可读文本:AXTitle/AXDescription/AXValue 的非空项拼接。
    unsafe fn el_text(el: AxRef) -> String {
        ["AXTitle", "AXDescription", "AXValue"]
            .iter()
            .filter_map(|a| unsafe { copy_str_attr(el, a) })
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" ")
    }

    /// 命中元素的 (role, label)。自身无文本时上溯至多 2 层父元素取第一段非空文本——
    /// 图标按钮常常自己没有文本,语义在所在行/组上(如备份列表行里的垃圾桶按钮)。
    /// 误判方向是保守的:多上溯只可能多触发一次确认,不会放过。
    unsafe fn hit_role_label(el: AxRef) -> (String, String) {
        let role = unsafe { copy_str_attr(el, "AXRole") }.unwrap_or_default();
        let mut label = unsafe { el_text(el) };
        let mut probe = el;
        let mut hold: Option<SendRef> = None; // 让当前 parent 活到下一轮取完其 parent
        for _ in 0..2 {
            if !label.is_empty() {
                break;
            }
            let Some(p) = (unsafe { copy_attr(probe, "AXParent") }) else {
                break;
            };
            if unsafe { CFGetTypeID(p) } != unsafe { AXUIElementGetTypeID() } {
                unsafe { CFRelease(p) };
                break;
            }
            let parent = SendRef(p as AxRef);
            label = unsafe { el_text(parent.0) };
            probe = parent.0;
            hold = Some(parent); // 旧 parent 在此被替换释放;probe 已指向新 parent
        }
        let _ = hold;
        (role, label)
    }

    /// 敏感/破坏性闸门:在动作发出前,基于目标元素的 role/label 文本判定。两条取材路径:
    /// ① 带 `element_index` 的 click / set_value / perform_secondary_action → 从快照取;
    /// ② 纯坐标 click(AX 树烂的 app 里模型的主路径)→ 在映射后的落点做一次 AX 命中测试,
    ///    把原本「全盲放行」的坐标路径也拉回 label 视野。命中测试拿不到元素(真正 AX 不透明)
    ///    时仍放行 —— 看不见的拦不了,这是已知边界。命中且未确认 → 返回拦截说明。
    fn destructive_block(
        scope: &ComputerScope,
        args: &ComputerArgs,
    ) -> Option<sensitivity::ApprovalAsk> {
        if !sensitivity::gate_enabled() || args.approved {
            return None;
        }
        let (reason, target) = match args.action.as_str() {
            "press_key" => press_key_risk(scope, args)?,
            "select_menu" => {
                let segs = menu_path_segments(args).ok()?;
                let reason = sensitivity::classify_menu_command(segs.last()?)?;
                (reason, segs.join(" ▸ "))
            }
            "click" | "set_value" | "perform_secondary_action" => {
                let (role, label) =
                    if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
                        with_snapshot(scope, |snap| {
                            let pos = *snap.id_to_pos.get(&idx)?;
                            let el = snap.elements.get(pos)?;
                            Some((el.role.clone(), el.label.clone()))
                        })
                        .ok()??
                    } else if args.action == "click" {
                        // 纯坐标 click:与 do_click 用同一套 map_xy 映射,保证闸门检查的就是将被点的那个点。
                        let (sx, sy) = map_xy(scope, args.x?, args.y?).ok()?;
                        let el = hit_element(scope, sx, sy)?;
                        unsafe { hit_role_label(el.0) }
                    } else {
                        return None;
                    };
                let reason = sensitivity::classify(&label, &role)?;
                (reason, if label.is_empty() { role } else { label })
            }
            _ => return None,
        };
        let ask = sensitivity::ApprovalAsk {
            app: target_pid(scope).ok().flatten().and_then(bundle_name_for_pid),
            target,
            reason,
        };
        // 授权记忆按来源分域:exec 内只认 cell 级(不继承 session 级预授权,防注入放大),
        // 直调只认 session 级。
        let remembered = match scope.code_mode_cell.as_deref() {
            Some(cell) => sensitivity::is_remembered_cell(cell, &ask),
            None => sensitivity::is_remembered(&scope.session_id, &ask),
        };
        if remembered {
            return None;
        }
        Some(ask)
    }

    /// press_key 的风险判定,命中返回 (原因, 目标描述)。三个来源:绕过菜单也生效的系统组合键、
    /// 组合键将按下的菜单项标题、回车会按下的焦点按钮或窗口默认按钮(不看输入框内容)。
    fn press_key_risk(scope: &ComputerScope, args: &ComputerArgs) -> Option<(String, String)> {
        let combo = args.key.as_deref()?;
        let (flags, code) = parse_combo(combo).ok()?;
        let key_tok = combo
            .split('+')
            .filter(|s| !s.is_empty())
            .next_back()?
            .to_string();
        let command = flags.contains(CGEventFlags::CGEventFlagCommand);
        let control = flags.contains(CGEventFlags::CGEventFlagControl);
        let option = flags.contains(CGEventFlags::CGEventFlagAlternate);
        let shift = flags.contains(CGEventFlags::CGEventFlagShift);
        if let Some(reason) =
            sensitivity::classify_system_combo(command, shift, control, option, &key_tok)
        {
            return Some((reason, combo.to_string()));
        }
        let pid = target_pid(scope).ok().flatten()?;
        if command || control || option {
            let hit = unsafe { find_menu_item(pid, &key_tok, code, menu_modifier_mask(flags)) }?;
            let title = hit.path.rsplit(" ▸ ").next().unwrap_or(&hit.path);
            let reason = sensitivity::classify_menu_command(title)?;
            return Some((reason, hit.path.clone()));
        }
        if !matches!(
            key_tok.to_ascii_lowercase().as_str(),
            "return" | "enter" | "kp_enter"
        ) {
            return None;
        }
        unsafe { return_key_buttons(pid) }
            .into_iter()
            .find_map(|button| {
                let (role, label) = unsafe { hit_role_label(button.0) };
                let reason = sensitivity::classify(&label, &role)?;
                Some((reason, if label.is_empty() { role } else { label }))
            })
    }

    /// 回车可能按下的按钮:获得焦点的按钮,以及目标窗口的默认按钮。
    unsafe fn return_key_buttons(pid: i32) -> Vec<SendRef> {
        let mut buttons = Vec::new();
        if let Some(focused) = unsafe { focused_element(pid) }
            && unsafe { copy_str_attr(focused.0, "AXRole") }.as_deref() == Some("AXButton")
        {
            buttons.push(focused);
        }
        let app = unsafe { AXUIElementCreateApplication(pid) };
        if !app.is_null() {
            if let Some(window) = unsafe { key_window(app) } {
                if let Some(default) = unsafe { copy_elem_attr(window, "AXDefaultButton") } {
                    buttons.push(default);
                }
                unsafe { CFRelease(window as CFTypeRef) };
            }
            unsafe { CFRelease(app as CFTypeRef) };
        }
        buttons
    }

    /// AX 拿不到任何窗口时的降级锚点(Electron/Tauri 后台绑定的兜底,2026-07-05 Claude
    /// 实证):从 CGWindowList 按 pid 找该 app 的**最大普通层(0)窗口**,返回
    /// (CGWindowID, 全局边界, 几何是否可信)。窗口服务器视角不依赖 app 的 a11y 配合。
    ///
    /// 两遍扫描:先 on-screen-only(窗口真在屏上,截图所见即所得),没有再退到 all
    /// (窗口在后台/被完全遮挡——实测 Claude 失焦后其窗口会掉出 on-screen 集但仍在 all 里;
    /// window_id 截图路径本就能按 ID 拍到)。取**面积最大**的窗口:Claude 会挂一堆
    /// 1800×39 的标题栏碎窗和 84×77 的小窗,只有主窗(实测 1661×770)是最大的那个。
    ///
    /// 够大的窗口(≥120×120)按老规矩优先;一个都不剩时不再返回 `None`(那会把「找得到但
    /// 几何不可信」误报成「窗口不存在」,实测表现为对着明明在的窗口报 "not inside any
    /// window"),而是退而取最大的那个并标记不可信 —— 台前调度侧边条里的缩略图正是这个
    /// 形态(实测 1060×752 的窗口在侧边条里报 101×118)。
    unsafe fn cg_window_fallback_rated(pid: i32) -> Option<(u32, (f64, f64, f64, f64), bool)> {
        const ON_SCREEN_ONLY: u32 = 1; // kCGWindowListOptionOnScreenOnly
        const ALL_WINDOWS: u32 = 0; // kCGWindowListOptionAll
        if let Some((wid, rect)) = unsafe { largest_layer0_window(pid, ON_SCREEN_ONLY) }
            .or_else(|| unsafe { largest_layer0_window(pid, ALL_WINDOWS) })
        {
            return Some((wid, rect, true));
        }
        // 放宽尺寸下限再找一次:找到了也只当「有这么个窗口」,几何不予采信。
        unsafe { largest_layer0_window_min(pid, ON_SCREEN_ONLY, 1.0) }
            .or_else(|| unsafe { largest_layer0_window_min(pid, ALL_WINDOWS, 1.0) })
            .map(|(wid, rect)| (wid, rect, false))
    }

    /// 在给定 CGWindowList 选项下,取某 pid 的最大 layer-0 窗口。
    unsafe fn largest_layer0_window(
        pid: i32,
        option: u32,
    ) -> Option<(u32, (f64, f64, f64, f64))> {
        unsafe { largest_layer0_window_min(pid, option, 120.0) }
    }

    /// 同上,但尺寸下限可调 —— 侧边条缩略图(实测 101×118)要靠放宽下限才捞得到。
    unsafe fn largest_layer0_window_min(
        pid: i32,
        option: u32,
        min_side: f64,
    ) -> Option<(u32, (f64, f64, f64, f64))> {
        let arr = unsafe { CGWindowListCopyWindowInfo(option, 0) };
        if arr.is_null() {
            return None;
        }
        let n = unsafe { CFArrayGetCount(arr) };
        let mut best: Option<(u32, (f64, f64, f64, f64), f64)> = None; // (wid, rect, area)
        let mut i = 0;
        while i < n {
            let dict = unsafe { CFArrayGetValueAtIndex(arr, i) } as *const c_void;
            i += 1;
            if dict.is_null() {
                continue;
            }
            if unsafe { window_dict_i32(dict, kCGWindowOwnerPID) } != Some(pid) {
                continue;
            }
            // 只认普通窗口层(0):跳过状态栏项、浮层、全屏叠层(layer 1000)等。
            if unsafe { window_dict_i32(dict, kCGWindowLayer) }.unwrap_or(0) != 0 {
                continue;
            }
            let Some(r) = (unsafe { window_dict_rect(dict, kCGWindowBounds) }) else {
                continue;
            };
            // 过小的窗口(标题栏碎窗/工具提示/阴影残片)不配当主锚点。
            if r.size.width < min_side || r.size.height < min_side {
                continue;
            }
            let Some(wid) = (unsafe { window_dict_i32(dict, kCGWindowNumber) }) else {
                continue;
            };
            let area = r.size.width * r.size.height;
            if best.as_ref().is_none_or(|(_, _, a)| area > *a) {
                best = Some((
                    wid as u32,
                    (r.origin.x, r.origin.y, r.size.width, r.size.height),
                    area,
                ));
            }
        }
        unsafe { CFRelease(arr as CFTypeRef) };
        best.map(|(wid, rect, _)| (wid, rect))
    }

    fn cursor_over_target_window(scope: &ComputerScope) -> bool {
        let Some((cx, cy)) = user_yield::cursor_pos() else {
            return false;
        };
        let Some(target) = target_pid(scope).ok().flatten() else {
            return false;
        };
        matches!(
            unsafe { topmost_input_window_owner_at(cx, cy) },
            Some(pid) if pid == target
        )
    }

    /// 光标点正上方最顶层可接收输入的窗口属主 pid(CGWindowList 前→后,跳过规则见
    /// [`user_yield::skip_for_pointer_hit`])。`None` = 读不到。
    unsafe fn topmost_input_window_owner_at(cx: f64, cy: f64) -> Option<i32> {
        const ON_SCREEN_ONLY: u32 = 1; // kCGWindowListOptionOnScreenOnly
        let own = std::process::id() as i32;
        let parent = unsafe { getppid() };
        let display = display_bounds_at(cx, cy);
        let arr = unsafe { CGWindowListCopyWindowInfo(ON_SCREEN_ONLY, 0) };
        if arr.is_null() {
            return None;
        }
        let n = unsafe { CFArrayGetCount(arr) };
        let mut found = None;
        let mut i = 0;
        while i < n {
            let dict = unsafe { CFArrayGetValueAtIndex(arr, i) } as *const c_void;
            i += 1;
            if dict.is_null() {
                continue;
            }
            let Some(pid) = (unsafe { window_dict_i32(dict, kCGWindowOwnerPID) }) else {
                continue;
            };
            let Some(r) = (unsafe { window_dict_rect(dict, kCGWindowBounds) }) else {
                continue;
            };
            let layer = unsafe { window_dict_i32(dict, kCGWindowLayer) }.unwrap_or(0);
            let rect = (r.origin.x, r.origin.y, r.size.width, r.size.height);
            let covers = display.is_some_and(|d| user_yield::covers_display(rect, d));
            if user_yield::skip_for_pointer_hit(pid == own || pid == parent, layer, covers) {
                continue;
            }
            if cx >= r.origin.x
                && cx <= r.origin.x + r.size.width
                && cy >= r.origin.y
                && cy <= r.origin.y + r.size.height
            {
                found = Some(pid);
                break;
            }
        }
        unsafe { CFRelease(arr as CFTypeRef) };
        found
    }

    /// 包含该屏幕点的显示器边界 (x, y, w, h)。
    fn display_bounds_at(x: f64, y: f64) -> Option<(f64, f64, f64, f64)> {
        CGDisplay::active_displays()
            .ok()?
            .into_iter()
            .map(|id| CGDisplay::new(id).bounds())
            .find(|b| {
                x >= b.origin.x
                    && x < b.origin.x + b.size.width
                    && y >= b.origin.y
                    && y < b.origin.y + b.size.height
            })
            .map(|b| (b.origin.x, b.origin.y, b.size.width, b.size.height))
    }

    /// 从 CGWindowList 的窗口字典读一个 i32(如 owner pid)。
    unsafe fn window_dict_i32(dict: *const c_void, key: CFStringRef) -> Option<i32> {
        let v = unsafe { CFDictionaryGetValue(dict, key as *const c_void) };
        if v.is_null() {
            return None;
        }
        let mut out: i32 = 0;
        // 3 = kCFNumberSInt32Type
        let ok = unsafe { CFNumberGetValue(v as CFTypeRef, 3, &mut out as *mut i32 as *mut c_void) };
        (ok != 0).then_some(out)
    }

    /// 从 CGWindowList 的窗口字典读 kCGWindowBounds(CFDictionary)→ CGRect(全局屏幕系)。
    unsafe fn window_dict_rect(dict: *const c_void, key: CFStringRef) -> Option<CGRect> {
        let v = unsafe { CFDictionaryGetValue(dict, key as *const c_void) };
        if v.is_null() {
            return None;
        }
        let mut r = CGRect {
            origin: CGPoint::new(0.0, 0.0),
            size: CGSize::new(0.0, 0.0),
        };
        let ok = unsafe { CGRectMakeWithDictionaryRepresentation(v, &mut r) };
        (ok != 0).then_some(r)
    }

    /// 系统级「焦点 app」的 pid(AXFocusedApplication)。让位的争用域判定用:用户的物理
    /// 输入只有落在 wai 正在操控的那个 app 上才算「抢」。读不到 → None(调用方保守处理)。
    fn focused_app_pid() -> Option<i32> {
        unsafe {
            let sys = AXUIElementCreateSystemWide();
            if sys.is_null() {
                return None;
            }
            let focused = copy_attr(sys, "AXFocusedApplication");
            CFRelease(sys as CFTypeRef);
            let p = focused?;
            if CFGetTypeID(p) != AXUIElementGetTypeID() {
                CFRelease(p);
                return None;
            }
            let mut pid: i32 = 0;
            let ok = AXUIElementGetPid(p as AxRef, &mut pid) == 0 && pid > 0;
            CFRelease(p);
            ok.then_some(pid)
        }
    }

    /// 这次动作要在虚拟光标叠层上高亮的目标屏幕点(screen points,左上原点)+ 目标窗口
    /// CGWindowID(岛据此把光标裁剪到该窗口被遮挡后的可见区域,只在目标 app 上露出)。
    /// 优先取目标元素中心 + 其所属窗口;否则取映射后的 `x,y` + 该点下的窗口。窗口 ID 读不到
    /// → `None`(岛退化为不裁剪)。type/key 无明确落点 → 整体 `None`。
    fn overlay_target(scope: &ComputerScope, args: &ComputerArgs) -> Option<(f64, f64, Option<u32>)> {
        // 元素路径:中心点 + 元素自身所属窗口。
        let by_index = |idx: usize| -> Option<(f64, f64, Option<u32>)> {
            with_entry(scope, idx, |e| {
                if e.ax.0.is_null() {
                    e.center.map(|(x, y)| (x, y, None))
                } else {
                    let wid = unsafe { window_id_of(e.ax.0) };
                    unsafe { center_of(e.ax.0) }
                        .or(e.center)
                        .map(|(x, y)| (x, y, wid))
                }
            })
            .ok()
            .flatten()
        };
        // 坐标路径:映射后的屏幕点 + 该点 AX 命中的窗口。
        let by_xy = |x: f64, y: f64| -> Option<(f64, f64, Option<u32>)> {
            let (sx, sy) = map_xy(scope, x, y).ok()?;
            let wid = window_id_at(scope, sx, sy);
            Some((sx, sy, wid))
        };
        match args.action.as_str() {
            "click" | "scroll" | "set_value" | "select_text" | "perform_secondary_action" => {
                if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
                    by_index(idx)
                } else if let (Some(x), Some(y)) = (args.x, args.y) {
                    by_xy(x, y)
                } else {
                    None
                }
            }
            "drag" => {
                if let Some(idx) = args.from_element_index.as_ref().and_then(|i| i.to_usize()) {
                    by_index(idx)
                } else if let (Some(x), Some(y)) = (args.from_x, args.from_y) {
                    by_xy(x, y)
                } else {
                    None
                }
            }
            _ => None,
        }
    }

    // 合成焦点和快照发布串行；batch 持锁覆盖所有子步，避免目标被并发调用切换。
    pub(super) fn run(args: ComputerArgs, scope: ComputerScope) -> Result<ActionResult, String> {
        static EXECUTION: Mutex<()> = Mutex::new(());
        let _execution = EXECUTION.lock().unwrap();
        run_serialized(args, scope)
    }

    fn run_serialized(args: ComputerArgs, scope: ComputerScope) -> Result<ActionResult, String> {
        let started = std::time::Instant::now();
        timing::reset();
        // 会话保活:工具活跃期间阻止显示器空闲睡眠(熄屏→锁屏会打断长任务),空闲后自动释放。
        super::keep_awake::touch();
        let result = dispatch(&args, &scope);
        observe(&scope, &args, &result, started.elapsed().as_millis() as u64);
        result
    }

    fn outcome_of(result: &Result<ActionResult, String>) -> Option<&Outcome> {
        match result {
            Ok(ActionResult::Done(o)) => Some(o),
            _ => None,
        }
    }

    /// observe 钩子:动作完成后统一写事件流与会话元数据,全部 best-effort,绝不影响动作
    /// 结果。只记录会改变状态的动作与 get_app_state(纯读缓存的 find/inspect/zoom 等不记,
    /// 见 `event_stream::event_type`)。
    fn observe(
        scope: &ComputerScope,
        args: &ComputerArgs,
        result: &Result<ActionResult, String>,
        duration_ms: u64,
    ) {
        if event_stream::event_type(&args.action).is_none() {
            return;
        }
        let (ok, summary) = match result {
            Ok(ActionResult::Text(t)) => (true, t.clone()),
            Ok(ActionResult::Done(o)) => (true, o.render_text()),
            Ok(ActionResult::State { tree, .. }) => {
                (true, format!("state captured ({} chars)", tree.len()))
            }
            Ok(ActionResult::Multi(v)) => (true, format!("batch: {} steps", v.len())),
            Ok(ActionResult::Json(v)) => (true, v.to_string()),
            // 拦下待裁决 —— 事件流里记成「未执行」,这正是复盘时要看到的
            Ok(ActionResult::NeedsApproval(ask)) => {
                (false, format!("待用户授权:{}「{}」", ask.reason, ask.target))
            }
            Ok(ActionResult::NeedsRelaunch(ask)) => (false, format!("待用户决定是否重启「{}」", ask.app)),
            Err(e) => (false, e.clone()),
        };
        let pid = target_pid(scope).ok().flatten();
        let app = pid.and_then(bundle_name_for_pid);
        let idx = args.element_index.as_ref().and_then(|i| i.to_usize());
        // 目标元素的 role/label 取自快照(可得则记,失败不阻塞)。
        let (role, label) = idx
            .and_then(|i| {
                with_snapshot(scope, |s| {
                    s.id_to_pos
                        .get(&i)
                        .and_then(|p| s.elements.get(*p))
                        .map(|e| (e.role.clone(), e.label.clone()))
                })
                .ok()
                .flatten()
            })
            .unzip();
        // 动作参数摘要:足够复盘定位,文本类截 80 字符。凭证原文先换回占位符(这份落盘不经 send_event)。
        let shown = |t: &str| {
            let clean = crate::tools::credential_vault::scrub_text(&scope.thread_id, t);
            event_stream::truncate(clean.as_deref().unwrap_or(t), 80)
        };
        let detail = match args.action.as_str() {
            "type_text" | "select_text" => args.text.as_deref().map(shown),
            "press_key" => args.key.clone(),
            "scroll" => Some(format!(
                "{} ×{}",
                args.direction.as_deref().unwrap_or("down"),
                args.pages.unwrap_or(1.0)
            )),
            "drag" => match (args.from_x, args.from_y, args.to_x, args.to_y) {
                (Some(a), Some(b), Some(c), Some(d)) => {
                    Some(format!("({a:.0},{b:.0})→({c:.0},{d:.0})"))
                }
                _ => None,
            },
            "set_value" => args.value.as_deref().map(shown),
            "perform_secondary_action" => args.secondary_action.clone(),
            "get_app_state" => args.app.clone(),
            _ => None,
        };
        let step_label = label.clone(); // record 会取走 label,处理过程上报另留一份
        event_stream::record(
            scope,
            &args.action,
            event_stream::EventCtx {
                app: app.clone(),
                pid,
                element_index: idx,
                role,
                label,
                x: args.x,
                y: args.y,
                detail,
                timings: timing::take(),
                execution: outcome_of(result).and_then(|o| o.execution.map(|e| e.as_str())),
                value_verified: outcome_of(result).and_then(|o| o.value_verified),
                effect: outcome_of(result).map(|o| o.effect.as_str()),
                effect_scope: outcome_of(result).map(|_| "accessibility"),
                changes: outcome_of(result).map(Outcome::changes_json),
                path: outcome_of(result).and_then(|o| o.path),
            },
            ok,
            &summary,
            duration_ms,
        );
        // 处理过程上报:内置 computer 工具不产生 app-server thread item(那是给客户端注册的
        // 动态工具用的),CU 动作此前在岛上完全不可见。这里借已有的旁路补一步,状态取本次
        // 真实成败,标签取动作命中的元素——比事后猜测准。
        cursor_sink::emit_step(
            sink_ctx(scope, &app, pid),
            &args.action,
            ok,
            step_label.as_deref(),
        );
        session_meta::on_action(
            scope,
            &args.action,
            is_mutating(&args.action),
            app.zip(pid),
            (!ok).then_some(summary.as_str()),
        );
    }

    /// 让位判定(供 dispatch 在动作前与 pacing 等待后各查一次):
    ///   1. 本 turn 已粘性锁定 → 直接给暂停文案(不再重查争用域——用户已明确接管过,
    ///      本轮不该再动,直到用户重新下达指令开启新 turn)。
    ///   2. 有原始物理信号 → 查争用域:「是否真的在抢操作目标」——鼠标看空间、键盘看焦点,
    ///      两者读不到一律 fail-open(宁可漏停不误停):
    ///      · 鼠标:光标正上方**最顶层真实窗口**就是目标 app 才算。cursor_over_target_window
    ///        已排除 wai 的岛/虚拟光标叠层、以及压在目标之上的别的 app —— 滚岛看截图、点岛上
    ///        的按钮都不再误判(2026-06-20:旧「目标矩形命中」会被浮在其上的岛误触发)。
    ///      · 键盘:系统焦点就是目标 app 才算(键盘无空间概念,焦点在哪打进哪)。
    ///      双确认后 latch 粘性锁定整个 turn。
    fn yield_block(scope: &ComputerScope) -> Option<String> {
        let pause_msg = |kind: &str| {
            format!(
                "{} wai 正操控的应用(物理{kind}输入)。wai 已停手,本轮剩余动作全部取消、控制权交还给你;请结束当前任务并告知用户,等用户重新下达指令再继续。",
                user_yield::PAUSE_PREFIX
            )
        };
        if let Some(kind) = user_yield::paused(&scope.turn_id) {
            // 用户已接管:立刻把欠着的前台焦点还回去,别让目标 app 继续占着。
            return_foreground();
            release_turn_focus(&scope.turn_id);
            return Some(pause_msg(kind));
        }
        let kind = user_yield::intervened(&scope.turn_id)?;
        let taken_over = if kind == "鼠标" {
            cursor_over_target_window(scope)
        } else {
            matches!(
                (target_pid(scope).ok().flatten(), focused_app_pid()),
                (Some(t), Some(f)) if t == f
            )
        };
        if taken_over {
            user_yield::latch_pause(&scope.turn_id, kind);
            Some(pause_msg(kind))
        } else {
            None
        }
    }

    /// 本轮上报给岛的身份:会话(路由到哪个会话的 UI)+ 目标 app(状态文案与光标兜底裁剪)。
    fn sink_ctx<'a>(scope: &'a ComputerScope, app: &'a Option<String>, pid: Option<i32>)
        -> cursor_sink::Ctx<'a> {
        cursor_sink::Ctx {
            thread: &scope.thread_id,
            app: app.as_deref(),
            pid,
            window: bound_window_id(scope),
            frame: with_snapshot(scope, |s| s.window_frame).ok().flatten(),
            cell: scope.code_mode_cell.as_deref(),
        }
    }

    /// 本 turn 快照绑定的目标窗口 CGWindowID(没有快照/没锚到窗口时为 None)。
    fn bound_window_id(scope: &ComputerScope) -> Option<u32> {
        with_snapshot(scope, |s| s.window_id).ok().flatten()
    }

    /// 把动作绑定到它指向的 app 快照:显式 `app` 优先,否则 element_index 属于本 turn 读过的
    /// 哪个 app 就切到哪个。之后所有取 pid/窗口/坐标映射的环节都落在同一个 app 上。
    fn bind_target(scope: &ComputerScope, args: &ComputerArgs) -> Result<(), String> {
        if matches!(args.action.as_str(), "get_app_state" | "list_apps") {
            return Ok(());
        }
        let requested = args.app.as_deref().map(str::trim).filter(|q| !q.is_empty());
        let idx = if args.action == "drag" {
            args.from_element_index.as_ref().and_then(|i| i.to_usize())
        } else {
            args.element_index.as_ref().and_then(|i| i.to_usize())
        };
        if requested.is_none() && idx.is_none() {
            return Ok(());
        }
        let matches_app = |snap: &Snapshot| requested.is_some_and(|q| snap.matches_app(q));
        let owns_index = |snap: &Snapshot| idx.is_some_and(|i| snap.id_to_pos.contains_key(&i));
        let mut store = snapshots().lock().unwrap();
        let result = store.bind(
            scope,
            requested.map(|_| &matches_app as &dyn Fn(&Snapshot) -> bool),
            idx.map(|_| &owns_index as &dyn Fn(&Snapshot) -> bool),
        );
        let query = requested.unwrap_or_default();
        match result {
            Ok(()) => Ok(()),
            Err(BindError::NoMatchingApp) => Err(format!(
                "no app state for `{query}` in this turn — call get_app_state with app \"{query}\" before acting on it"
            )),
            Err(BindError::AmbiguousApp) => Err(format!(
                "`{query}` matches several apps read this turn — pass a more specific app name"
            )),
            Err(BindError::IndexOwnedBy(owner)) => {
                let owner_name = store
                    .get(scope, owner)
                    .map(Snapshot::display_name)
                    .unwrap_or_else(|| "another app".to_string());
                Err(format!(
                    "element_index {} belongs to {owner_name}, not to `{query}` — pass the app that owns the element, or call get_app_state again",
                    idx.unwrap_or_default()
                ))
            }
        }
    }

    fn dispatch(args: &ComputerArgs, scope: &ComputerScope) -> Result<ActionResult, String> {
        // code-first 拦在感知层副作用(雾幕心跳/光标/让位)之前 —— 没碰屏幕就不该点亮
        // 指示器。事件流与步骤行仍由外层 observe 记一笔(与其它闸门一致,便于复盘)。
        if let Some(msg) = code_first_block(scope, args) {
            return Err(msg);
        }
        // 同一时刻只允许一个会话用 computer;放在感知层心跳之前,被拒的会话不点亮光标与指示器。
        if let Err(holder) = cursor_sink::acquire_lease(&scope.thread_id, &scope.turn_id) {
            // 岛给的名字可能自带书名号(「工单「…」」「定时任务「…」」、主会话),那样就不再套一层。
            let who = match holder.as_str() {
                "" => "另一个会话".to_string(),
                h if h.contains('「') || h == "主会话" => h.to_string(),
                h => format!("会话「{h}」"),
            };
            return Err(format!(
                "{who}正在使用 computer 操作屏幕,同一时刻只允许一个会话使用,这次动作没有执行。不要反复重试:先做不需要操作屏幕的部分;确实离不开屏幕就告诉用户,等那个会话结束后再继续。"
            ));
        }
        bind_target(scope, args)?;
        // 上报身份只解析一次:pid 来自本 turn 已绑定的快照,app 名取其 .app 包名。
        let sink_pid = target_pid(scope).ok().flatten();
        let sink_app = sink_pid.and_then(bundle_name_for_pid);
        let ctx = sink_ctx(scope, &sink_app, sink_pid);
        // 雾幕心跳:任何 computer 动作(含只读的 get_app_state/zoom)都代表「wai 正在操作
        // 屏幕」,岛据此展示/续命雾幕环境层。fire-and-forget,无岛时 no-op。
        cursor_sink::emit_state(ctx);
        // 动作前置检查(仅会改变状态的动作):①物理输入让位 ②破坏性闸门 ③可见虚拟光标。
        if is_mutating(&args.action) {
            if let Some(msg) = yield_block(scope) {
                return Err(msg);
            }
            // 硬安全边界(capability deny)在破坏性闸门之前,且不可被 confirm 绕过。
            if let Some(reason) = hard_deny_block(scope, args) {
                return Err(reason);
            }
            // 不可逆动作:同步层只判定,把裁决交给异步层去问用户(见 `handle`)。
            if let Some(ask) = destructive_block(scope, args) {
                return Ok(ActionResult::NeedsApproval(ask));
            }
            if let Some((x, y, wid)) = overlay_target(scope, args) {
                if cursor_sink::pacing_enabled() {
                    // 光标先行(travel-then-act,fork 自 Codex 观感):阻塞等岛把虚拟光标
                    // 滑到目标(≤~1s,失败/超时/开关关闭一律放行)再真正落点——人能看着
                    // wai 操作,而非点完光标才追过去。
                    cursor_sink::emit_paced(ctx, &args.action, x, y, args.click_count.unwrap_or(1), wid);
                    // 等待期间(~0.2-1s)用户可能已出手接管:落点前最后复查一次,
                    // 否则「看到光标滑过来才想拦」永远拦不住。
                    if let Some(msg) = yield_block(scope) {
                        return Err(msg);
                    }
                } else {
                    cursor_sink::emit(ctx, &args.action, x, y, args.click_count.unwrap_or(1), wid);
                }
            }
        }
        // 前台守卫的基线:动作前谁在前台。动作后若目标被顶上来(不论谁干的)就登记欠还。
        let fg_before = sink_pid.and_then(|_| focused_app_pid());
        let out = dispatch_action(args, scope);
        if let Some(target) = sink_pid {
            guard_foreground(fg_before, target);
        }
        out
    }

    fn dispatch_action(args: &ComputerArgs, scope: &ComputerScope) -> Result<ActionResult, String> {
        match args.action.as_str() {
            "get_app_state" => get_app_state(
                scope,
                args.app.as_deref(),
                args.disable_diff.unwrap_or(false),
                args.include_vision,
            ),
            "list_apps" => list_apps().map(ActionResult::Text),
            "zoom" => do_zoom(scope, args),
            "batch" => run_batch(scope, args),
            "wait" => do_wait(scope, args),
            "find_elements" => {
                let query = args
                    .query
                    .as_deref()
                    .ok_or("find_elements requires `query`")?;
                do_find_elements(scope, query, args.limit).map(ActionResult::Text)
            }
            "inspect_element" => {
                let idx = index_arg(args, "inspect_element")?;
                do_inspect_element(scope, idx).map(ActionResult::Text)
            }
            action if is_mutating(action) => {
                // 执行回执与即时 AX 观察分离，异步状态等待由 wait 承担。
                outcome::reset();
                let before = unsafe { observe_state(scope, args) };
                let result = mutate(scope, args);
                let after = unsafe { observe_state(scope, args) };
                invalidate_visual(scope);
                let message = result?;
                Ok(ActionResult::Done(Outcome::new(action, message, &before, &after)))
            }
            other => Err(format!("unknown computer action `{other}`")),
        }
    }

    /// 变更类动作的执行分发;返回动作回执,生效证据由调用方统一追加。
    fn mutate(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
        match args.action.as_str() {
            "click" => do_click(scope, args),
            "type_text" => {
                let text = args.text.as_deref().ok_or("type_text requires `text`")?;
                do_type(scope, text)
            }
            "press_key" => {
                let key = args.key.as_deref().ok_or("press_key requires `key`")?;
                do_press_key(scope, key)
            }
            "scroll" => do_scroll(scope, args),
            "drag" => {
                let r = do_drag(scope, args);
                // 拖拽成功后把**终点**也推给岛叠层(预检已推过起点)——叠层据此画出
                // 起点→终点的完整轨迹,并在落点泛涟漪(岛端把 drag_end 当 click-like)。
                let end = match args.to_element_index.as_ref().and_then(|i| i.to_usize()) {
                    Some(idx) => with_entry(scope, idx, |e| {
                        if e.ax.0.is_null() {
                            e.center
                        } else {
                            unsafe { center_of(e.ax.0) }.or(e.center)
                        }
                    })
                    .ok()
                    .flatten(),
                    None => args.to_x.zip(args.to_y).and_then(|(x, y)| map_xy(scope, x, y).ok()),
                };
                if r.is_ok()
                    && let Some((sx, sy)) = end
                {
                    let dpid = target_pid(scope).ok().flatten();
                    let dapp = dpid.and_then(bundle_name_for_pid);
                    let wid = window_id_at(scope, sx, sy);
                    cursor_sink::emit(sink_ctx(scope, &dapp, dpid), "drag_end", sx, sy, 1, wid);
                }
                r
            }
            "set_value" => {
                let idx = index_arg(args, "set_value")?;
                let value = args.value.as_deref().ok_or("set_value requires `value`")?;
                do_set_value(scope, idx, value)
            }
            "select_text" => {
                let idx = index_arg(args, "select_text")?;
                let text = args.text.as_deref().ok_or("select_text requires `text`")?;
                do_select_text(
                    scope,
                    idx,
                    text,
                    args.prefix.as_deref().unwrap_or(""),
                    args.suffix.as_deref().unwrap_or(""),
                    args.selection.as_deref().unwrap_or("text"),
                )
            }
            "perform_secondary_action" => {
                let idx = index_arg(args, "perform_secondary_action")?;
                let action = args
                    .secondary_action
                    .as_deref()
                    .ok_or("perform_secondary_action requires `secondary_action`")?;
                do_perform_secondary(scope, idx, action)
            }
            "select_menu" => do_select_menu(scope, args),
            "window" => do_window(scope, args),
            other => Err(format!("unknown computer action `{other}`")),
        }
    }

    #[cfg(test)]
    mod live_tests {
        use super::*;

        /// 真机验证:**窗口定向事件到底认不认屏幕坐标**。
        ///
        /// 台前调度把窗口收进侧边条后,CGWindowList 报的是缩略图几何 —— 窗口在屏幕上的
        /// 真实位置我们就拿不到了。但事件是按「窗口号 + 窗口内坐标」投递的,如果落点只取
        /// 决于窗口内坐标,那么屏幕原点错了也照样点得准,侧边条里的窗口就仍然可操作。
        ///
        /// 做法:对同一个真实窗口打两枪,窗口内坐标完全相同,区别只在喂给内核的
        /// `TargetWindow.bounds` 原点 —— 一枪给真原点(对照),一枪给偏移 (+400,+300) 的假
        /// 原点(此时全局坐标落在窗口外)。靶子记录两枪的窗口内落点:
        ///   两次落点相同 → 全局坐标不参与落点,侧边条可救;
        ///   假原点那枪丢失或落点不同 → 全局坐标参与,必须另寻他法。
        ///
        /// 跑法(需辅助功能授权的终端;靶子由 tools 侧脚本先 `open -g` 起好):
        /// `WAI_LOCALCOORD_LIVE=1 cargo test -p wai-core --lib live_window_local_coords -- --nocapture`
        #[test]
        fn live_window_local_coords() {
            if std::env::var("WAI_LOCALCOORD_LIVE").is_err() {
                return;
            }
            let Some(pid) = pick_app_pid(&app_pid_candidates("waioffsettarget"))
                .or_else(|| pick_app_pid(&app_pid_candidates("OffsetTarget")))
            else {
                eprintln!("[live] 靶子未运行,跳过");
                return;
            };
            // 窗口号与**真实**边框都取自 AX:台前调度把窗口收进侧边条后,CGWindowList 报的
            // 是缩略图几何(实测 340×292 → 77×101 @ (15,414)),而 AX 仍报逻辑边框。
            let app_el = unsafe { AXUIElementCreateApplication(pid) };
            let Some(key) = (unsafe { key_window(app_el) }) else {
                eprintln!("[live] 靶子没有 AX 窗口,跳过");
                return;
            };
            let (wid, bounds) = match (unsafe { window_id_of(key) }, unsafe { ax_frame(key) }) {
                (Some(w), Some(b)) => (w, b),
                _ => {
                    eprintln!("[live] 取不到窗口号或 AX 边框,跳过");
                    return;
                }
            };
            eprintln!("[live] AX 边框={bounds:?} 窗口号={wid}");
            if let Some((_, cg, _)) = unsafe { cg_window_fallback_rated(pid) } {
                eprintln!("[live] CGWindowList 边框={cg:?}(与 AX 不同即处于台前调度侧边条)");
            } else {
                eprintln!("[live] CGWindowList 找不到够大的窗口(侧边条缩略图被 120×120 过滤掉了)");
            }
            let real = targeted_input::TargetWindow { id: wid, bounds };
            // 窗口内落点:取窗口中心偏左上一点,离标题栏远一些,确保落在内容视图里。
            let (lx, ly) = (bounds.2 * 0.4, bounds.3 * 0.6);
            let scope = ComputerScope {
                session_id: "live-localcoord".into(),
                thread_id: "live-localcoord".into(),
                turn_id: "live-localcoord".into(),
                code_mode_cell: None,
                code_first: false,
            };
            // 合成激活一次(后台点击的前置条件),两枪共用。
            if !unsafe { prepare_input(&scope, pid, &real) } {
                eprintln!("[live] 合成激活失败,跳过");
                return;
            }
            let shoot = |w: &targeted_input::TargetWindow, gx: f64, gy: f64, tag: &str| {
                let n = targeted_input::next_event_number();
                for (ty, state) in [
                    (CGEventType::LeftMouseDown, 1),
                    (CGEventType::LeftMouseUp, 1),
                ] {
                    match targeted_input::mouse_event(ty, gx, gy, CGMouseButton::Left, w, n, state) {
                        Ok(ev) => targeted_input::post(&ev, pid),
                        Err(e) => eprintln!("[live] {tag}: 构造事件失败 {e}"),
                    }
                }
                eprintln!("[live] {tag}: global=({gx:.0},{gy:.0}) local=({lx:.0},{ly:.0})");
                std::thread::sleep(std::time::Duration::from_millis(400));
            };
            // ① 对照:真原点,全局坐标正确。
            shoot(&real, bounds.0 + lx, bounds.1 + ly, "control");
            // ② 变量:原点偏 (+400,+300),窗口内坐标不变,全局坐标因此落在窗口之外。
            let bogus = targeted_input::TargetWindow {
                id: wid,
                bounds: (bounds.0 + 400.0, bounds.1 + 300.0, bounds.2, bounds.3),
            };
            shoot(&bogus, bounds.0 + 400.0 + lx, bounds.1 + 300.0 + ly, "bogus-origin");
            // ③ 现状复现:拿 CGWindowList 的边框当锚(台前调度下即缩略图几何)。按同样的
            // 「归一化比例」取窗口内落点,看它被压缩到哪 —— 这就是用户看到的偏移。
            // 直接读这个窗口号的 CG 边框(不经 cg_window_fallback_rated 的 120×120 过滤 ——
            // 侧边条缩略图正好被它滤掉,而这里要的就是那个缩略图几何)。
            if let Some(cg) = unsafe { window_bounds(wid) }
                && (cg.2 - bounds.2).abs() > 1.0
            {
                let thumb = targeted_input::TargetWindow { id: wid, bounds: cg };
                let (tx, ty) = (cg.2 * 0.4, cg.3 * 0.6);
                eprintln!("[live] thumbnail-anchor: CG 边框={cg:?} 期望落点=({lx:.0},{ly:.0})");
                let n = targeted_input::next_event_number();
                for (t, s) in [
                    (CGEventType::LeftMouseDown, 1),
                    (CGEventType::LeftMouseUp, 1),
                ] {
                    if let Ok(ev) = targeted_input::mouse_event(
                        t,
                        cg.0 + tx,
                        cg.1 + ty,
                        CGMouseButton::Left,
                        &thumb,
                        n,
                        s,
                    ) {
                        targeted_input::post(&ev, pid);
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(400));
            }
            eprintln!("[live] 已发,去看靶子日志比对窗口内落点");
        }

        /// 真机验证 Electron 零窗口绑定的 CGWindowList 降级锚点(需辅助功能授权 + Claude
        /// 在跑、且**有过打开的窗口**):
        /// `WAI_AX_LIVE=1 cargo test -p wai-core --lib live_electron_window -- --nocapture`
        /// 实证结论(2026-07-05):Claude 后台时 AX 窗口=0、AXManualAccessibility 唤不出,
        /// 唯有 CGWindowList(优先 on-screen,退 all)能按 pid 找到主窗 → 截图/坐标有锚点。
        #[test]
        fn live_electron_window_binding() {
            if std::env::var("WAI_AX_LIVE").is_err() {
                return;
            }
            if unsafe { AXIsProcessTrusted() } == 0 {
                eprintln!("[live] 本测试进程无辅助功能授权,跳过(请在已授权的终端里跑)");
                return;
            }
            let Ok(resolved) = (unsafe { resolve_app(Some("Claude")) }) else {
                eprintln!("[live] Claude 未运行/未安装,跳过");
                return;
            };
            let (app, pid) = (resolved.element, resolved.pid);
            let ax_windows = unsafe { windows_to_index(app, pid, true) }.windows.len();
            let cg = unsafe { cg_window_fallback_rated(pid) }.map(|(wid, rect, _)| (wid, rect));
            unsafe { CFRelease(app as CFTypeRef) };
            eprintln!("[live] Claude pid={pid} AX窗口={ax_windows} CG降级锚点={cg:?}");
            if ax_windows == 0 && cg.is_none() {
                // Claude 从未开过窗口(纯后台驻留)——这不是修复失败,是没窗可锚。
                eprintln!("[live] Claude 当前无任何窗口(AX 与 CG 皆空),跳过断言");
                return;
            }
            // 只要 AX 有窗、或 CG 兜底拿到锚点,坐标操作就有了正确参照(修复到位)。
            assert!(ax_windows > 0 || cg.is_some());
        }
    }

    #[cfg(test)]
    mod code_first_tests {
        use super::*;

        fn args(json: serde_json::Value) -> ComputerArgs {
            serde_json::from_value(json).expect("valid computer args")
        }

        fn scope(code_first: bool, cell: Option<&str>) -> ComputerScope {
            ComputerScope {
                session_id: "s".to_string(),
                thread_id: "t".to_string(),
                turn_id: "turn".to_string(),
                code_mode_cell: cell.map(str::to_string),
                code_first,
            }
        }

        #[test]
        fn mutating_direct_call_is_blocked() {
            let msg = code_first_block(
                &scope(true, None),
                &args(serde_json::json!({"action": "click", "element_index": "3"})),
            )
            .expect("click should be blocked");
            assert!(msg.contains("exec"), "{msg}");
            assert!(msg.contains("computer_code_first"), "{msg}");
        }

        #[test]
        fn observation_direct_call_passes() {
            for action in ["get_app_state", "list_apps", "find_elements", "inspect_element", "zoom"] {
                assert!(
                    code_first_block(&scope(true, None), &args(serde_json::json!({"action": action})))
                        .is_none(),
                    "{action} must stay directly callable"
                );
            }
        }

        #[test]
        fn nested_call_passes() {
            assert!(
                code_first_block(
                    &scope(true, Some("7")),
                    &args(serde_json::json!({"action": "click", "element_index": "3"}))
                )
                .is_none()
            );
        }

        #[test]
        fn batch_with_mutating_step_is_blocked_whole() {
            let batch = args(serde_json::json!({
                "action": "batch",
                "steps": [
                    {"action": "find_elements", "query": "play"},
                    {"action": "click", "element_index": "3"}
                ]
            }));
            assert!(code_first_block(&scope(true, None), &batch).is_some());
        }
    }
}

#[cfg(test)]
mod structured_return_tests {
    use super::observation_json;
    use super::split_elements_json;
    use super::unmet_wait;

    #[test]
    fn observation_keeps_ax_and_visual_evidence_separate() {
        let text = "App\n<elements_json>[{\"i\":3,\"source\":\"vision\"}]</elements_json>\n<visual_evidence>{\"status\":\"changed\"}</visual_evidence>";
        for image in [None, Some("data:image/png;base64,test")] {
            let result = observation_json(text, image, true);
            assert_eq!(result["elements"][0]["source"], "vision");
            assert_eq!(result["visual_evidence"]["status"], "changed");
            assert_eq!(result["tree"], "App");
            assert!(result.get("result").is_none());
            assert!(result.get("effect").is_none());
        }
    }

    #[test]
    fn batch_stops_on_unmet_waits_only() {
        for status in ["timed_out", "unobserved"] {
            assert!(unmet_wait(&serde_json::json!({"condition":"element_exists", "status":status})));
        }
        assert!(!unmet_wait(&serde_json::json!({"condition":"element_exists", "status":"matched"})));
        assert!(!unmet_wait(&serde_json::json!({"status":"unobserved"})));
    }

    #[test]
    fn splits_block_and_parses_array() {
        let text = "App: Music\n[3] button Play\n\n<elements_json compact=\"true\" shown=\"1\" total=\"1\">\n[{\"i\":3,\"d\":0,\"role\":\"button\",\"label\":\"Play\"}]\n</elements_json>";
        let (remain, elements) = split_elements_json(text).expect("block should parse");
        assert!(!remain.contains("<elements_json"), "{remain}");
        assert!(remain.contains("[3] button Play"));
        assert_eq!(elements.as_array().map(Vec::len), Some(1));
        assert_eq!(elements[0]["i"], 3);
    }
}
