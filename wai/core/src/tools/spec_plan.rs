use crate::agent::exceeds_thread_spawn_depth_limit;
use crate::agent::next_thread_spawn_depth;
use crate::session::turn_context::TurnContext;
use crate::tools::code_mode::execute_spec::create_code_mode_tool;
use crate::tools::code_mode::execute_spec::downgrade_exec_tool_to_function;
use crate::tools::context::ToolInvocation;
use crate::tools::handlers::ApplyPatchHandler;
use crate::tools::handlers::CodeModeExecuteHandler;
use crate::tools::handlers::CodeModeWaitHandler;
use crate::tools::handlers::ComputerHandler;
use crate::tools::handlers::DynamicToolHandler;
use crate::tools::handlers::ExecCommandHandler;
use crate::tools::handlers::ExecStopHandler;
use crate::tools::handlers::WaitForHandler;
use crate::tools::handlers::ExecCommandHandlerOptions;
use crate::tools::handlers::ListMcpResourceTemplatesHandler;
use crate::tools::handlers::ListMcpResourcesHandler;
use crate::tools::handlers::McpHandler;
use crate::tools::handlers::PlanHandler;
use crate::tools::handlers::ReadMcpResourceHandler;
use crate::tools::handlers::RequestPermissionsHandler;
use crate::tools::handlers::RequestUserInputHandler;
use crate::tools::handlers::SendImageHandler;
use crate::tools::handlers::ShellCommandHandler;
use crate::tools::handlers::ShellCommandHandlerOptions;
use crate::tools::handlers::TestSyncHandler;
use crate::tools::handlers::ToolSearchHandler;
use crate::tools::handlers::UniversalSearchEntry;
use crate::tools::handlers::ViewImageHandler;
use crate::tools::handlers::WriteStdinHandler;
use crate::tools::handlers::agent_jobs::ReportAgentJobResultHandler;
use crate::tools::handlers::agent_jobs::SpawnAgentsOnCsvHandler;
use crate::tools::handlers::extension_tools::ExtensionToolAdapter;
use crate::tools::handlers::multi_agents::CloseAgentHandler;
use crate::tools::handlers::multi_agents::ResumeAgentHandler;
use crate::tools::handlers::multi_agents::SendInputHandler;
use crate::tools::handlers::multi_agents::SpawnAgentHandler;
use crate::tools::handlers::multi_agents::WaitAgentHandler;
use crate::tools::handlers::multi_agents_common::DEFAULT_WAIT_TIMEOUT_MS;
use crate::tools::handlers::multi_agents_common::MAX_WAIT_TIMEOUT_MS;
use crate::tools::handlers::multi_agents_common::MIN_WAIT_TIMEOUT_MS;
use crate::tools::handlers::multi_agents_spec::SpawnAgentToolOptions;
use crate::tools::handlers::multi_agents_spec::WaitAgentTimeoutOptions;
use crate::tools::handlers::multi_agents_v2::CloseAgentHandler as CloseAgentHandlerV2;
use crate::tools::handlers::multi_agents_v2::FollowupTaskHandler as FollowupTaskHandlerV2;
use crate::tools::handlers::multi_agents_v2::ListAgentsHandler as ListAgentsHandlerV2;
use crate::tools::handlers::multi_agents_v2::SendMessageHandler as SendMessageHandlerV2;
use crate::tools::handlers::multi_agents_v2::SpawnAgentHandler as SpawnAgentHandlerV2;
use crate::tools::handlers::multi_agents_v2::WaitAgentHandler as WaitAgentHandlerV2;
use crate::tools::handlers::send_image_spec::SendImageToolOptions;
use crate::tools::handlers::view_image_spec::ViewImageToolOptions;
use crate::tools::hosted_spec::WebSearchToolOptions;
use crate::tools::hosted_spec::create_image_generation_tool;
use crate::tools::hosted_spec::create_web_search_tool;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExposure;
use crate::tools::registry::ToolRegistry;
use crate::tools::registry::override_tool_exposure;
use crate::tools::router::ToolRouter;
use crate::tools::router::ToolRouterParams;
use std::collections::BTreeMap;
use std::collections::HashSet;
use std::sync::Arc;
use tracing::warn;
use wai_features::Feature;
use wai_login::AuthManager;
use wai_mcp::ToolInfo;
use wai_model_provider_info::WireApi;
use wai_protocol::config_types::WebSearchMode;
use wai_protocol::dynamic_tools::DynamicToolSpec;
use wai_protocol::openai_models::ConfigShellToolType;
use wai_protocol::openai_models::InputModality;
use wai_protocol::openai_models::ToolMode;
use wai_protocol::protocol::MultiAgentVersion;
use wai_protocol::protocol::SessionSource;
use wai_protocol::protocol::SubAgentSource;
use wai_tools::ResponsesApiNamespace;
use wai_tools::ResponsesApiNamespaceTool;
use wai_tools::TOOL_SEARCH_TOOL_NAME;
use wai_tools::ToolCall as ExtensionToolCall;
use wai_tools::ToolEnvironmentMode;
use wai_tools::ToolExecutor;
use wai_tools::ToolName;
use wai_tools::ToolOutput;
use wai_tools::ToolSearchInfo;
use wai_tools::ToolSearchSourceInfo;
use wai_tools::ToolSpec;
use wai_tools::default_tool_search_text;
use wai_tools::UnifiedExecShellMode;
use wai_tools::WEB_SEARCH_TOOL_NAME;
use wai_tools::can_request_original_image_detail;
use wai_tools::collect_code_mode_exec_prompt_tool_definitions;
use wai_tools::default_namespace_description;
use wai_tools::request_user_input_available_modes;
use wai_tools::shell_command_backend_for_features;
use wai_tools::shell_type_for_model_and_features;

const MULTI_AGENT_V2_NAMESPACE_DESCRIPTION: &str = "Tools for spawning and managing sub-agents.";
const IMAGE_GEN_NAMESPACE: &str = "image_gen";
const IMAGEGEN_TOOL_NAME: &str = "imagegen";
const CONFIGURED_IMAGE_GEN_TOOL_NAME: &str = "generate_image";

type PlannedRuntime = Arc<dyn CoreToolRuntime>;

#[derive(Default)]
struct PlannedTools {
    runtimes: Vec<PlannedRuntime>,
    hosted_specs: Vec<ToolSpec>,
}

impl PlannedTools {
    fn add<T>(&mut self, handler: T)
    where
        T: CoreToolRuntime + 'static,
    {
        self.runtimes.push(Arc::new(handler));
    }

    fn add_arc(&mut self, handler: PlannedRuntime) {
        self.runtimes.push(handler);
    }

    fn add_with_exposure<T>(&mut self, handler: T, exposure: ToolExposure)
    where
        T: CoreToolRuntime + 'static,
    {
        self.runtimes
            .push(override_tool_exposure(Arc::new(handler), exposure));
    }

    fn add_dispatch_only<T>(&mut self, handler: T)
    where
        T: CoreToolRuntime + 'static,
    {
        self.add_with_exposure(handler, ToolExposure::Hidden);
    }

    fn add_hosted_spec(&mut self, spec: ToolSpec) {
        self.hosted_specs.push(spec);
    }

    fn runtimes(&self) -> &[PlannedRuntime] {
        &self.runtimes
    }
}

#[derive(Clone, Copy)]
struct CoreToolPlanContext<'a> {
    turn_context: &'a TurnContext,
    mcp_tools: Option<&'a [ToolInfo]>,
    deferred_mcp_tools: Option<&'a [ToolInfo]>,
    extension_tool_executors: &'a [Arc<dyn ToolExecutor<ExtensionToolCall>>],
    dynamic_tools: &'a [DynamicToolSpec],
    default_agent_type_description: &'a str,
    wait_agent_timeouts: WaitAgentTimeoutOptions,
}

pub(crate) fn build_tool_router(
    turn_context: &TurnContext,
    params: ToolRouterParams<'_>,
) -> ToolRouter {
    let (model_visible_specs, registry) = build_tool_specs_and_registry(turn_context, params);
    ToolRouter::from_parts(registry, model_visible_specs)
}

fn build_tool_specs_and_registry(
    turn_context: &TurnContext,
    params: ToolRouterParams<'_>,
) -> (Vec<ToolSpec>, ToolRegistry) {
    let ToolRouterParams {
        mcp_tools,
        deferred_mcp_tools,
        extension_tool_executors,
        dynamic_tools,
        activated_deferred_tools,
    } = params;
    let default_agent_type_description =
        crate::agent::role::spawn_tool_spec::build(&std::collections::BTreeMap::new());
    let context = CoreToolPlanContext {
        turn_context,
        mcp_tools: mcp_tools.as_deref(),
        deferred_mcp_tools: deferred_mcp_tools.as_deref(),
        extension_tool_executors: &extension_tool_executors,
        dynamic_tools,
        default_agent_type_description: &default_agent_type_description,
        wait_agent_timeouts: wait_agent_timeout_options(turn_context),
    };
    let mut planned_tools = PlannedTools::default();
    add_tool_sources(&context, &mut planned_tools);
    if universal_deferred_tools_enabled(turn_context) {
        apply_two_tier_deferred_exposure(&mut planned_tools);
    }
    append_tool_search_executor(&context, &mut planned_tools);
    prepend_code_mode_executors(&context, &mut planned_tools);
    build_model_visible_specs_and_registry(turn_context, planned_tools, activated_deferred_tools)
}

fn build_model_visible_specs_and_registry(
    turn_context: &TurnContext,
    planned_tools: PlannedTools,
    activated_deferred_tools: &[ToolName],
) -> (Vec<ToolSpec>, ToolRegistry) {
    let PlannedTools {
        runtimes,
        hosted_specs,
    } = planned_tools;
    let mut specs = Vec::new();
    let mut seen_tool_names = HashSet::new();
    let mut deferred_by_name = std::collections::HashMap::<ToolName, &PlannedRuntime>::new();
    for runtime in &runtimes {
        let tool_name = runtime.tool_name();
        if !seen_tool_names.insert(tool_name.clone()) {
            continue;
        }
        let exposure = runtime.exposure();
        if exposure.is_direct() && !is_hidden_by_code_mode_only(turn_context, &tool_name, exposure)
        {
            let spec = runtime.spec();
            specs.push(spec_for_model_request(
                turn_context,
                exposure,
                &tool_name,
                spec,
            ));
        } else if exposure == ToolExposure::Deferred {
            deferred_by_name.insert(tool_name, runtime);
        }
    }
    specs.extend(hosted_specs);
    // 已激活的按需工具按激活顺序追加在尾部，保证核心工具前缀字节稳定。
    if !activated_deferred_tools.is_empty() && universal_deferred_tools_enabled(turn_context) {
        let mut emitted_activated = HashSet::new();
        for tool_name in activated_deferred_tools {
            if !emitted_activated.insert(tool_name) {
                continue;
            }
            if let Some(runtime) = deferred_by_name.get(tool_name) {
                let spec = runtime.spec();
                specs.push(spec_for_model_request(
                    turn_context,
                    ToolExposure::Direct,
                    tool_name,
                    spec,
                ));
            }
        }
    }

    let registry = ToolRegistry::from_tools(runtimes);
    let model_visible_specs = merge_into_namespaces(specs)
        .into_iter()
        .filter(|spec| {
            namespace_tools_enabled(turn_context) || !matches!(spec, ToolSpec::Namespace(_))
        })
        .collect();

    (model_visible_specs, registry)
}

fn spec_for_model_request(
    turn_context: &TurnContext,
    exposure: ToolExposure,
    tool_name: &ToolName,
    spec: ToolSpec,
) -> ToolSpec {
    if matches!(
        turn_context.tool_mode,
        ToolMode::CodeMode | ToolMode::CodeModeOnly
    ) && exposure != ToolExposure::DirectModelOnly
        && !is_excluded_from_code_mode(turn_context, tool_name)
        && wai_code_mode::is_code_mode_nested_tool(spec.name())
    {
        let augmented = wai_tools::augment_tool_spec_for_code_mode(spec);
        maybe_append_computer_code_first_guidance(turn_context, tool_name, augmented)
    } else {
        spec
    }
}

/// code-first 生效时把「变更类动作必须经 exec」写进 computer 描述——宣告、执行器
/// 拦截、错误自纠三层同一份政策。
fn maybe_append_computer_code_first_guidance(
    turn_context: &TurnContext,
    tool_name: &ToolName,
    mut spec: ToolSpec,
) -> ToolSpec {
    const GUIDANCE: &str = "\n\nCODE-FIRST (active): every state-changing action (click / set_value / type_text / press_key / scroll / select_text / perform_secondary_action / drag / select_menu / window, and any batch containing one) must be issued from inside an `exec` program via `await tools.computer({...})` — even a single action; direct calls to them are rejected with a rewrite hint. Observation actions (get_app_state / list_apps / find_elements / inspect_element / zoom / wait) remain directly callable: look first, then act in ONE `exec` program — chain the whole sequence there, branch on each action's returned `effect` (`changed` / `unchanged` / `unobserved`, with `changes` and the delivery `path`), confirm outcomes that matter via the get_app_state diff (structured `elements` array in the returned object), and retry with scroll when a target is missing. Prefer an `exec` loop over `batch`: batch runs a blind fixed list, while a program can branch on intermediate results.";
    if tool_name.namespace.is_none()
        && tool_name.name.as_str() == "computer"
        && turn_context.config.code_mode.computer_code_first
        && let ToolSpec::Function(tool) = &mut spec
    {
        tool.description.push_str(GUIDANCE);
    }
    spec
}

fn hosted_model_tool_specs(context: &CoreToolPlanContext<'_>) -> Vec<ToolSpec> {
    let turn_context = context.turn_context;
    // Responses Lite accepts schemas for client-executed tools, not hosted Responses tools.
    // A read-only turn gets neither search nor image generation.
    if turn_context.model_info.use_responses_lite || turn_context.read_only_tools {
        return Vec::new();
    }

    let mut specs = Vec::new();
    let standalone_web_search_available = standalone_web_search_enabled(turn_context)
        && context
            .extension_tool_executors
            .iter()
            .any(|executor| executor.tool_name() == ToolName::plain(WEB_SEARCH_TOOL_NAME));
    // `Some(Cached/Live/Disabled)` are the options for mode when standalone search is unavailable
    // and the provider supports hosted search. `None` prevents emitting a hosted search tool.
    let web_search_mode = (!standalone_web_search_available
        && hosted_web_search_supported(turn_context))
    .then_some(turn_context.config.web_search_mode.value());
    let web_search_config = web_search_mode
        .as_ref()
        .and(turn_context.config.web_search_config.as_ref());
    if let Some(hosted_web_search_tool) = create_web_search_tool(WebSearchToolOptions {
        web_search_mode,
        web_search_config,
        web_search_tool_type: turn_context.model_info.web_search_tool_type,
    }) {
        specs.push(hosted_web_search_tool);
    }
    // TODO: Remove hosted image generation once the standalone extension is ready.
    if image_generation_tool_enabled(turn_context)
        && !standalone_image_generation_available(turn_context, context.extension_tool_executors)
        && !configured_image_generation_available(context.extension_tool_executors)
    {
        specs.push(create_image_generation_tool("png"));
    }
    specs
}

/// `tool_search`（以及据此把 MCP 等工具「延迟」到搜索后才暴露）只有 Responses 协议能表达。
/// 其余 wire 的序列化器发不出 `tool_search`，若仍按模型能力位开启，被延迟的工具就再也
/// 到不了模型面前（gpt 系 slug 经 chat wire 时尤甚），故非 Responses wire 一律关闭。
pub(crate) fn search_tool_enabled(turn_context: &TurnContext) -> bool {
    turn_context.model_info.supports_search_tool
        && turn_context.provider.info().wire_api == WireApi::Responses
}

/// 全协议两层按需加载仅在直调模式生效，开启 Code Mode 时由 `exec` 接管。
pub(crate) fn universal_deferred_tools_enabled(turn_context: &TurnContext) -> bool {
    turn_context
        .features
        .get()
        .enabled(Feature::DeferredToolLoading)
        && turn_context.tool_mode == ToolMode::Direct
}

fn is_deferred_in_two_tier(tool_name: &ToolName) -> bool {
    if let Some(ns) = tool_name.namespace.as_deref() {
        let is_waisland_wiki = ns.ends_with("waisland")
            && matches!(
                tool_name.name.as_str(),
                "wiki_search" | "wiki_read" | "wiki_submit"
            );
        return !is_waisland_wiki;
    }

    !matches!(
        tool_name.name.as_str(),
        "exec_command"
            | "write_stdin"
            | "wait_for"
            | "exec_stop"
            | "shell"
            | "shell_command"
            | "local_shell"
            | "apply_patch"
            | "update_plan"
            | "request_user_input"
            | "request_permissions"
            | "view_image"
            | "send_image"
            | "web_search"
            | "test_sync_tool"
            | "remember"
            | "recall"
            | "tell_user"
            | "ticket_open"
            | "ticket_list"
            | "session_memory_read"
            | "session_memory_note"
            | "session_memory_organize"
            | "ticket_report"
            | "ticket_handback"
            | "tool_search"
    )
}

fn apply_two_tier_deferred_exposure(planned_tools: &mut PlannedTools) {
    for runtime in &mut planned_tools.runtimes {
        if runtime.exposure().is_direct() && is_deferred_in_two_tier(&runtime.tool_name()) {
            let current = Arc::clone(runtime);
            *runtime = override_tool_exposure(current, ToolExposure::Deferred);
        }
    }
}

fn capability_metadata_for_deferred(tool_name: &ToolName) -> (ToolSearchSourceInfo, &'static str) {
    let name = tool_name.name.as_str();
    if name == "computer" || name.starts_with("ax_wake_") {
        return (
            ToolSearchSourceInfo {
                name: "computer & ax_wake".to_string(),
                description: Some(
                    "macOS desktop GUI control (`computer`) and Electron/Chrome accessibility wake-up (`ax_wake_*`)."
                        .to_string(),
                ),
            },
            "computer desktop gui screen ui accessibility ax_wake 桌面 屏幕 操控 点击 截图 无障碍 唤醒",
        );
    }
    if name.starts_with("browser_") {
        return (
            ToolSearchSourceInfo {
                name: "browser".to_string(),
                description: Some("Built-in Chromium browser tabs and page interaction (`browser_*`).".to_string()),
            },
            "browser web tab page url chromium 内置浏览器 浏览器 网页 标签",
        );
    }
    if name.starts_with("jobs_") {
        return (
            ToolSearchSourceInfo {
                name: "jobs".to_string(),
                description: Some("Recurring and scheduled background jobs (`jobs_*`).".to_string()),
            },
            "jobs schedule cron timer recurring 定时任务 周期任务 调度",
        );
    }
    if name.starts_with("terminal_") {
        return (
            ToolSearchSourceInfo {
                name: "terminal".to_string(),
                description: Some("Interactive terminal tabs in the desktop panel (`terminal_*`).".to_string()),
            },
            "terminal pty shell tab 终端 标签",
        );
    }
    if name.starts_with("space_") {
        return (
            ToolSearchSourceInfo {
                name: "spaces".to_string(),
                description: Some("Local Spaces web apps and pages (`space_*`).".to_string()),
            },
            "space spaces web app page 空间 页面",
        );
    }
    if name.starts_with("credential_") {
        return (
            ToolSearchSourceInfo {
                name: "credentials".to_string(),
                description: Some("Keychain credential vault lookup and storage (`credential_*`).".to_string()),
            },
            "credential credentials password secret key vault 凭证 密码 账号 密钥",
        );
    }
    if matches!(
        name,
        "teach_mode" | "save_skill" | "note_skill_run" | "skill_revise"
    ) {
        return (
            ToolSearchSourceInfo {
                name: "skills".to_string(),
                description: Some("Skill teaching, creation, and revision (`teach_mode`, `save_skill`, `skill_revise`).".to_string()),
            },
            "skill skills teach playbook revise 技能 教学 修订",
        );
    }
    if matches!(name, "memory_history" | "wiki_status" | "wiki_withdraw") {
        return (
            ToolSearchSourceInfo {
                name: "memory & wiki admin".to_string(),
                description: Some("Profile history and wiki submission status/withdrawal (`memory_history`, `wiki_status`, `wiki_withdraw`).".to_string()),
            },
            "memory history wiki status withdraw 记忆历史 知识库状态 撤回",
        );
    }
    if matches!(name, "list_sidechats" | "read_sidechat") {
        return (
            ToolSearchSourceInfo {
                name: "sidechats".to_string(),
                description: Some("Inspect other sidechat threads (`list_sidechats`, `read_sidechat`).".to_string()),
            },
            "sidechat sidechats chat history 侧聊 对话",
        );
    }
    if matches!(name, "ticket_send" | "ticket_read" | "ticket_end") {
        return (
            ToolSearchSourceInfo {
                name: "tickets".to_string(),
                description: Some("Follow up, read, or close bot tickets (`ticket_send`, `ticket_read`, `ticket_end`).".to_string()),
            },
            "ticket tickets bot followup 工单",
        );
    }
    if matches!(
        name,
        "spawn_agent"
            | "send_message"
            | "followup_task"
            | "wait_agent"
            | "close_agent"
            | "list_agents"
            | "send_input"
            | "resume_agent"
    ) {
        return (
            ToolSearchSourceInfo {
                name: "multi_agent".to_string(),
                description: Some("Spawn and coordinate sub-agents (`spawn_agent`, `send_message`, `wait_agent`, etc.).".to_string()),
            },
            "agent subagent spawn multi_agent collab 子代理 多代理 协作",
        );
    }
    if matches!(
        name,
        "list_calendars"
            | "list_events"
            | "add_event"
            | "update_event"
            | "delete_event"
            | "list_reminders"
            | "add_reminder"
            | "update_reminder"
            | "complete_reminders"
            | "delete_reminders"
    ) {
        return (
            ToolSearchSourceInfo {
                name: "calendar & reminders".to_string(),
                description: Some("Native macOS EventKit calendars and reminders (`list_events`, `add_reminder`, etc.).".to_string()),
            },
            "calendar event reminder schedule eventkit 日历 日程 提醒 事项",
        );
    }
    if name.starts_with("ablesci_") {
        return (
            ToolSearchSourceInfo {
                name: "ablesci".to_string(),
                description: Some("AbleSci literature assistance and sign-in (`ablesci_*`).".to_string()),
            },
            "ablesci paper literature doi 科研通 论文 文献 互助 签到",
        );
    }
    if name == CONFIGURED_IMAGE_GEN_TOOL_NAME
        || name == IMAGEGEN_TOOL_NAME
        || tool_name.namespace.as_deref() == Some(IMAGE_GEN_NAMESPACE)
    {
        return (
            ToolSearchSourceInfo {
                name: "image_gen".to_string(),
                description: Some("Generate or edit images (`generate_image`).".to_string()),
            },
            "image imagegen generate_image generate draw picture nano banana 生图 画图 图片",
        );
    }
    if matches!(
        name,
        "list_mcp_resources" | "list_mcp_resource_templates" | "read_mcp_resource"
    ) {
        return (
            ToolSearchSourceInfo {
                name: "mcp_resources".to_string(),
                description: Some("List and read MCP server resources.".to_string()),
            },
            "mcp resource template 资源",
        );
    }
    let source_name = tool_name
        .namespace
        .as_deref()
        .map(|ns| ns.strip_prefix("mcp__").unwrap_or(ns))
        .unwrap_or("other");
    (
        ToolSearchSourceInfo {
            name: format!("mcp:{source_name}"),
            description: Some(format!("External MCP tools from `{source_name}`.")),
        },
        "mcp external tool",
    )
}

fn short_spec_summary(spec: &ToolSpec) -> String {
    let raw = match spec {
        ToolSpec::Function(tool) => tool.description.as_str(),
        ToolSpec::Namespace(ns) => ns
            .tools
            .first()
            .map(|ResponsesApiNamespaceTool::Function(tool)| tool.description.as_str())
            .unwrap_or(ns.description.as_str()),
        ToolSpec::Freeform(tool) => tool.description.as_str(),
        ToolSpec::ToolSearch { description, .. } => description.as_str(),
        ToolSpec::WebSearch { .. } => "Web search",
        ToolSpec::ImageGeneration { .. } => "Image generation",
    };
    let first_line = raw.lines().find(|line| !line.trim().is_empty()).unwrap_or("").trim();
    const MAX_CHARS: usize = 120;
    if first_line.chars().count() <= MAX_CHARS {
        first_line.to_string()
    } else {
        let truncated: String = first_line.chars().take(MAX_CHARS).collect();
        format!("{truncated}...")
    }
}

fn namespace_tools_enabled(turn_context: &TurnContext) -> bool {
    turn_context.provider.capabilities().namespace_tools
}

fn multi_agent_v2_enabled(turn_context: &TurnContext) -> bool {
    turn_context.multi_agent_version == MultiAgentVersion::V2
}

fn collab_tools_enabled(turn_context: &TurnContext) -> bool {
    match turn_context.multi_agent_version {
        MultiAgentVersion::Disabled => false,
        MultiAgentVersion::V1 => !exceeds_thread_spawn_depth_limit(
            next_thread_spawn_depth(&turn_context.session_source),
            turn_context.config.agent_max_depth,
        ),
        MultiAgentVersion::V2 => true,
    }
}

fn agent_jobs_tools_enabled(turn_context: &TurnContext) -> bool {
    turn_context.features.get().enabled(Feature::SpawnCsv) && collab_tools_enabled(turn_context)
}

fn agent_jobs_worker_tools_enabled(turn_context: &TurnContext) -> bool {
    agent_jobs_tools_enabled(turn_context)
        && matches!(
            &turn_context.session_source,
            SessionSource::SubAgent(SubAgentSource::Other(label))
                if label.starts_with("agent_job:")
        )
}

fn image_generation_tool_enabled(turn_context: &TurnContext) -> bool {
    image_generation_runtime_enabled(turn_context)
        && turn_context
            .features
            .get()
            .enabled(Feature::ImageGeneration)
}

/// Whether the active provider is eligible to generate images. The official
/// OpenAI path requires the Codex/ChatGPT backend auth; a **custom OpenAI-
/// compatible provider** (a local Responses-API gateway — e.g. the one Waisland
/// points wai at) brings its own provider + auth and is eligible too. Without
/// this second arm, image generation is silently disabled for every non-official
/// provider — the inherited fork-from-Codex default that blocked gpt-image-2 on
/// a self-hosted endpoint. `capabilities().image_generation` is still honored, so
/// a provider can opt out.
fn image_generation_provider_eligible(turn_context: &TurnContext) -> bool {
    let codex_backend = turn_context
        .auth_manager
        .as_deref()
        .is_some_and(AuthManager::current_auth_uses_codex_backend);
    codex_backend || is_custom_openai_compatible_provider(turn_context)
}

/// A non-official provider that still speaks the OpenAI Responses wire API — i.e.
/// a self-hosted/proxy gateway. Used to widen OpenAI-only feature gates without
/// touching the official path (`is_openai()` stays the discriminator there).
fn is_custom_openai_compatible_provider(turn_context: &TurnContext) -> bool {
    let info = turn_context.provider.info();
    !info.is_openai() && info.wire_api == WireApi::Responses
}

fn image_generation_runtime_enabled(turn_context: &TurnContext) -> bool {
    image_generation_provider_eligible(turn_context)
        && turn_context.provider.capabilities().image_generation
        && turn_context
            .model_info
            .input_modalities
            .contains(&InputModality::Image)
}

fn standalone_image_generation_model_visible(turn_context: &TurnContext) -> bool {
    if !image_generation_runtime_enabled(turn_context) || !namespace_tools_enabled(turn_context) {
        return false;
    }

    if turn_context.model_info.use_responses_lite {
        return true;
    }

    // NB: deliberately NOT widened for custom OpenAI-compatible providers. The
    // standalone extension registers a user-defined `image_gen` tool namespace
    // that collides with a gateway already exposing its own `image_gen`. Those
    // providers fall through to the hosted `image_generation` tool instead (sent
    // when `image_generation_tool_enabled` && !standalone) — a tool type, not a
    // namespace, so no collision.
    turn_context.features.get().enabled(Feature::ImageGenExt)
}

fn standalone_image_generation_available(
    turn_context: &TurnContext,
    extension_tools: &[Arc<dyn ToolExecutor<ExtensionToolCall>>],
) -> bool {
    standalone_image_generation_model_visible(turn_context)
        && extension_tools.iter().any(|executor| {
            executor.tool_name() == ToolName::namespaced(IMAGE_GEN_NAMESPACE, IMAGEGEN_TOOL_NAME)
        })
}

fn configured_image_generation_available(
    extension_tools: &[Arc<dyn ToolExecutor<ExtensionToolCall>>],
) -> bool {
    extension_tools
        .iter()
        .any(|executor| executor.tool_name() == ToolName::plain(CONFIGURED_IMAGE_GEN_TOOL_NAME))
}

fn wait_agent_timeout_options(turn_context: &TurnContext) -> WaitAgentTimeoutOptions {
    if multi_agent_v2_enabled(turn_context) {
        return WaitAgentTimeoutOptions {
            default_timeout_ms: turn_context.config.multi_agent_v2.default_wait_timeout_ms,
            min_timeout_ms: turn_context.config.multi_agent_v2.min_wait_timeout_ms,
            max_timeout_ms: turn_context.config.multi_agent_v2.max_wait_timeout_ms,
        };
    }

    WaitAgentTimeoutOptions {
        default_timeout_ms: DEFAULT_WAIT_TIMEOUT_MS,
        min_timeout_ms: MIN_WAIT_TIMEOUT_MS,
        max_timeout_ms: MAX_WAIT_TIMEOUT_MS,
    }
}

fn max_concurrent_threads_per_session(turn_context: &TurnContext) -> Option<usize> {
    multi_agent_v2_enabled(turn_context).then_some(
        turn_context
            .config
            .multi_agent_v2
            .max_concurrent_threads_per_session,
    )
}

fn agent_type_description(
    turn_context: &TurnContext,
    default_agent_type_description: &str,
) -> String {
    let agent_type_description =
        crate::agent::role::spawn_tool_spec::build(&turn_context.config.agent_roles);
    if agent_type_description.is_empty() {
        default_agent_type_description.to_string()
    } else {
        agent_type_description
    }
}

fn is_hidden_by_code_mode_only(
    turn_context: &TurnContext,
    tool_name: &ToolName,
    exposure: ToolExposure,
) -> bool {
    turn_context.tool_mode == ToolMode::CodeModeOnly
        && exposure != ToolExposure::DirectModelOnly
        && wai_code_mode::is_code_mode_nested_tool(&wai_tools::code_mode_name_for_tool_name(
            tool_name,
        ))
}

fn is_excluded_from_code_mode(turn_context: &TurnContext, tool_name: &ToolName) -> bool {
    tool_name.namespace.as_ref().is_some_and(|namespace| {
        turn_context
            .config
            .code_mode
            .excluded_tool_namespaces
            .contains(namespace)
    })
}

fn build_code_mode_executors(
    turn_context: &TurnContext,
    executors: &[Arc<dyn CoreToolRuntime>],
) -> Vec<Arc<dyn CoreToolRuntime>> {
    if !matches!(
        turn_context.tool_mode,
        ToolMode::CodeMode | ToolMode::CodeModeOnly
    ) {
        return vec![];
    }

    let mut code_mode_nested_tool_specs = Vec::new();
    let mut exec_prompt_tool_specs = Vec::new();
    let mut direct_only_tools = Vec::new();
    let mut deferred_tools_available = false;
    let deferred_tools_guidance_enabled = search_tool_enabled(turn_context);
    for executor in executors {
        let exposure = executor.exposure();
        if exposure == ToolExposure::DirectModelOnly {
            direct_only_tools.push(executor.tool_name().to_string());
            continue;
        }

        if exposure == ToolExposure::Hidden {
            continue;
        }

        if is_excluded_from_code_mode(turn_context, &executor.tool_name()) {
            continue;
        }

        let spec = executor.spec();

        if exposure == ToolExposure::Deferred {
            // Only show deferred-tool guidance when supported and an included spec is usable by code mode.
            deferred_tools_available |= deferred_tools_guidance_enabled
                && !collect_code_mode_exec_prompt_tool_definitions(std::iter::once(&spec))
                    .is_empty();
        } else {
            exec_prompt_tool_specs.push(spec.clone());
        }
        code_mode_nested_tool_specs.push(spec);
    }

    let namespace_descriptions = code_mode_namespace_descriptions(&exec_prompt_tool_specs);
    let mut enabled_tools =
        collect_code_mode_exec_prompt_tool_definitions(exec_prompt_tool_specs.iter());
    enabled_tools
        .sort_by(|left, right| compare_code_mode_tools(left, right, &namespace_descriptions));

    let exec_spec = create_code_mode_tool(
        &enabled_tools,
        &namespace_descriptions,
        turn_context.tool_mode == ToolMode::CodeModeOnly,
        deferred_tools_available,
    );
    let exec_spec = note_direct_only_tools(exec_spec, &direct_only_tools);
    // Anthropic 系:freeform 的 grammar 形态过不了它的 tools 校验,降级成函数工具。
    let exec_spec = if is_anthropic_family(&turn_context.model_info.slug) {
        downgrade_exec_tool_to_function(exec_spec)
    } else {
        exec_spec
    };

    vec![
        Arc::new(CodeModeExecuteHandler::new(
            exec_spec,
            code_mode_nested_tool_specs,
        )),
        Arc::new(CodeModeWaitHandler),
    ]
}

/// 不在 `tools` 上的工具在 exec 说明里点名:模型在脚本里调它们只会撞上 not a function,
/// 进而误以为本会话没有这个工具。
fn note_direct_only_tools(spec: ToolSpec, names: &[String]) -> ToolSpec {
    if names.is_empty() {
        return spec;
    }
    let note = format!(
        "\n- Not available on `tools` (call them directly as top-level tool calls instead): {}.",
        names.join(", ")
    );
    match spec {
        ToolSpec::Freeform(mut tool) => {
            tool.description.push_str(&note);
            ToolSpec::Freeform(tool)
        }
        ToolSpec::Function(mut tool) => {
            tool.description.push_str(&note);
            ToolSpec::Function(tool)
        }
        other => other,
    }
}

/// Anthropic 系模型(含经网关转发的自定义名)。判据与 models-manager 的上下文窗口
/// 兜底保持一致:slug 含 `claude`。
fn is_anthropic_family(slug: &str) -> bool {
    slug.to_ascii_lowercase().contains("claude")
}

fn merge_into_namespaces(specs: Vec<ToolSpec>) -> Vec<ToolSpec> {
    let mut merged_specs = Vec::with_capacity(specs.len());
    let mut namespace_indices = BTreeMap::<String, usize>::new();
    for spec in specs {
        match spec {
            ToolSpec::Namespace(mut namespace) => {
                if let Some(index) = namespace_indices.get(&namespace.name).copied() {
                    let ToolSpec::Namespace(existing_namespace) = &mut merged_specs[index] else {
                        unreachable!("namespace index must point to a namespace spec");
                    };
                    if existing_namespace.description.trim().is_empty()
                        && !namespace.description.trim().is_empty()
                    {
                        existing_namespace.description = namespace.description;
                    }
                    existing_namespace.tools.append(&mut namespace.tools);
                    continue;
                }

                namespace_indices.insert(namespace.name.clone(), merged_specs.len());
                merged_specs.push(ToolSpec::Namespace(namespace));
            }
            spec => merged_specs.push(spec),
        }
    }

    for spec in &mut merged_specs {
        let ToolSpec::Namespace(namespace) = spec else {
            continue;
        };

        namespace.tools.sort_by(|left, right| match (left, right) {
            (
                ResponsesApiNamespaceTool::Function(left),
                ResponsesApiNamespaceTool::Function(right),
            ) => left.name.cmp(&right.name),
        });

        if namespace.description.trim().is_empty() {
            namespace.description = default_namespace_description(&namespace.name);
        }
    }

    merged_specs
}

fn code_mode_namespace_descriptions(
    specs: &[ToolSpec],
) -> BTreeMap<String, wai_code_mode::ToolNamespaceDescription> {
    let mut namespace_descriptions = BTreeMap::new();
    for spec in specs {
        let ToolSpec::Namespace(namespace) = spec else {
            continue;
        };

        let entry = namespace_descriptions
            .entry(namespace.name.clone())
            .or_insert_with(|| wai_code_mode::ToolNamespaceDescription {
                name: namespace.name.clone(),
                description: namespace.description.clone(),
            });
        if entry.description.trim().is_empty() && !namespace.description.trim().is_empty() {
            entry.description = namespace.description.clone();
        }
    }
    namespace_descriptions
}

fn add_tool_sources(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    add_shell_tools(context, planned_tools);
    add_island_tools(context, planned_tools);
    add_mcp_resource_tools(context, planned_tools);
    add_core_utility_tools(context, planned_tools);
    add_collaboration_tools(context, planned_tools);
    add_mcp_runtime_tools(context, planned_tools);
    add_extension_tools(context, planned_tools);
    add_dynamic_tools(context, planned_tools);
    for spec in hosted_model_tool_specs(context) {
        planned_tools.add_hosted_spec(spec);
    }
}

/// 该模型能否真正使用服务端 hosted `web_search`：provider 能力位是上限，模型能力位是实际。
/// 经第三方网关时网关可能对个别模型剥离该工具，故必须两者同时成立。
fn hosted_web_search_supported(turn_context: &TurnContext) -> bool {
    turn_context.provider.capabilities().web_search
        && turn_context.model_info.supports_hosted_web_search
}

// Gemini 主轮混挂自定义函数与 googleSearch 会被拒绝或剥离，其自有搜索经扩展工具独立发起。
fn is_gemini_model(slug: &str) -> bool {
    slug.to_ascii_lowercase().contains("gemini")
}

// 配置了 Google 搜索 Key 或显式强制本地时优先走客户端工具，避免被 hosted 判定抢先。
fn local_web_search_overrides_hosted() -> bool {
    let google_key = std::env::var("WAI_WEB_SEARCH_GOOGLE_KEY").ok();
    let providers = std::env::var("WAI_WEB_SEARCH_PROVIDERS").ok();
    let force_local = std::env::var("WAI_WEB_SEARCH_FORCE_LOCAL").ok();
    should_override_hosted_web_search(
        google_key.as_deref(),
        providers.as_deref(),
        force_local.as_deref(),
    )
}

pub(crate) fn should_override_hosted_web_search(
    google_key: Option<&str>,
    providers: Option<&str>,
    force_local: Option<&str>,
) -> bool {
    if force_local
        .map(str::trim)
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
    {
        return true;
    }
    let has_google_key = google_key.is_some_and(|v| !v.trim().is_empty());
    if !has_google_key {
        return false;
    }
    match providers.map(str::trim).filter(|v| !v.is_empty()) {
        Some(order) => order
            .split(',')
            .any(|id| id.trim().eq_ignore_ascii_case("google")),
        None => true,
    }
}

/// 客户端 `web_search` 工具是否参与本轮，与 hosted 互斥。
/// 配有 Google 搜索或显式强制本地时优先覆盖 hosted，否则仅在模型不支持 hosted 时顶替。
fn standalone_web_search_enabled(turn_context: &TurnContext) -> bool {
    if local_web_search_overrides_hosted() {
        return true;
    }
    !hosted_web_search_supported(turn_context)
        && (turn_context.model_info.use_responses_lite
            || is_gemini_model(&turn_context.model_info.slug)
            || turn_context
                .features
                .get()
                .enabled(Feature::StandaloneWebSearch))
}

fn add_shell_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    let turn_context = context.turn_context;
    let features = turn_context.features.get();
    let environment_mode = turn_context.tool_environment_mode();
    if !environment_mode.has_environment() {
        return;
    }

    let allow_login_shell = turn_context.config.permissions.allow_login_shell;
    let exec_permission_approvals_enabled = features.enabled(Feature::ExecPermissionApprovals);
    let include_environment_id = matches!(environment_mode, ToolEnvironmentMode::Multiple);
    let shell_command_options = ShellCommandHandlerOptions {
        backend_config: shell_command_backend_for_features(features),
        allow_login_shell,
        exec_permission_approvals_enabled,
    };

    match shell_type_for_model_and_features(&turn_context.model_info, features) {
        ConfigShellToolType::UnifiedExec => {
            let exec_options = ExecCommandHandlerOptions {
                allow_login_shell,
                exec_permission_approvals_enabled,
                include_environment_id,
                include_shell_parameter: unified_exec_should_include_shell_parameter(turn_context),
            };
            planned_tools.add(ExecCommandHandler::new(exec_options));
            planned_tools.add(WriteStdinHandler);
            planned_tools.add(WaitForHandler::new(exec_options));
            planned_tools.add(ExecStopHandler);

            // Keep the legacy shell tool registered while unified exec is
            // model-visible.
            planned_tools.add_dispatch_only(ShellCommandHandler::new(shell_command_options));
        }
        ConfigShellToolType::Disabled => {}
        ConfigShellToolType::Default
        | ConfigShellToolType::Local
        | ConfigShellToolType::ShellCommand => {
            planned_tools.add(ShellCommandHandler::new(shell_command_options));
        }
    }
}

fn unified_exec_should_include_shell_parameter(turn_context: &TurnContext) -> bool {
    !matches!(
        &turn_context.unified_exec_shell_mode,
        UnifiedExecShellMode::ZshFork(_)
    )
}

fn add_mcp_resource_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    if context.mcp_tools.is_some() {
        planned_tools.add(ListMcpResourcesHandler);
        planned_tools.add(ListMcpResourceTemplatesHandler);
        planned_tools.add(ReadMcpResourceHandler);
    }
}

fn add_core_utility_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    let turn_context = context.turn_context;
    let features = turn_context.features.get();
    if features.enabled(Feature::ComputerTool) {
        planned_tools.add(ComputerHandler);
    }
    let environment_mode = turn_context.tool_environment_mode();

    // 纯文本后台回合（无执行环境且关闭协作指令）不挂 update_plan，保证 tools 为空。
    if environment_mode.has_environment() || turn_context.config.include_collaboration_mode_instructions {
        planned_tools.add(PlanHandler);
    }

    if turn_context.config.experimental_request_user_input_enabled {
        planned_tools.add(RequestUserInputHandler {
            available_modes: request_user_input_available_modes(features),
        });
    }

    if features.enabled(Feature::RequestPermissionsTool) {
        planned_tools.add(RequestPermissionsHandler);
    }

    if environment_mode.has_environment()
        && turn_context.model_info.apply_patch_tool_type.is_some()
    {
        let include_environment_id = matches!(environment_mode, ToolEnvironmentMode::Multiple);
        // apply_patch 同样是 freeform,Anthropic 系要降级(与 code_mode 的 exec 同因)。
        planned_tools.add(ApplyPatchHandler::new(
            include_environment_id,
            is_anthropic_family(&turn_context.model_info.slug),
        ));
    }

    if turn_context
        .model_info
        .experimental_supported_tools
        .iter()
        .any(|tool| tool == "test_sync_tool")
    {
        planned_tools.add(TestSyncHandler);
    }

    if environment_mode.has_environment() {
        let include_environment_id = matches!(environment_mode, ToolEnvironmentMode::Multiple);
        planned_tools.add(ViewImageHandler::new(ViewImageToolOptions {
            can_request_original_image_detail: can_request_original_image_detail(
                &turn_context.model_info,
            ),
            include_environment_id,
        }));
        // send_image:与 view_image 成对 —— 前者把图片发给用户在聊天 UI 内联查看
        // (不进模型上下文、纯文本模型也可用),后者把图片注入模型自己的上下文。
        planned_tools.add(SendImageHandler::new(SendImageToolOptions {
            include_environment_id,
        }));
    }
}

/// 岛内工具迁入内核的几组,每组一个开关;哪个会话开哪几组由岛在启动参数里决定。
fn add_island_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    use crate::tools::handlers::island_common::IslandGroup;
    use crate::tools::handlers::island_common::IslandToolDef;
    use crate::tools::handlers::island_common::IslandToolHandler;
    use crate::tools::handlers::island_common::parse_defs;
    use crate::tools::handlers::island_credentials;
    use crate::tools::handlers::island_forwarded;
    use crate::tools::handlers::island_jobs;
    use crate::tools::handlers::island_memory;
    use crate::tools::handlers::island_notify;
    use crate::tools::handlers::island_session_memory;
    use crate::tools::handlers::island_skills;
    use crate::tools::handlers::island_spaces;
    use std::sync::LazyLock;

    static MEMORY: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_memory::SPECS));
    static SKILLS: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_skills::SPECS));
    static JOBS: LazyLock<Vec<IslandToolDef>> = LazyLock::new(|| parse_defs(island_jobs::SPECS));
    static SIDECHATS: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_forwarded::SIDECHAT_SPECS));
    static SESSION_MEMORY: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_session_memory::SPECS));
    static TICKETS: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_forwarded::TICKET_SPECS));
    static BOT: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_forwarded::BOT_SPECS));
    static CREDENTIALS: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_credentials::SPECS));
    static BROWSER: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_forwarded::BROWSER_SPECS));
    static SPACES: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_spaces::SPECS));
    static TERMINAL: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_forwarded::TERMINAL_SPECS));
    static NOTIFY: LazyLock<Vec<IslandToolDef>> =
        LazyLock::new(|| parse_defs(island_notify::SPECS));

    let features = context.turn_context.features.get();
    type IslandGroupEntry<'a> = (Feature, &'a [IslandToolDef], fn() -> Arc<dyn IslandGroup>);
    let groups: [IslandGroupEntry<'_>; 12] = [
        (Feature::IslandMemory, &MEMORY, || {
            Arc::new(island_memory::IslandMemory)
        }),
        (Feature::IslandSkills, &SKILLS, || {
            Arc::new(island_skills::IslandSkills)
        }),
        (Feature::IslandJobs, &JOBS, || {
            Arc::new(island_jobs::IslandJobs::new())
        }),
        (Feature::IslandSidechats, &SIDECHATS, || {
            Arc::new(island_forwarded::IslandForwarded)
        }),
        (Feature::IslandSessionMemory, &SESSION_MEMORY, || {
            Arc::new(island_session_memory::IslandSessionMemory::new())
        }),
        (Feature::IslandTickets, &TICKETS, || {
            Arc::new(island_forwarded::IslandForwarded)
        }),
        (Feature::IslandBot, &BOT, || {
            Arc::new(island_forwarded::IslandForwarded)
        }),
        (Feature::IslandCredentials, &CREDENTIALS, || {
            Arc::new(island_credentials::IslandCredentials)
        }),
        (Feature::IslandBrowser, &BROWSER, || {
            Arc::new(island_forwarded::IslandForwarded)
        }),
        (Feature::IslandSpaces, &SPACES, || {
            Arc::new(island_spaces::IslandSpaces::new())
        }),
        (Feature::IslandTerminal, &TERMINAL, || {
            Arc::new(island_forwarded::IslandForwarded)
        }),
        (Feature::IslandNotify, &NOTIFY, || {
            Arc::new(island_notify::IslandNotify)
        }),
    ];
    for (feature, defs, group) in groups {
        if !features.enabled(feature) {
            continue;
        }
        for handler in IslandToolHandler::all(defs.to_vec(), group()) {
            planned_tools.add(handler);
        }
    }
}

fn add_collaboration_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    let turn_context = context.turn_context;
    if collab_tools_enabled(turn_context) {
        if multi_agent_v2_enabled(turn_context) {
            let exposure = if turn_context.config.multi_agent_v2.non_code_mode_only {
                ToolExposure::DirectModelOnly
            } else {
                ToolExposure::Direct
            };
            let tool_namespace = namespace_tools_enabled(turn_context)
                .then_some(turn_context.config.multi_agent_v2.tool_namespace.as_deref())
                .flatten();
            let agent_type_description =
                agent_type_description(turn_context, context.default_agent_type_description);
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(
                    SpawnAgentHandlerV2::new(SpawnAgentToolOptions {
                        available_models: turn_context.available_models.clone(),
                        agent_type_description,
                        hide_agent_type_model_reasoning: turn_context
                            .config
                            .multi_agent_v2
                            .hide_spawn_agent_metadata,
                        include_usage_hint: turn_context.config.multi_agent_v2.usage_hint_enabled,
                        usage_hint_text: turn_context.config.multi_agent_v2.usage_hint_text.clone(),
                        max_concurrent_threads_per_session: max_concurrent_threads_per_session(
                            turn_context,
                        ),
                    }),
                    tool_namespace,
                ),
                exposure,
            ));
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(SendMessageHandlerV2, tool_namespace),
                exposure,
            ));
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(FollowupTaskHandlerV2, tool_namespace),
                exposure,
            ));
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(
                    WaitAgentHandlerV2::new(context.wait_agent_timeouts),
                    tool_namespace,
                ),
                exposure,
            ));
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(CloseAgentHandlerV2, tool_namespace),
                exposure,
            ));
            planned_tools.add_arc(override_tool_exposure(
                multi_agent_v2_handler(ListAgentsHandlerV2, tool_namespace),
                exposure,
            ));
        } else {
            let agent_type_description =
                agent_type_description(turn_context, context.default_agent_type_description);
            let exposure =
                if search_tool_enabled(turn_context) && namespace_tools_enabled(turn_context) {
                    ToolExposure::Deferred
                } else {
                    ToolExposure::Direct
                };
            planned_tools.add_with_exposure(
                SpawnAgentHandler::new(SpawnAgentToolOptions {
                    available_models: turn_context.available_models.clone(),
                    agent_type_description,
                    hide_agent_type_model_reasoning: false,
                    include_usage_hint: turn_context.config.multi_agent_v2.usage_hint_enabled,
                    usage_hint_text: turn_context.config.multi_agent_v2.usage_hint_text.clone(),
                    max_concurrent_threads_per_session: max_concurrent_threads_per_session(
                        turn_context,
                    ),
                }),
                exposure,
            );
            planned_tools.add_with_exposure(SendInputHandler, exposure);
            planned_tools.add_with_exposure(ResumeAgentHandler, exposure);
            planned_tools
                .add_with_exposure(WaitAgentHandler::new(context.wait_agent_timeouts), exposure);
            planned_tools.add_with_exposure(CloseAgentHandler, exposure);
        }
    }

    if agent_jobs_tools_enabled(turn_context) {
        planned_tools.add(SpawnAgentsOnCsvHandler);
        if agent_jobs_worker_tools_enabled(turn_context) {
            planned_tools.add(ReportAgentJobResultHandler);
        }
    }
}

fn add_mcp_runtime_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    if let Some(mcp_tools) = context.mcp_tools {
        for tool in mcp_tools {
            match McpHandler::new(tool.clone()) {
                Ok(handler) => planned_tools.add(handler),
                Err(err) => warn!(
                    "Skipping MCP tool `{}`: failed to build tool spec: {err}",
                    tool.canonical_tool_name()
                ),
            }
        }
    }

    if let Some(deferred_mcp_tools) = context.deferred_mcp_tools {
        for tool in deferred_mcp_tools {
            match McpHandler::new(tool.clone()) {
                Ok(handler) => planned_tools.add_with_exposure(handler, ToolExposure::Deferred),
                Err(err) => warn!(
                    "Skipping deferred MCP tool `{}`: failed to build tool spec: {err}",
                    tool.canonical_tool_name()
                ),
            }
        }
    }
}

fn add_dynamic_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    for tool in context.dynamic_tools {
        let Some(handler) = DynamicToolHandler::new(tool) else {
            tracing::error!(
                "Failed to convert dynamic tool {:?} to OpenAI tool",
                tool.name
            );
            continue;
        };

        planned_tools.add(handler);
    }
}

fn add_extension_tools(context: &CoreToolPlanContext<'_>, planned_tools: &mut PlannedTools) {
    // Extension ToolContributor implementations are resolved into executors
    // before planning. Core only adapts those executors into its runtime set.
    append_extension_tool_executors(
        context.turn_context,
        context.extension_tool_executors,
        planned_tools,
    );
}

fn append_tool_search_executor(
    context: &CoreToolPlanContext<'_>,
    planned_tools: &mut PlannedTools,
) {
    let turn_context = context.turn_context;
    if universal_deferred_tools_enabled(turn_context) {
        let mut entries = Vec::new();
        let mut sources = Vec::new();
        for runtime in planned_tools.runtimes() {
            if runtime.exposure() != ToolExposure::Deferred {
                continue;
            }
            let tool_name = runtime.tool_name();
            let spec = runtime.spec();
            let (source_info, extra_keywords) = capability_metadata_for_deferred(&tool_name);
            let base_text = runtime
                .search_info()
                .map(|info| info.entry.search_text)
                .unwrap_or_else(|| default_tool_search_text(&tool_name, &spec));
            let display_name = tool_name.flattened_name();
            let summary = short_spec_summary(&spec);
            entries.push(UniversalSearchEntry {
                tool_name,
                display_name,
                summary,
                search_text: format!("{base_text} {extra_keywords}"),
            });
            sources.push(source_info);
        }
        if !entries.is_empty() {
            planned_tools.add(ToolSearchHandler::new_universal(entries, sources));
        }
        return;
    }

    if !(search_tool_enabled(turn_context) && namespace_tools_enabled(turn_context)) {
        return;
    }

    let search_infos = planned_tools
        .runtimes()
        .iter()
        .filter(|executor| executor.exposure() == ToolExposure::Deferred)
        .filter_map(|executor| executor.search_info())
        .collect::<Vec<_>>();
    if search_infos.is_empty() {
        return;
    }

    planned_tools.add(ToolSearchHandler::new(search_infos));
}

fn prepend_code_mode_executors(
    context: &CoreToolPlanContext<'_>,
    planned_tools: &mut PlannedTools,
) {
    let turn_context = context.turn_context;
    let code_mode_executors = build_code_mode_executors(turn_context, planned_tools.runtimes());
    planned_tools.runtimes.splice(0..0, code_mode_executors);
}

fn append_extension_tool_executors(
    turn_context: &TurnContext,
    executors: &[Arc<dyn ToolExecutor<ExtensionToolCall>>],
    planned_tools: &mut PlannedTools,
) {
    if executors.is_empty() {
        return;
    }

    let mut reserved_tool_names = planned_tools
        .runtimes()
        .iter()
        .map(|executor| executor.tool_name())
        .collect::<HashSet<_>>();
    if matches!(
        turn_context.tool_mode,
        ToolMode::CodeMode | ToolMode::CodeModeOnly
    ) {
        reserved_tool_names.insert(ToolName::plain(wai_code_mode::PUBLIC_TOOL_NAME));
        reserved_tool_names.insert(ToolName::plain(wai_code_mode::WAIT_TOOL_NAME));
    }
    if search_tool_enabled(turn_context)
        && namespace_tools_enabled(turn_context)
        && planned_tools
            .runtimes()
            .iter()
            .any(|executor| executor.exposure() == ToolExposure::Deferred)
    {
        reserved_tool_names.insert(ToolName::plain(TOOL_SEARCH_TOOL_NAME));
    }

    let standalone_web_search_enabled = standalone_web_search_enabled(turn_context);
    let web_search_mode_on = turn_context.config.web_search_mode.value() != WebSearchMode::Disabled;

    for executor in executors.iter().cloned() {
        let tool_name = executor.tool_name();
        if tool_name == ToolName::plain(WEB_SEARCH_TOOL_NAME)
            && (!standalone_web_search_enabled || !web_search_mode_on)
        {
            continue;
        }
        if tool_name == ToolName::namespaced(IMAGE_GEN_NAMESPACE, IMAGEGEN_TOOL_NAME)
            && !standalone_image_generation_model_visible(turn_context)
        {
            continue;
        }
        if !reserved_tool_names.insert(tool_name.clone()) {
            warn!("Skipping extension tool `{tool_name}`: tool already registered");
            continue;
        }
        planned_tools.add(ExtensionToolAdapter::new(executor));
    }
}

fn multi_agent_v2_handler(
    handler: impl CoreToolRuntime + 'static,
    namespace: Option<&str>,
) -> Arc<dyn CoreToolRuntime> {
    match namespace {
        Some(namespace) => Arc::new(MultiAgentV2NamespaceOverride {
            handler: Arc::new(handler),
            namespace: namespace.to_string(),
        }),
        None => Arc::new(handler),
    }
}

struct MultiAgentV2NamespaceOverride {
    handler: Arc<dyn CoreToolRuntime>,
    namespace: String,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for MultiAgentV2NamespaceOverride {
    fn tool_name(&self) -> ToolName {
        ToolName::namespaced(self.namespace.clone(), self.handler.tool_name().name)
    }

    fn spec(&self) -> ToolSpec {
        match self.handler.spec() {
            ToolSpec::Function(tool) => ToolSpec::Namespace(ResponsesApiNamespace {
                name: self.namespace.clone(),
                description: MULTI_AGENT_V2_NAMESPACE_DESCRIPTION.to_string(),
                tools: vec![ResponsesApiNamespaceTool::Function(tool)],
            }),
            spec => spec,
        }
    }

    fn exposure(&self) -> ToolExposure {
        self.handler.exposure()
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        self.handler.supports_parallel_tool_calls()
    }

    fn search_info(&self) -> Option<ToolSearchInfo> {
        self.handler.search_info()
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn ToolOutput>, wai_tools::FunctionCallError> {
        self.handler.handle(invocation).await
    }
}

impl CoreToolRuntime for MultiAgentV2NamespaceOverride {
    fn matches_kind(&self, payload: &crate::tools::context::ToolPayload) -> bool {
        self.handler.matches_kind(payload)
    }

    fn create_diff_consumer(
        &self,
    ) -> Option<Box<dyn crate::tools::registry::ToolArgumentDiffConsumer>> {
        self.handler.create_diff_consumer()
    }
}

fn compare_code_mode_tools(
    left: &wai_code_mode::ToolDefinition,
    right: &wai_code_mode::ToolDefinition,
    namespace_descriptions: &BTreeMap<String, wai_code_mode::ToolNamespaceDescription>,
) -> std::cmp::Ordering {
    let left_namespace = code_mode_namespace_name(left, namespace_descriptions);
    let right_namespace = code_mode_namespace_name(right, namespace_descriptions);

    left_namespace
        .cmp(&right_namespace)
        .then_with(|| left.tool_name.name.cmp(&right.tool_name.name))
        .then_with(|| left.name.cmp(&right.name))
}

fn code_mode_namespace_name<'a>(
    tool: &wai_code_mode::ToolDefinition,
    namespace_descriptions: &'a BTreeMap<String, wai_code_mode::ToolNamespaceDescription>,
) -> Option<&'a str> {
    tool.tool_name
        .namespace
        .as_ref()
        .and_then(|namespace| namespace_descriptions.get(namespace))
        .map(|namespace_description| namespace_description.name.as_str())
}

#[cfg(test)]
#[path = "spec_plan_tests.rs"]
mod tests;
