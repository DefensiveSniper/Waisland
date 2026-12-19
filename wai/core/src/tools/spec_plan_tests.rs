use std::collections::BTreeMap;
use std::sync::Arc;

use pretty_assertions::assert_eq;
use serde_json::json;
use wai_features::Feature;
use wai_login::AuthManager;
use wai_login::CodexAuth;
use wai_mcp::ToolInfo;
use wai_model_provider::create_model_provider;
use wai_protocol::config_types::WebSearchMode;
use wai_protocol::dynamic_tools::DynamicToolSpec;
use wai_protocol::openai_models::ApplyPatchToolType;
use wai_protocol::openai_models::ConfigShellToolType;
use wai_protocol::openai_models::InputModality;
use wai_protocol::openai_models::ToolMode;
use wai_protocol::openai_models::WebSearchToolType;
use wai_protocol::protocol::SessionSource;
use wai_protocol::protocol::SubAgentSource;
use wai_tools::ResponsesApiNamespaceTool;
use wai_tools::ResponsesApiTool;
use wai_tools::ToolCall as ExtensionToolCall;
use wai_tools::ToolExecutor;
use wai_tools::ToolExposure;
use wai_tools::ToolName;
use wai_tools::ToolOutput;
use wai_tools::ToolSpec;

use crate::session::tests::make_session_and_context;
use crate::session::turn_context::TurnContext;
use crate::tools::handlers::multi_agents_spec::MULTI_AGENT_V1_NAMESPACE;
use crate::tools::router::ToolRouter;
use crate::tools::router::ToolRouterParams;

#[derive(Default)]
struct ToolPlanInputs {
    mcp_tools: Option<Vec<ToolInfo>>,
    deferred_mcp_tools: Option<Vec<ToolInfo>>,
    extension_tool_executors: Vec<Arc<dyn ToolExecutor<ExtensionToolCall>>>,
    dynamic_tools: Vec<DynamicToolSpec>,
    activated_deferred_tools: Vec<ToolName>,
}

struct ToolPlanProbe {
    visible_specs: Vec<ToolSpec>,
    visible_names: Vec<String>,
    namespace_functions: BTreeMap<String, Vec<String>>,
    registered_names: Vec<String>,
    exposures: BTreeMap<String, ToolExposure>,
}

impl ToolPlanProbe {
    fn from_router(router: ToolRouter) -> Self {
        let visible_specs = router.model_visible_specs();
        let visible_names = visible_specs
            .iter()
            .map(|spec| spec.name().to_string())
            .collect::<Vec<_>>();
        let namespace_functions = visible_specs
            .iter()
            .filter_map(|spec| match spec {
                ToolSpec::Namespace(namespace) => Some((
                    namespace.name.clone(),
                    namespace
                        .tools
                        .iter()
                        .map(|tool| match tool {
                            ResponsesApiNamespaceTool::Function(tool) => tool.name.clone(),
                        })
                        .collect::<Vec<_>>(),
                )),
                ToolSpec::Function(_)
                | ToolSpec::ToolSearch { .. }
                | ToolSpec::ImageGeneration { .. }
                | ToolSpec::WebSearch { .. }
                | ToolSpec::Freeform(_) => None,
            })
            .collect::<BTreeMap<_, _>>();
        let registered_tool_names = router.registered_tool_names_for_test();
        let registered_names = registered_tool_names
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>();
        let exposures = registered_tool_names
            .iter()
            .filter_map(|name| {
                router
                    .tool_exposure_for_test(name)
                    .map(|exposure| (name.to_string(), exposure))
            })
            .collect::<BTreeMap<_, _>>();

        Self {
            visible_specs,
            visible_names,
            namespace_functions,
            registered_names,
            exposures,
        }
    }

    fn assert_visible_contains(&self, expected: &[&str]) {
        for name in expected {
            assert!(
                self.visible_names.iter().any(|visible| visible == name),
                "expected visible tool `{name}` in {:?}",
                self.visible_names
            );
        }
    }

    fn assert_visible_lacks(&self, expected_absent: &[&str]) {
        for name in expected_absent {
            assert!(
                !self.visible_names.iter().any(|visible| visible == name),
                "expected visible tool `{name}` to be absent from {:?}",
                self.visible_names
            );
        }
    }

    fn assert_registered_contains(&self, expected: &[&str]) {
        for name in expected {
            assert!(
                self.registered_names
                    .iter()
                    .any(|registered| registered == name),
                "expected registered tool `{name}` in {:?}",
                self.registered_names
            );
        }
    }

    fn assert_registered_lacks(&self, expected_absent: &[&str]) {
        for name in expected_absent {
            assert!(
                !self
                    .registered_names
                    .iter()
                    .any(|registered| registered == name),
                "expected registered tool `{name}` to be absent from {:?}",
                self.registered_names
            );
        }
    }

    fn namespace_function_names(&self, namespace: &str) -> &[String] {
        self.namespace_functions
            .get(namespace)
            .map_or(&[], Vec::as_slice)
    }

    fn visible_spec(&self, name: &str) -> &ToolSpec {
        self.visible_specs
            .iter()
            .find(|spec| spec.name() == name)
            .unwrap_or_else(|| panic!("expected visible spec `{name}` in {:?}", self.visible_names))
    }

    fn exposure(&self, name: &str) -> ToolExposure {
        *self
            .exposures
            .get(name)
            .unwrap_or_else(|| panic!("expected registered tool `{name}`"))
    }
}

async fn probe_with(
    configure_turn: impl FnOnce(&mut TurnContext),
    inputs: ToolPlanInputs,
) -> ToolPlanProbe {
    let (_session, mut turn) = make_session_and_context().await;
    configure_turn(&mut turn);
    let router = ToolRouter::from_turn_context(
        &turn,
        ToolRouterParams {
            mcp_tools: inputs.mcp_tools,
            deferred_mcp_tools: inputs.deferred_mcp_tools,
            extension_tool_executors: inputs.extension_tool_executors,
            dynamic_tools: inputs.dynamic_tools.as_slice(),
            activated_deferred_tools: inputs.activated_deferred_tools.as_slice(),
        },
    );
    ToolPlanProbe::from_router(router)
}

async fn probe(configure_turn: impl FnOnce(&mut TurnContext)) -> ToolPlanProbe {
    probe_with(configure_turn, ToolPlanInputs::default()).await
}

fn set_feature(turn: &mut TurnContext, feature: Feature, enabled: bool) {
    if enabled {
        turn.features
            .enable(feature)
            .expect("test feature should be enableable");
    } else {
        turn.features
            .disable(feature)
            .expect("test feature should be disableable");
    }

    let mut config = (*turn.config).clone();
    if enabled {
        config
            .features
            .enable(feature)
            .expect("test feature should be enableable in config");
    } else {
        config
            .features
            .disable(feature)
            .expect("test feature should be disableable in config");
    }
    turn.multi_agent_version = config.multi_agent_version_from_features();
    turn.config = Arc::new(config);
    turn.tool_mode = turn.model_info.tool_mode.unwrap_or_else(|| {
        if turn.config.features.enabled(Feature::CodeModeOnly) {
            ToolMode::CodeModeOnly
        } else if turn.config.features.enabled(Feature::CodeMode) {
            ToolMode::CodeMode
        } else {
            ToolMode::Direct
        }
    });
}

fn set_features(turn: &mut TurnContext, features: &[Feature]) {
    for feature in features {
        set_feature(turn, *feature, /*enabled*/ true);
    }
}

fn zsh_fork_config_for_spec_plan_tests() -> wai_tools::ZshForkConfig {
    let placeholder_exe = wai_utils_absolute_path::AbsolutePathBuf::try_from(
        std::env::current_exe().expect("current exe path"),
    )
    .expect("current exe should be absolute");

    // Spec planning only checks whether the shell mode is ZshFork. These paths
    // are never executed, so use a stable absolute placeholder instead of
    // depending on packaged zsh-fork artifacts in schema tests.
    wai_tools::ZshForkConfig {
        shell_zsh_path: placeholder_exe.clone(),
        main_execve_wrapper_exe: placeholder_exe,
    }
}

fn update_config(turn: &mut TurnContext, update: impl FnOnce(&mut crate::config::Config)) {
    let mut config = (*turn.config).clone();
    update(&mut config);
    turn.config = Arc::new(config);
}

fn set_web_search_mode(turn: &mut TurnContext, mode: WebSearchMode) {
    update_config(turn, |config| {
        config
            .web_search_mode
            .set(mode)
            .expect("test web search mode should be accepted");
    });
}

fn use_chatgpt_auth(turn: &mut TurnContext) {
    turn.auth_manager = Some(AuthManager::from_auth_for_testing(
        CodexAuth::create_dummy_chatgpt_auth_for_testing(),
    ));
    turn.provider = create_model_provider(
        turn.config.model_provider.clone(),
        turn.auth_manager.clone(),
    );
}

struct WebSearchExtensionTool;

#[async_trait::async_trait]
impl ToolExecutor<ExtensionToolCall> for WebSearchExtensionTool {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(wai_tools::WEB_SEARCH_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        ToolSpec::Function(ResponsesApiTool {
            name: wai_tools::WEB_SEARCH_TOOL_NAME.to_string(),
            description: "Test standalone web search tool.".to_string(),
            strict: false,
            defer_loading: None,
            parameters: wai_tools::JsonSchema::default(),
            output_schema: None,
        })
    }

    async fn handle(
        &self,
        _call: ExtensionToolCall,
    ) -> Result<Box<dyn ToolOutput>, wai_tools::FunctionCallError> {
        Ok(Box::new(wai_tools::JsonToolOutput::new(json!({}))))
    }
}

struct DeferredExtensionTool;

#[async_trait::async_trait]
impl ToolExecutor<ExtensionToolCall> for DeferredExtensionTool {
    fn tool_name(&self) -> ToolName {
        ToolName::plain("extension_echo")
    }

    fn spec(&self) -> ToolSpec {
        ToolSpec::Function(ResponsesApiTool {
            name: "extension_echo".to_string(),
            description: "Echoes arguments through an extension tool.".to_string(),
            strict: true,
            defer_loading: None,
            parameters: wai_tools::JsonSchema::object(
                BTreeMap::from([(
                    "message".to_string(),
                    wai_tools::JsonSchema::string(/*description*/ None),
                )]),
                Some(vec!["message".to_string()]),
                Some(false.into()),
            ),
            output_schema: None,
        })
    }

    fn exposure(&self) -> ToolExposure {
        ToolExposure::Deferred
    }

    async fn handle(
        &self,
        _call: ExtensionToolCall,
    ) -> Result<Box<dyn ToolOutput>, wai_tools::FunctionCallError> {
        panic!("spec planning should not execute extension tools")
    }
}

fn duplicate_primary_environment(turn: &mut TurnContext) {
    let mut second_environment = turn.environments.turn_environments[0].clone();
    second_environment.environment_id = "secondary".to_string();
    turn.environments.turn_environments.push(second_environment);
}

fn mcp_tool(server: &str, namespace: &str, name: &str) -> ToolInfo {
    ToolInfo {
        server_name: server.to_string(),
        supports_parallel_tool_calls: false,
        server_origin: None,
        callable_name: name.to_string(),
        callable_namespace: namespace.to_string(),
        namespace_description: Some(format!("Tools from {server}.")),
        tool: rmcp::model::Tool::new(
            name.to_string(),
            format!("{name} test tool"),
            Arc::new(rmcp::model::object(json!({
                "type": "object",
                "properties": {},
                "additionalProperties": false,
            }))),
        ),
        connector_id: None,
        connector_name: None,
    }
}

fn invalid_mcp_tool(server: &str, namespace: &str, name: &str) -> ToolInfo {
    let mut tool = mcp_tool(server, namespace, name);
    tool.tool.input_schema = Arc::new(rmcp::model::object(json!({
        "type": "null",
    })));
    tool
}

fn dynamic_tool(namespace: Option<&str>, name: &str, defer_loading: bool) -> DynamicToolSpec {
    DynamicToolSpec {
        namespace: namespace.map(str::to_string),
        name: name.to_string(),
        description: format!("{name} dynamic tool"),
        input_schema: json!({
            "type": "object",
            "properties": {},
            "additionalProperties": false,
        }),
        defer_loading,
    }
}

fn has_parameter(spec: &ToolSpec, parameter_name: &str) -> bool {
    serde_json::to_value(spec)
        .expect("tool spec should serialize")
        .pointer(&format!("/parameters/properties/{parameter_name}"))
        .is_some()
}

fn apply_patch_accepts_environment_id(spec: &ToolSpec) -> bool {
    match spec {
        ToolSpec::Freeform(tool) if tool.name == "apply_patch" => {
            tool.format.definition.contains("Environment ID")
        }
        _ => false,
    }
}

#[tokio::test]
async fn request_user_input_tool_respects_experimental_config_gate() {
    let enabled = probe(|_| {}).await;
    enabled.assert_visible_contains(&["request_user_input"]);
    enabled.assert_registered_contains(&["request_user_input"]);

    let disabled = probe(|turn| {
        update_config(turn, |config| {
            config.experimental_request_user_input_enabled = false;
        });
    })
    .await;
    disabled.assert_visible_lacks(&["request_user_input"]);
    disabled.assert_registered_lacks(&["request_user_input"]);
}

#[tokio::test]
async fn shell_family_registers_visible_unified_exec_and_hidden_legacy_shell() {
    let plan = probe(|turn| {
        set_features(turn, &[Feature::ShellTool, Feature::UnifiedExec]);
        set_feature(turn, Feature::ShellZshFork, /*enabled*/ false);
        turn.model_info.shell_type = ConfigShellToolType::ShellCommand;
    })
    .await;

    plan.assert_visible_contains(&["exec_command", "write_stdin"]);
    plan.assert_visible_lacks(&["shell_command"]);
    plan.assert_registered_contains(&["exec_command", "write_stdin", "shell_command"]);
    assert_eq!(plan.exposure("shell_command"), ToolExposure::Hidden);
    assert!(has_parameter(plan.visible_spec("exec_command"), "shell"));
}

#[tokio::test]
async fn shell_zsh_fork_stays_standalone_until_unified_exec_composition_is_enabled() {
    let standalone = probe(|turn| {
        set_features(turn, &[Feature::ShellTool, Feature::UnifiedExec]);
        set_feature(turn, Feature::ShellZshFork, /*enabled*/ true);
        set_feature(turn, Feature::UnifiedExecZshFork, /*enabled*/ false);
        turn.model_info.shell_type = ConfigShellToolType::ShellCommand;
    })
    .await;

    standalone.assert_visible_contains(&["shell_command"]);
    standalone.assert_visible_lacks(&["exec_command", "write_stdin"]);
    standalone.assert_registered_contains(&["shell_command"]);
    standalone.assert_registered_lacks(&["exec_command", "write_stdin"]);

    let composed = probe(|turn| {
        set_features(
            turn,
            &[
                Feature::ShellTool,
                Feature::UnifiedExec,
                Feature::ShellZshFork,
                Feature::UnifiedExecZshFork,
            ],
        );
        turn.model_info.shell_type = ConfigShellToolType::ShellCommand;
    })
    .await;

    if wai_utils_pty::conpty_supported() {
        composed.assert_visible_contains(&["exec_command", "write_stdin"]);
        composed.assert_visible_lacks(&["shell_command"]);
        composed.assert_registered_contains(&["exec_command", "write_stdin", "shell_command"]);
        assert_eq!(composed.exposure("shell_command"), ToolExposure::Hidden);
    } else {
        composed.assert_visible_contains(&["shell_command"]);
        composed.assert_visible_lacks(&["exec_command", "write_stdin"]);
    }
}

#[tokio::test]
async fn zsh_fork_unified_exec_hides_shell_parameter() {
    if !wai_utils_pty::conpty_supported() {
        return;
    }

    let plan = probe(|turn| {
        set_features(
            turn,
            &[
                Feature::ShellTool,
                Feature::UnifiedExec,
                Feature::ShellZshFork,
                Feature::UnifiedExecZshFork,
            ],
        );
        turn.unified_exec_shell_mode =
            wai_tools::UnifiedExecShellMode::ZshFork(zsh_fork_config_for_spec_plan_tests());
    })
    .await;

    plan.assert_visible_contains(&["exec_command", "write_stdin"]);
    assert!(!has_parameter(plan.visible_spec("exec_command"), "shell"));
}

#[tokio::test]
async fn environment_count_controls_environment_backed_tools() {
    let no_environment = probe(|turn| {
        turn.environments.turn_environments.clear();
        set_feature(turn, Feature::ShellTool, /*enabled*/ true);
        turn.model_info.apply_patch_tool_type = Some(ApplyPatchToolType::Freeform);
    })
    .await;
    no_environment.assert_visible_lacks(&[
        "shell_command",
        "exec_command",
        "apply_patch",
        "view_image",
    ]);
    no_environment.assert_registered_lacks(&[
        "shell_command",
        "exec_command",
        "apply_patch",
        "view_image",
    ]);

    let multiple_environments = probe(|turn| {
        duplicate_primary_environment(turn);
        set_feature(turn, Feature::ShellTool, /*enabled*/ true);
        set_feature(turn, Feature::UnifiedExec, /*enabled*/ true);
        turn.model_info.apply_patch_tool_type = Some(ApplyPatchToolType::Freeform);
    })
    .await;
    multiple_environments.assert_visible_contains(&["exec_command", "apply_patch", "view_image"]);
    assert!(has_parameter(
        multiple_environments.visible_spec("exec_command"),
        "environment_id"
    ));
    assert!(apply_patch_accepts_environment_id(
        multiple_environments.visible_spec("apply_patch")
    ));
    assert!(has_parameter(
        multiple_environments.visible_spec("view_image"),
        "environment_id"
    ));
}

#[tokio::test]
async fn host_context_gates_agent_job_tools() {
    let normal_agent_job = probe(|turn| {
        set_feature(turn, Feature::SpawnCsv, /*enabled*/ true);
    })
    .await;
    normal_agent_job.assert_visible_contains(&["spawn_agents_on_csv"]);
    normal_agent_job.assert_visible_lacks(&["report_agent_job_result"]);

    let worker_agent_job = probe(|turn| {
        set_feature(turn, Feature::SpawnCsv, /*enabled*/ true);
        turn.session_source =
            SessionSource::SubAgent(SubAgentSource::Other("agent_job:42".to_string()));
    })
    .await;
    worker_agent_job.assert_visible_contains(&["spawn_agents_on_csv", "report_agent_job_result"]);
}

#[tokio::test]
async fn mcp_and_tool_search_follow_direct_and_deferred_tool_exposure() {
    let direct_mcp = probe_with(
        |_| {},
        ToolPlanInputs {
            mcp_tools: Some(vec![mcp_tool("direct", "mcp__direct", "lookup")]),
            ..ToolPlanInputs::default()
        },
    )
    .await;
    direct_mcp.assert_visible_contains(&[
        "list_mcp_resources",
        "list_mcp_resource_templates",
        "read_mcp_resource",
    ]);
    assert_eq!(
        direct_mcp.namespace_function_names("mcp__direct"),
        &["lookup".to_string()]
    );

    let searchable_mcp = ToolPlanInputs {
        deferred_mcp_tools: Some(vec![mcp_tool("searchable", "mcp__searchable", "lookup")]),
        ..ToolPlanInputs::default()
    };

    let missing_model_capability = probe_with(
        |turn| {
            turn.model_info.supports_search_tool = false;
        },
        ToolPlanInputs {
            deferred_mcp_tools: searchable_mcp.deferred_mcp_tools.clone(),
            ..ToolPlanInputs::default()
        },
    )
    .await;
    missing_model_capability.assert_visible_lacks(&["tool_search"]);

    let missing_deferred_tools = probe(|turn| {
        set_feature(turn, Feature::Collab, /*enabled*/ false);
        turn.model_info.supports_search_tool = true;
    })
    .await;
    missing_deferred_tools.assert_visible_lacks(&["tool_search"]);
    missing_deferred_tools.assert_visible_lacks(&[
        "list_mcp_resources",
        "list_mcp_resource_templates",
        "read_mcp_resource",
    ]);

    let enabled = probe_with(
        |turn| {
            turn.model_info.supports_search_tool = true;
        },
        searchable_mcp,
    )
    .await;
    enabled.assert_visible_contains(&["tool_search"]);
    enabled.assert_registered_contains(&[
        "tool_search",
        &ToolName::namespaced("mcp__searchable", "lookup").to_string(),
    ]);
}

#[tokio::test]
async fn deferred_extension_tools_are_discoverable_with_tool_search() {
    let plan = probe_with(
        |turn| {
            turn.model_info.supports_search_tool = true;
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(DeferredExtensionTool)],
            ..ToolPlanInputs::default()
        },
    )
    .await;

    plan.assert_visible_contains(&["tool_search"]);
    plan.assert_visible_lacks(&["extension_echo"]);
    plan.assert_registered_contains(&["extension_echo"]);
    assert_eq!(plan.exposure("extension_echo"), ToolExposure::Deferred);
}

#[tokio::test]
async fn invalid_mcp_tools_are_not_registered() {
    let plan = probe_with(
        |_| {},
        ToolPlanInputs {
            mcp_tools: Some(vec![invalid_mcp_tool("invalid", "mcp__invalid", "lookup")]),
            ..ToolPlanInputs::default()
        },
    )
    .await;

    plan.assert_visible_lacks(&["mcp__invalid"]);
    plan.assert_registered_lacks(&[&ToolName::namespaced("mcp__invalid", "lookup").to_string()]);
}

#[tokio::test]
async fn code_mode_only_exposes_code_executor_and_hides_nested_tools() {
    let input = ToolPlanInputs {
        dynamic_tools: vec![dynamic_tool(
            Some("codex_app"),
            "lookup",
            /*defer_loading*/ false,
        )],
        ..ToolPlanInputs::default()
    };
    let plain = probe_with(|_| {}, input).await;
    assert_eq!(
        plain.namespace_function_names("codex_app"),
        &["lookup".to_string()]
    );
    plain.assert_visible_lacks(&[
        wai_code_mode::PUBLIC_TOOL_NAME,
        wai_code_mode::WAIT_TOOL_NAME,
    ]);

    let code_mode_only = probe_with(
        |turn| {
            set_features(turn, &[Feature::CodeMode, Feature::CodeModeOnly]);
        },
        ToolPlanInputs {
            dynamic_tools: vec![dynamic_tool(
                Some("codex_app"),
                "lookup",
                /*defer_loading*/ false,
            )],
            ..ToolPlanInputs::default()
        },
    )
    .await;
    code_mode_only.assert_visible_contains(&[
        wai_code_mode::PUBLIC_TOOL_NAME,
        wai_code_mode::WAIT_TOOL_NAME,
    ]);
    assert_eq!(
        code_mode_only.namespace_function_names("codex_app"),
        Vec::<String>::new().as_slice()
    );
}

/// 单开 `code_mode`(不带 `code_mode_only`)时的工具面:代码执行器**加**进来,
/// 原有直调工具**全部保留**。这是准备真机启用前的形态基线。
#[tokio::test]
async fn code_mode_alone_adds_executor_without_hiding_direct_tools() {
    let inputs = || ToolPlanInputs {
        dynamic_tools: vec![dynamic_tool(
            Some("codex_app"),
            "lookup",
            /*defer_loading*/ false,
        )],
        ..ToolPlanInputs::default()
    };
    let direct = probe_with(|_| {}, inputs()).await;
    let code_mode = probe_with(|turn| set_features(turn, &[Feature::CodeMode]), inputs()).await;

    // 执行器进来了。
    code_mode.assert_visible_contains(&[
        wai_code_mode::PUBLIC_TOOL_NAME,
        wai_code_mode::WAIT_TOOL_NAME,
    ]);
    // 关键差别:与 code_mode_only 不同,嵌套工具仍然直调可见,不会被摘掉。
    assert_eq!(
        code_mode.namespace_function_names("codex_app"),
        &["lookup".to_string()]
    );
    for name in &direct.visible_names {
        assert!(
            code_mode.visible_names.contains(name),
            "单开 code_mode 不应摘掉任何直调工具,但 `{name}` 不见了"
        );
    }
    // 描述是**追加** TS 声明而非替换 —— 各工具调过的描述文案不会被 code_mode 覆盖。
    let bytes = |p: &ToolPlanProbe| -> usize {
        p.visible_specs
            .iter()
            .map(|s| match s {
                ToolSpec::Function(t) => t.description.len(),
                ToolSpec::Freeform(t) => t.description.len(),
                _ => 0,
            })
            .sum()
    };
    assert!(
        bytes(&code_mode) > bytes(&direct),
        "code_mode 应给每个工具追加 exec 声明,总描述字节应变大"
    );
}

/// Anthropic 系必须把 exec 降级成函数工具:freeform 的 grammar 形态经网关透传成
/// Anthropic 的 `type:"custom"` 会缺 `input_schema`,上游直接 400(2026-08-05 实测)。
#[tokio::test]
async fn code_mode_exec_downgrades_to_function_for_anthropic_models() {
    let claude = probe_with(
        |turn| {
            let mut info = turn.model_info.clone();
            info.slug = "claude-sonnet-5".to_string();
            turn.model_info = info;
            set_features(turn, &[Feature::CodeMode]);
        },
        ToolPlanInputs::default(),
    )
    .await;
    let ToolSpec::Function(exec) = claude.visible_spec(wai_code_mode::PUBLIC_TOOL_NAME) else {
        panic!("claude 系的 exec 应降级为函数工具");
    };
    let params = serde_json::to_value(&exec.parameters).expect("schema serializes");
    assert_eq!(params["properties"]["input"]["type"], "string");
    assert_eq!(params["required"][0], "input");

    // 非 Anthropic 系保持原生 freeform(grammar)形态。
    let other = probe_with(
        |turn| set_features(turn, &[Feature::CodeMode]),
        ToolPlanInputs::default(),
    )
    .await;
    assert!(
        matches!(
            other.visible_spec(wai_code_mode::PUBLIC_TOOL_NAME),
            ToolSpec::Freeform(_)
        ),
        "非 Anthropic 系不该被降级"
    );
}

/// `apply_patch` 与 exec 同因同修:它也是 freeform,而 models.json 里的 Claude 系
/// 都带 `apply_patch_tool_type: freeform`。
#[tokio::test]
async fn apply_patch_downgrades_to_function_for_anthropic_models() {
    let with_slug = |slug: &'static str| async move {
        probe_with(
            |turn| {
                let mut info = turn.model_info.clone();
                info.slug = slug.to_string();
                info.apply_patch_tool_type = Some(ApplyPatchToolType::Freeform);
                turn.model_info = info;
            },
            ToolPlanInputs::default(),
        )
        .await
    };

    let claude = with_slug("claude-sonnet-5").await;
    let ToolSpec::Function(patch) = claude.visible_spec("apply_patch") else {
        panic!("claude 系的 apply_patch 应降级为函数工具");
    };
    let params = serde_json::to_value(&patch.parameters).expect("schema serializes");
    assert_eq!(params["properties"]["input"]["type"], "string");

    let gpt = with_slug("gpt-5.5").await;
    assert!(
        matches!(gpt.visible_spec("apply_patch"), ToolSpec::Freeform(_)),
        "非 Anthropic 系的 apply_patch 应保持 freeform"
    );
}

#[tokio::test]
async fn excluded_deferred_namespaces_do_not_enable_nested_tool_guidance() {
    let plan = probe_with(
        |turn| {
            set_features(turn, &[Feature::CodeMode, Feature::CodeModeOnly]);
            set_feature(turn, Feature::Collab, /*enabled*/ false);
            turn.model_info.supports_search_tool = true;
            update_config(turn, |config| {
                config.code_mode.excluded_tool_namespaces = vec!["excluded".to_string()];
            });
        },
        ToolPlanInputs {
            dynamic_tools: vec![dynamic_tool(
                Some("excluded"),
                "lookup",
                /*defer_loading*/ true,
            )],
            ..ToolPlanInputs::default()
        },
    )
    .await;

    let ToolSpec::Freeform(exec) = plan.visible_spec(wai_code_mode::PUBLIC_TOOL_NAME) else {
        panic!("expected code mode exec tool");
    };
    assert!(
        !exec
            .description
            .contains("Some deferred nested tools may be omitted")
    );
    plan.assert_registered_contains(&[
        &ToolName::namespaced("excluded", "lookup").to_string(),
        "tool_search",
    ]);
}

#[tokio::test]
async fn multi_agent_feature_selects_one_agent_tool_family() {
    // 本测试只验证 agent 工具族选择；关掉 tool_search 以免 namespace 被延迟加载藏起。
    let v1 = probe(|turn| {
        set_feature(turn, Feature::Collab, /*enabled*/ true);
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ false);
        turn.model_info.supports_search_tool = false;
    })
    .await;
    v1.assert_visible_contains(&[MULTI_AGENT_V1_NAMESPACE]);
    v1.assert_visible_lacks(&[
        "spawn_agent",
        "send_input",
        "resume_agent",
        "wait_agent",
        "close_agent",
        "send_message",
        "followup_task",
        "assign_task",
        "list_agents",
    ]);
    assert_eq!(
        v1.namespace_function_names(MULTI_AGENT_V1_NAMESPACE),
        &[
            "close_agent".to_string(),
            "resume_agent".to_string(),
            "send_input".to_string(),
            "spawn_agent".to_string(),
            "wait_agent".to_string(),
        ]
    );
    let ToolSpec::Namespace(namespace) = v1.visible_spec(MULTI_AGENT_V1_NAMESPACE) else {
        panic!("expected v1 multi-agent namespace");
    };
    let Some(ResponsesApiNamespaceTool::Function(spawn_agent)) =
        namespace.tools.iter().find(|tool| {
            matches!(
                tool,
                ResponsesApiNamespaceTool::Function(tool) if tool.name == "spawn_agent"
            )
        })
    else {
        panic!("expected v1 spawn_agent function");
    };
    let properties = spawn_agent
        .parameters
        .properties
        .as_ref()
        .expect("spawn_agent should use object params");
    for property in ["agent_type", "model", "reasoning_effort", "service_tier"] {
        assert!(
            properties.contains_key(property),
            "expected v1 spawn_agent to expose `{property}`"
        );
    }

    let v2 = probe(|turn| {
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ true);
        update_config(turn, |config| {
            config.multi_agent_v2.max_concurrent_threads_per_session = 17;
        });
    })
    .await;
    v2.assert_visible_contains(&[
        "spawn_agent",
        "send_message",
        "followup_task",
        "wait_agent",
        "close_agent",
        "list_agents",
    ]);
    v2.assert_visible_lacks(&["send_input", "resume_agent", "assign_task"]);
    let spawn_agent_description = match v2.visible_spec("spawn_agent") {
        ToolSpec::Function(tool) => tool.description.as_str(),
        other => panic!("expected spawn_agent function spec, got {other:?}"),
    };
    assert!(spawn_agent_description.contains("max_concurrent_threads_per_session = 17"));

    let direct_model_only = probe(|turn| {
        set_features(
            turn,
            &[
                Feature::CodeMode,
                Feature::CodeModeOnly,
                Feature::MultiAgentV2,
            ],
        );
        update_config(turn, |config| {
            config.multi_agent_v2.non_code_mode_only = true;
        });
    })
    .await;
    direct_model_only.assert_visible_contains(&["spawn_agent", "send_message", "wait_agent"]);
    assert_eq!(
        direct_model_only.exposure("spawn_agent"),
        ToolExposure::DirectModelOnly
    );
}

#[tokio::test]
async fn multi_agent_v2_message_schemas_are_plain_text() {
    let plan = probe(|turn| {
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ true);
    })
    .await;
    for tool_name in ["spawn_agent", "send_message", "followup_task"] {
        let ToolSpec::Function(tool) = plan.visible_spec(tool_name) else {
            panic!("expected {tool_name} function spec");
        };
        let properties = tool
            .parameters
            .properties
            .as_ref()
            .expect("tool should use object params");
        assert_eq!(
            properties
                .get("message")
                .and_then(|schema| schema.encrypted),
            None
        );
    }
}

#[tokio::test]
async fn tool_mode_selector_overrides_feature_flags() {
    let direct = probe(|turn| {
        set_features(turn, &[Feature::CodeMode, Feature::CodeModeOnly]);
        turn.model_info.tool_mode = Some(ToolMode::Direct);
        turn.tool_mode = ToolMode::Direct;
    })
    .await;
    direct.assert_visible_lacks(&[
        wai_code_mode::PUBLIC_TOOL_NAME,
        wai_code_mode::WAIT_TOOL_NAME,
    ]);
}

#[tokio::test]
async fn v1_multi_agent_tools_defer_when_tool_search_available() {
    let plan = probe(|turn| {
        turn.model_info.supports_search_tool = true;
        set_feature(turn, Feature::Collab, /*enabled*/ true);
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ false);
    })
    .await;

    plan.assert_visible_contains(&["tool_search"]);
    plan.assert_visible_lacks(&[
        "spawn_agent",
        "send_input",
        "resume_agent",
        "wait_agent",
        "close_agent",
    ]);
    for tool_name in [
        "spawn_agent",
        "send_input",
        "resume_agent",
        "wait_agent",
        "close_agent",
    ] {
        let namespaced_tool_name = ToolName::namespaced(MULTI_AGENT_V1_NAMESPACE, tool_name);
        let namespaced_tool_name = namespaced_tool_name.to_string();
        assert!(
            plan.registered_names.contains(&namespaced_tool_name),
            "expected namespaced runtime for {tool_name}"
        );
        assert!(
            !plan
                .registered_names
                .contains(&ToolName::plain(tool_name).to_string()),
            "expected no plain runtime for deferred {tool_name}"
        );
        assert_eq!(plan.exposure(&namespaced_tool_name), ToolExposure::Deferred);
    }
    let ToolSpec::ToolSearch { description, .. } = plan.visible_spec("tool_search") else {
        panic!("expected visible tool_search spec");
    };
    assert!(description.contains("- Multi-agent tools: Spawn and manage sub-agents."));
}

#[tokio::test]
async fn multi_agent_v2_can_use_configured_tool_namespace() {
    let namespaced = probe(|turn| {
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ true);
        update_config(turn, |config| {
            config.multi_agent_v2.tool_namespace = Some("agents".to_string());
        });
    })
    .await;

    namespaced.assert_visible_contains(&["agents"]);
    namespaced.assert_visible_lacks(&["assign_task"]);
    assert!(
        !namespaced
            .registered_names
            .contains(&ToolName::namespaced("agents", "assign_task").to_string()),
        "expected no namespaced runtime for assign_task"
    );
    assert!(
        !namespaced
            .namespace_function_names("agents")
            .iter()
            .any(|name| name == "assign_task"),
        "expected assign_task to be absent from agents namespace"
    );
    for tool_name in [
        "spawn_agent",
        "send_message",
        "followup_task",
        "wait_agent",
        "close_agent",
        "list_agents",
    ] {
        namespaced.assert_visible_lacks(&[tool_name]);
        assert!(
            namespaced
                .registered_names
                .contains(&ToolName::namespaced("agents", tool_name).to_string()),
            "expected namespaced runtime for {tool_name}"
        );
        assert!(
            !namespaced
                .registered_names
                .contains(&ToolName::plain(tool_name).to_string()),
            "expected no plain runtime for {tool_name}"
        );
        assert!(
            namespaced
                .namespace_function_names("agents")
                .iter()
                .any(|name| name == tool_name),
            "expected {tool_name} in agents namespace"
        );
    }
}

#[tokio::test]
async fn code_mode_only_can_expose_namespaced_multi_agent_v2_as_normal_tools() {
    let plan = probe(|turn| {
        set_features(
            turn,
            &[
                Feature::CodeMode,
                Feature::CodeModeOnly,
                Feature::MultiAgentV2,
            ],
        );
        turn.model_info.supports_hosted_web_search = true;
        update_config(turn, |config| {
            config.multi_agent_v2.non_code_mode_only = true;
            config.multi_agent_v2.tool_namespace = Some("agents".to_string());
        });
    })
    .await;

    assert_eq!(
        plan.visible_names,
        vec![
            "exec",
            "wait",
            "agents",
            // Hosted Responses tools.
            "web_search",
        ]
    );
    assert!(
        !plan
            .namespace_function_names("agents")
            .iter()
            .any(|name| name == "assign_task"),
        "expected assign_task to be absent from agents namespace"
    );
    for tool_name in [
        "spawn_agent",
        "send_message",
        "followup_task",
        "wait_agent",
        "close_agent",
        "list_agents",
    ] {
        assert!(
            plan.namespace_function_names("agents")
                .iter()
                .any(|name| name == tool_name),
            "expected {tool_name} in agents namespace"
        );
    }
}

#[tokio::test]
async fn hosted_tools_follow_provider_auth_model_and_config_gates() {
    let api_key_auth = probe(|turn| {
        set_feature(turn, Feature::ImageGeneration, /*enabled*/ true);
        turn.model_info.input_modalities = vec![InputModality::Image];
    })
    .await;
    api_key_auth.assert_visible_lacks(&["image_generation"]);

    let image_generation = probe(|turn| {
        use_chatgpt_auth(turn);
        set_feature(turn, Feature::ImageGeneration, /*enabled*/ true);
        turn.model_info.input_modalities = vec![InputModality::Image];
    })
    .await;
    image_generation.assert_visible_contains(&["image_generation"]);

    let extension_flag_without_imagegen_tool = probe(|turn| {
        use_chatgpt_auth(turn);
        set_feature(turn, Feature::ImageGeneration, /*enabled*/ true);
        set_feature(turn, Feature::ImageGenExt, /*enabled*/ true);
        turn.model_info.input_modalities = vec![InputModality::Image];
    })
    .await;
    extension_flag_without_imagegen_tool.assert_visible_contains(&["image_generation"]);
    extension_flag_without_imagegen_tool.assert_visible_lacks(&["image_gen"]);

    let live_web_search = probe(|turn| {
        set_web_search_mode(turn, WebSearchMode::Live);
        turn.model_info.supports_hosted_web_search = true;
        turn.model_info.web_search_tool_type = WebSearchToolType::TextAndImage;
    })
    .await;
    assert_eq!(
        live_web_search.visible_spec("web_search"),
        &ToolSpec::WebSearch {
            external_web_access: Some(true),
            filters: None,
            user_location: None,
            search_context_size: None,
            search_content_types: Some(vec!["text".to_string(), "image".to_string()]),
        }
    );

    let code_mode_only = probe(|turn| {
        use_chatgpt_auth(turn);
        set_features(turn, &[Feature::CodeModeOnly, Feature::MultiAgentV2]);
        set_web_search_mode(turn, WebSearchMode::Live);
        turn.model_info.supports_hosted_web_search = true;
        turn.model_info.input_modalities = vec![InputModality::Image];
    })
    .await;
    assert_eq!(
        code_mode_only.visible_names,
        vec![
            // Code-mode entrypoints.
            wai_code_mode::PUBLIC_TOOL_NAME,
            wai_code_mode::WAIT_TOOL_NAME,
            // Multi-agent v2 tools.
            "spawn_agent",
            "send_message",
            "followup_task",
            "wait_agent",
            "close_agent",
            "list_agents",
            // Hosted Responses tools.
            "web_search",
            "image_generation",
        ]
    );

    // 模型不支持 hosted 搜索时不下发 hosted 工具——网关会静默剥离它，发了也收不到结果。
    // fallback 对 gpt 系 slug 默认开 hosted，这里显式关掉以覆盖"不支持"分支。
    let hosted_unsupported_model = probe(|turn| {
        set_web_search_mode(turn, WebSearchMode::Live);
        turn.model_info.supports_hosted_web_search = false;
    })
    .await;
    hosted_unsupported_model.assert_visible_lacks(&["web_search"]);

    // 客户端实现与 hosted 同名，故断言要看 spec 形态而非工具名有无。
    let standalone_web_search = probe_with(
        |turn| {
            set_feature(turn, Feature::StandaloneWebSearch, /*enabled*/ true);
            set_web_search_mode(turn, WebSearchMode::Live);
            turn.model_info.supports_hosted_web_search = false;
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(WebSearchExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    assert!(
        matches!(
            standalone_web_search.visible_spec("web_search"),
            ToolSpec::Function(_)
        ),
        "模型不支持 hosted 时应由客户端函数工具顶替"
    );

    // 反向：模型支持 hosted 时，即使挂了客户端实现也必须让位给 hosted。
    let hosted_wins_over_standalone = probe_with(
        |turn| {
            set_feature(turn, Feature::StandaloneWebSearch, /*enabled*/ true);
            set_web_search_mode(turn, WebSearchMode::Live);
            turn.model_info.supports_hosted_web_search = true;
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(WebSearchExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    assert!(
        matches!(
            hosted_wins_over_standalone.visible_spec("web_search"),
            ToolSpec::WebSearch { .. }
        ),
        "模型支持 hosted 时应下发 hosted 工具而非客户端实现"
    );

    // Gemini 自有搜索不依赖自定义搜索引擎开关，未开 StandaloneWebSearch 也应暴露 web_search。
    let gemini_without_standalone_flag = probe_with(
        |turn| {
            set_feature(turn, Feature::StandaloneWebSearch, /*enabled*/ false);
            set_web_search_mode(turn, WebSearchMode::Live);
            turn.model_info.slug = "gemini-3.1-pro-preview".to_string();
            turn.model_info.supports_hosted_web_search = false;
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(WebSearchExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    assert!(
        matches!(
            gemini_without_standalone_flag.visible_spec("web_search"),
            ToolSpec::Function(_)
        ),
        "Gemini 模型未开自定义搜索时仍应挂上 web_search 工具"
    );

    let gemini_read_only = probe_with(
        |turn| {
            set_feature(turn, Feature::StandaloneWebSearch, /*enabled*/ false);
            set_web_search_mode(turn, WebSearchMode::Live);
            turn.model_info.slug = "gemini-3.1-pro-preview".to_string();
            turn.model_info.supports_hosted_web_search = false;
            turn.read_only_tools = true;
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(WebSearchExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    // 客户端 web_search 在只读轮保留 schema 以稳定 KV 缓存，由派发层硬拦截。
    gemini_read_only.assert_visible_contains(&["web_search"]);
}

#[tokio::test]
async fn island_roles_limit_tools_even_when_features_are_enabled() {
    for lane in ["job", "bot", "unbound", "text_only"] {
        let plan = probe(|turn| {
            update_config(turn, |cfg| cfg.island_lane = Some(lane.into()));
            set_features(
                turn,
                &[
                    Feature::IslandJobs,
                    Feature::IslandSidechats,
                    Feature::IslandTickets,
                    Feature::IslandBot,
                ],
            );
        })
        .await;
        plan.assert_registered_lacks(&[
            "ticket_open",
            "read_sidechat",
            "read_session_reference",
            "jobs_add",
            "jobs_remove",
            "jobs_run",
        ]);
        if lane == "job" {
            plan.assert_registered_contains(&["jobs_list", "jobs_update"]);
        }
        if lane == "text_only" {
            assert!(plan.registered_names.is_empty());
            assert!(plan.visible_specs.is_empty());
        }
    }
}

#[tokio::test]
async fn island_tool_groups_follow_their_feature_flags() {
    let off = probe(|_| {}).await;
    off.assert_registered_lacks(&[
        "remember",
        "save_skill",
        "jobs_list",
        "list_sidechats",
        "session_memory_read",
    ]);

    let memory_only = probe(|turn| {
        std::sync::Arc::make_mut(&mut turn.config).island_lane = Some("side".into());
        set_feature(turn, Feature::IslandMemory, true);
    })
    .await;
    memory_only.assert_visible_contains(&["remember", "recall", "memory_history", "wiki_status"]);
    memory_only.assert_registered_lacks(&["save_skill", "jobs_list", "session_memory_read"]);

    let all = probe(|turn| {
        std::sync::Arc::make_mut(&mut turn.config).island_lane = Some("side".into());
        set_features(
            turn,
            &[
                Feature::IslandMemory,
                Feature::IslandSkills,
                Feature::IslandJobs,
                Feature::IslandSidechats,
                Feature::IslandSessionMemory,
            ],
        );
    })
    .await;
    all.assert_visible_contains(&[
        "teach_mode",
        "save_skill",
        "note_skill_run",
        "skill_revise",
        "jobs_add",
        "jobs_list",
        "jobs_update",
        "jobs_remove",
        "jobs_run",
        "list_sidechats",
        "read_sidechat",
        "session_memory_read",
        "session_memory_note",
        "session_memory_organize",
    ]);
}

#[tokio::test]
async fn exec_description_names_tools_that_are_not_on_the_tools_object() {
    let plan = probe(|turn| {
        set_features(turn, &[Feature::CodeMode, Feature::MultiAgentV2]);
        update_config(turn, |config| {
            config.multi_agent_v2.non_code_mode_only = true;
        });
    })
    .await;
    let description = match plan.visible_spec(wai_code_mode::PUBLIC_TOOL_NAME) {
        ToolSpec::Freeform(tool) => tool.description.clone(),
        ToolSpec::Function(tool) => tool.description.clone(),
        other => panic!("expected exec spec, got {other:?}"),
    };
    let note = description
        .lines()
        .find(|line| line.starts_with("- Not available on `tools`"))
        .unwrap_or_else(|| panic!("missing direct-only note: {description}"));
    assert!(note.contains("spawn_agent"), "{note}");
    assert!(!note.contains("update_plan"), "{note}");
}

#[tokio::test]
async fn computer_tool_follows_its_feature_flag() {
    let on = probe(|_| {}).await;
    on.assert_visible_contains(&["computer"]);
    let off = probe(|turn| set_feature(turn, Feature::ComputerTool, /*enabled*/ false)).await;
    off.assert_registered_lacks(&["computer"]);
}

#[tokio::test]
async fn read_only_turn_preserves_client_tool_specs_for_prompt_cache() {
    let configure = |turn: &mut TurnContext| {
        set_features(
            turn,
            &[Feature::ShellTool, Feature::MultiAgentV2, Feature::CodeMode],
        );
        turn.model_info.apply_patch_tool_type = Some(ApplyPatchToolType::Freeform);
    };
    let normal = probe(configure).await;
    normal.assert_visible_contains(&["computer", "apply_patch", "spawn_agent"]);
    let read_only = probe(|turn| {
        configure(turn);
        turn.read_only_tools = true;
    })
    .await;
    // 客户端工具表与常规轮逐字一致以复用 KV 缓存；仅服务端托管工具（无法在本地派发层拦截）在只读轮移除。
    let client_specs = |specs: &[ToolSpec]| {
        specs
            .iter()
            .filter(|spec| {
                !matches!(
                    spec,
                    ToolSpec::WebSearch { .. } | ToolSpec::ImageGeneration { .. }
                )
            })
            .cloned()
            .collect::<Vec<_>>()
    };
    assert_eq!(
        client_specs(&normal.visible_specs),
        client_specs(&read_only.visible_specs)
    );
    assert!(
        !read_only
            .visible_specs
            .iter()
            .any(|spec| matches!(spec, ToolSpec::WebSearch { .. }))
    );
}

#[tokio::test]
async fn ticket_and_bot_tools_follow_their_feature_flags() {
    async fn enabled(lane: &str, feature: Feature) -> ToolPlanProbe {
        probe(|turn| {
            update_config(turn, |cfg| cfg.island_lane = Some(lane.into()));
            set_feature(turn, feature, /*enabled*/ true);
        })
        .await
    }

    let off = probe(|turn| update_config(turn, |cfg| cfg.island_lane = Some("main".into()))).await;
    let unbound = probe(|turn| set_feature(turn, Feature::IslandTickets, /*enabled*/ true)).await;
    unbound.assert_registered_lacks(&["ticket_open"]);
    off.assert_registered_lacks(&["ticket_open", "ticket_report"]);
    let main = enabled("main", Feature::IslandTickets).await;
    main.assert_visible_contains(&[
        "ticket_open",
        "ticket_send",
        "ticket_read",
        "ticket_list",
        "ticket_end",
    ]);
    main.assert_registered_lacks(&["ticket_report", "ticket_handback"]);
    let bot = enabled("bot", Feature::IslandBot).await;
    bot.assert_visible_contains(&["ticket_report", "ticket_handback"]);
    bot.assert_registered_lacks(&["ticket_open", "ticket_end"]);
    off.assert_registered_lacks(&["credential_request"]);
    let creds = enabled("main", Feature::IslandCredentials).await;
    creds.assert_visible_contains(&["credential_list", "credential_request", "credential_save"]);
    off.assert_registered_lacks(&["space_create"]);
    let spaces = enabled("main", Feature::IslandSpaces).await;
    spaces.assert_visible_contains(&[
        "space_create",
        "space_list",
        "space_update",
        "space_delete",
        "space_inspect",
    ]);
    off.assert_registered_lacks(&["terminal_open", "terminal_run"]);
    let terminal = enabled("main", Feature::IslandTerminal).await;
    terminal.assert_visible_contains(&[
        "terminal_open",
        "terminal_tabs",
        "terminal_run",
        "terminal_send_key",
        "terminal_read",
        "terminal_close",
    ]);
    let terminal_ro = probe(|turn| {
        update_config(turn, |cfg| cfg.island_lane = Some("main".into()));
        set_feature(turn, Feature::IslandTerminal, /*enabled*/ true);
        turn.read_only_tools = true;
    })
    .await;
    // 终端工具在只读轮保留 schema 以稳定 KV 缓存，由派发层硬拦截。
    terminal_ro.assert_visible_contains(&[
        "terminal_open",
        "terminal_tabs",
        "terminal_run",
        "terminal_send_key",
        "terminal_read",
        "terminal_close",
    ]);
}

#[test]
fn google_key_or_force_local_overrides_hosted_web_search() {
    use super::should_override_hosted_web_search;

    assert!(!should_override_hosted_web_search(None, None, None));
    assert!(!should_override_hosted_web_search(Some("   "), None, None));
    assert!(should_override_hosted_web_search(
        Some("AIza-test"),
        None,
        None
    ));
    assert!(should_override_hosted_web_search(
        Some("AIza-test"),
        Some("google,brave,doubao"),
        None
    ));
    assert!(should_override_hosted_web_search(
        Some("AIza-test"),
        Some("brave,google,doubao"),
        None
    ));
    assert!(!should_override_hosted_web_search(
        Some("AIza-test"),
        Some("brave,doubao"),
        None
    ));
    assert!(should_override_hosted_web_search(None, None, Some("true")));
    assert!(should_override_hosted_web_search(None, None, Some("1")));
    assert!(!should_override_hosted_web_search(
        None,
        None,
        Some("false")
    ));
}

#[tokio::test]
async fn text_only_background_turn_omits_update_plan() {
    let bare = probe(|turn| {
        turn.environments.turn_environments.clear();
        set_feature(turn, Feature::ShellTool, /*enabled*/ false);
        set_feature(turn, Feature::ComputerTool, /*enabled*/ false);
        set_feature(turn, Feature::CodeMode, /*enabled*/ false);
        set_feature(turn, Feature::CodeModeOnly, /*enabled*/ false);
        set_feature(turn, Feature::Collab, /*enabled*/ false);
        set_feature(turn, Feature::MultiAgentV2, /*enabled*/ false);
        set_feature(turn, Feature::ImageGeneration, /*enabled*/ false);
        set_feature(turn, Feature::Goals, /*enabled*/ false);
        set_feature(turn, Feature::RequestPermissionsTool, /*enabled*/ false);
        set_web_search_mode(turn, WebSearchMode::Disabled);
        update_config(turn, |config| {
            config.include_collaboration_mode_instructions = false;
            config.experimental_request_user_input_enabled = false;
        });
    })
    .await;
    bare.assert_registered_lacks(&["update_plan"]);
    assert!(
        bare.visible_names.is_empty(),
        "expected no visible tools in bare text-only turn, got {:?}",
        bare.visible_names
    );

    let with_collab = probe(|turn| {
        turn.environments.turn_environments.clear();
        update_config(turn, |config| {
            config.include_collaboration_mode_instructions = true;
        });
    })
    .await;
    with_collab.assert_visible_contains(&["update_plan"]);
}

#[tokio::test]
async fn deferred_tool_loading_splits_core_and_on_demand_and_respects_channel_bounds() {
    let waisland_tools = vec![
        mcp_tool("waisland", "mcp__waisland", "wiki_search"),
        mcp_tool("waisland", "mcp__waisland", "wiki_read"),
        mcp_tool("waisland", "mcp__waisland", "wiki_submit"),
        mcp_tool("waisland", "mcp__waisland", "list_events"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_list"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_scan"),
        mcp_tool("waisland", "mcp__waisland", "ablesci_status"),
    ];

    // 模拟 bot 通道：开了 computer/memory/browser/bot，未开 jobs/terminal/tickets。
    let initial = probe_with(
        |turn| {
            std::sync::Arc::make_mut(&mut turn.config).island_lane = Some("bot".into());
            set_features(
                turn,
                &[
                    Feature::DeferredToolLoading,
                    Feature::ComputerTool,
                    Feature::IslandMemory,
                    Feature::IslandBrowser,
                    Feature::IslandBot,
                ],
            );
        },
        ToolPlanInputs {
            mcp_tools: Some(waisland_tools.clone()),
            ..Default::default()
        },
    )
    .await;

    // 常驻核心可见：remember/recall/ticket_report/ticket_handback/wiki_*/tool_search。
    initial.assert_visible_contains(&[
        "remember",
        "recall",
        "ticket_report",
        "ticket_handback",
        "tool_search",
    ]);
    assert_eq!(
        initial.namespace_function_names("mcp__waisland"),
        vec!["wiki_read", "wiki_search", "wiki_submit"]
    );
    // 按需池默认隐藏，包括 computer 与 ax_wake_*。
    initial.assert_visible_lacks(&["computer", "browser_open", "memory_history"]);
    initial.assert_registered_contains(&["computer", "browser_open", "memory_history"]);
    assert_eq!(initial.exposure("computer"), ToolExposure::Deferred);
    assert_eq!(initial.exposure("browser_open"), ToolExposure::Deferred);
    // 未授权通道工具既不注册也不出现在 tool_search 描述中。
    initial.assert_registered_lacks(&["jobs_add", "terminal_open", "ticket_open"]);
    let ToolSpec::Function(search_tool) = initial.visible_spec("tool_search") else {
        panic!("universal deferred tool_search should be a Function spec");
    };
    assert!(search_tool.description.contains("computer & ax_wake"));
    assert!(search_tool.description.contains("browser"));
    assert!(!search_tool.description.contains("jobs_add"));
    assert!(!search_tool.description.contains("terminal_open"));

    // 激活 computer + ax_wake_* + 未授权的 jobs_add：只有已授权工具被追加暴露。
    let activated = probe_with(
        |turn| {
            std::sync::Arc::make_mut(&mut turn.config).island_lane = Some("bot".into());
            set_features(
                turn,
                &[
                    Feature::DeferredToolLoading,
                    Feature::ComputerTool,
                    Feature::IslandMemory,
                    Feature::IslandBrowser,
                    Feature::IslandBot,
                ],
            );
        },
        ToolPlanInputs {
            mcp_tools: Some(waisland_tools.clone()),
            activated_deferred_tools: vec![
                ToolName::plain("computer"),
                ToolName::namespaced("mcp__waisland", "ax_wake_list"),
                ToolName::namespaced("mcp__waisland", "ax_wake_scan"),
                ToolName::plain("jobs_add"),
            ],
            ..Default::default()
        },
    )
    .await;
    activated.assert_visible_contains(&["computer", "tool_search"]);
    activated.assert_visible_lacks(&["jobs_add", "browser_open"]);
    assert_eq!(
        activated.namespace_function_names("mcp__waisland"),
        vec![
            "ax_wake_list",
            "ax_wake_scan",
            "wiki_read",
            "wiki_search",
            "wiki_submit",
        ]
    );

    // Code Mode 开启时由 exec 接管，不注入全协议 tool_search。
    let code_mode = probe(|turn| {
        set_features(
            turn,
            &[
                Feature::DeferredToolLoading,
                Feature::CodeMode,
                Feature::CodeModeOnly,
                Feature::ComputerTool,
            ],
        );
    })
    .await;
    code_mode.assert_visible_contains(&["exec"]);
    code_mode.assert_visible_lacks(&["tool_search"]);
}

#[tokio::test]
async fn universal_tool_search_loads_computer_and_ax_wake_together() {
    let (session, mut turn) = make_session_and_context().await;
    set_features(
        &mut turn,
        &[
            Feature::DeferredToolLoading,
            Feature::ComputerTool,
            Feature::IslandBrowser,
        ],
    );
    let mcp_tools = vec![
        mcp_tool("waisland", "mcp__waisland", "wiki_search"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_list"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_scan"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_set"),
        mcp_tool("waisland", "mcp__waisland", "ax_wake_verify"),
    ];
    let router = ToolRouter::from_turn_context(
        &turn,
        ToolRouterParams {
            mcp_tools: Some(mcp_tools),
            deferred_mcp_tools: None,
            extension_tool_executors: Vec::new(),
            dynamic_tools: &[],
            activated_deferred_tools: &[],
        },
    );
    let session = Arc::new(session);
    let turn = Arc::new(turn);
    let call = crate::tools::router::ToolCall {
        tool_name: ToolName::plain("tool_search"),
        call_id: "call-search-computer".to_string(),
        payload: crate::tools::context::ToolPayload::Function {
            arguments: json!({ "query": "computer" }).to_string(),
        },
    };
    let tracker = Arc::new(tokio::sync::Mutex::new(
        crate::turn_diff_tracker::TurnDiffTracker::new(),
    ));
    router
        .dispatch_tool_call_with_code_mode_result(
            Arc::clone(&session),
            Arc::clone(&turn),
            tokio_util::sync::CancellationToken::new(),
            tracker,
            call,
            crate::tools::router::ToolCallSource::Direct,
        )
        .await
        .expect("universal tool_search call should succeed");

    let active = session.activated_deferred_tools().await;
    assert!(active.contains(&ToolName::plain("computer")));
    assert!(active.contains(&ToolName::namespaced("mcp__waisland", "ax_wake_list")));
    assert!(active.contains(&ToolName::namespaced("mcp__waisland", "ax_wake_scan")));
    assert!(active.contains(&ToolName::namespaced("mcp__waisland", "ax_wake_set")));
    assert!(active.contains(&ToolName::namespaced("mcp__waisland", "ax_wake_verify")));
    assert!(!active.contains(&ToolName::plain("browser_open")));
}

struct ConfiguredImageGenExtensionTool;

#[async_trait::async_trait]
impl ToolExecutor<ExtensionToolCall> for ConfiguredImageGenExtensionTool {
    fn tool_name(&self) -> ToolName {
        ToolName::plain("generate_image")
    }

    fn spec(&self) -> ToolSpec {
        ToolSpec::Function(ResponsesApiTool {
            name: "generate_image".to_string(),
            description: "Configured standalone image generation tool.".to_string(),
            strict: false,
            defer_loading: None,
            parameters: wai_tools::JsonSchema::default(),
            output_schema: None,
        })
    }

    async fn handle(
        &self,
        _call: ExtensionToolCall,
    ) -> Result<Box<dyn ToolOutput>, wai_tools::FunctionCallError> {
        Ok(Box::new(wai_tools::JsonToolOutput::new(json!({}))))
    }
}

#[tokio::test]
async fn configured_generate_image_overrides_hosted_and_works_on_non_responses_wire() {
    let responses = probe_with(
        |turn| {
            use_chatgpt_auth(turn);
            set_feature(turn, Feature::ImageGeneration, /*enabled*/ true);
            turn.model_info.input_modalities = vec![InputModality::Image];
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(ConfiguredImageGenExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    responses.assert_visible_contains(&["generate_image"]);
    responses.assert_visible_lacks(&["image_generation"]);

    let deferred = probe_with(
        |turn| {
            set_features(turn, &[Feature::DeferredToolLoading]);
        },
        ToolPlanInputs {
            extension_tool_executors: vec![Arc::new(ConfiguredImageGenExtensionTool)],
            ..Default::default()
        },
    )
    .await;
    deferred.assert_visible_lacks(&["generate_image", "image_generation"]);
    deferred.assert_registered_contains(&["generate_image"]);
    assert_eq!(deferred.exposure("generate_image"), ToolExposure::Deferred);
    let ToolSpec::Function(search_tool) = deferred.visible_spec("tool_search") else {
        panic!("expected universal tool_search function spec");
    };
    assert!(search_tool.description.contains("image_gen"));
}
