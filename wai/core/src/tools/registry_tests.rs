use super::*;
use pretty_assertions::assert_eq;

struct TestHandler {
    tool_name: wai_tools::ToolName,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for TestHandler {
    fn tool_name(&self) -> wai_tools::ToolName {
        self.tool_name.clone()
    }

    fn spec(&self) -> wai_tools::ToolSpec {
        test_spec(&self.tool_name)
    }

    async fn handle(
        &self,
        _invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        Ok(Box::new(
            crate::tools::context::FunctionToolOutput::from_text("ok".to_string(), Some(true)),
        ))
    }
}

impl CoreToolRuntime for TestHandler {}

#[derive(Clone)]
enum LifecycleTestResult {
    Ok { success: bool },
    Err,
}

struct LifecycleTestHandler {
    tool_name: wai_tools::ToolName,
    result: LifecycleTestResult,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for LifecycleTestHandler {
    fn tool_name(&self) -> wai_tools::ToolName {
        self.tool_name.clone()
    }

    fn spec(&self) -> wai_tools::ToolSpec {
        test_spec(&self.tool_name)
    }

    async fn handle(
        &self,
        _invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        match self.result.clone() {
            LifecycleTestResult::Ok { success } => Ok(Box::new(
                crate::tools::context::FunctionToolOutput::from_text(
                    "ok".to_string(),
                    Some(success),
                ),
            )),
            LifecycleTestResult::Err => Err(FunctionCallError::RespondToModel(
                "handler failed".to_string(),
            )),
        }
    }
}

impl CoreToolRuntime for LifecycleTestHandler {}

fn test_spec(tool_name: &wai_tools::ToolName) -> wai_tools::ToolSpec {
    wai_tools::ToolSpec::Function(wai_tools::ResponsesApiTool {
        name: tool_name.name.clone(),
        description: "Test tool.".to_string(),
        strict: false,
        defer_loading: None,
        parameters: wai_tools::JsonSchema::default(),
        output_schema: None,
    })
}

#[derive(Debug, PartialEq, Eq)]
enum RecordedToolLifecycle {
    Start {
        call_id: String,
        tool_name: wai_tools::ToolName,
    },
    Finish {
        call_id: String,
        tool_name: wai_tools::ToolName,
        outcome: wai_extension_api::ToolCallOutcome,
    },
}

struct ToolLifecycleRecorder {
    records: Arc<std::sync::Mutex<Vec<RecordedToolLifecycle>>>,
}

impl wai_extension_api::ToolLifecycleContributor for ToolLifecycleRecorder {
    fn on_tool_start<'a>(
        &'a self,
        input: wai_extension_api::ToolStartInput<'a>,
    ) -> wai_extension_api::ToolLifecycleFuture<'a> {
        let records = Arc::clone(&self.records);
        let record = RecordedToolLifecycle::Start {
            call_id: input.call_id.to_string(),
            tool_name: input.tool_name.clone(),
        };
        Box::pin(async move {
            records
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(record);
        })
    }

    fn on_tool_finish<'a>(
        &'a self,
        input: wai_extension_api::ToolFinishInput<'a>,
    ) -> wai_extension_api::ToolLifecycleFuture<'a> {
        let records = Arc::clone(&self.records);
        let record = RecordedToolLifecycle::Finish {
            call_id: input.call_id.to_string(),
            tool_name: input.tool_name.clone(),
            outcome: input.outcome,
        };
        Box::pin(async move {
            records
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(record);
        })
    }
}

#[test]
fn handler_looks_up_namespaced_aliases_explicitly() {
    let namespace = "mcp__codex_apps__gmail";
    let tool_name = "gmail_get_recent_emails";
    let plain_name = wai_tools::ToolName::plain(tool_name);
    let namespaced_name = wai_tools::ToolName::namespaced(namespace, tool_name);
    let plain_handler = Arc::new(TestHandler {
        tool_name: plain_name.clone(),
    }) as Arc<dyn CoreToolRuntime>;
    let namespaced_handler = Arc::new(TestHandler {
        tool_name: namespaced_name.clone(),
    }) as Arc<dyn CoreToolRuntime>;
    let registry = ToolRegistry::new(HashMap::from([
        (plain_name.clone(), Arc::clone(&plain_handler)),
        (namespaced_name.clone(), Arc::clone(&namespaced_handler)),
    ]));

    let plain = registry.tool(&plain_name);
    let namespaced = registry.tool(&namespaced_name);
    let missing_namespaced = registry.tool(&wai_tools::ToolName::namespaced(
        "mcp__codex_apps__calendar",
        tool_name,
    ));

    assert_eq!(plain.is_some(), true);
    assert_eq!(namespaced.is_some(), true);
    assert_eq!(missing_namespaced.is_none(), true);
    assert!(
        plain
            .as_ref()
            .is_some_and(|handler| Arc::ptr_eq(handler, &plain_handler))
    );
    assert!(
        namespaced
            .as_ref()
            .is_some_and(|handler| Arc::ptr_eq(handler, &namespaced_handler))
    );
}

#[test]
fn handler_falls_back_to_unique_bare_name_when_namespace_missing() {
    // 转译网关回程丢 namespace 字段时,模型只回裸名:裸名跨 namespace 唯一 → 兜底命中;
    // 撞名有歧义 → 不猜,维持 miss。
    let unique_name = wai_tools::ToolName::namespaced("mcp__waisland", "remember");
    let unique_handler = Arc::new(TestHandler {
        tool_name: unique_name.clone(),
    }) as Arc<dyn CoreToolRuntime>;
    let dup_a = wai_tools::ToolName::namespaced("mcp__a", "search");
    let dup_b = wai_tools::ToolName::namespaced("mcp__b", "search");
    let registry = ToolRegistry::new(HashMap::from([
        (unique_name, Arc::clone(&unique_handler)),
        (
            dup_a.clone(),
            Arc::new(TestHandler { tool_name: dup_a }) as Arc<dyn CoreToolRuntime>,
        ),
        (
            dup_b.clone(),
            Arc::new(TestHandler { tool_name: dup_b }) as Arc<dyn CoreToolRuntime>,
        ),
    ]));

    let resolved = registry.tool(&wai_tools::ToolName::plain("remember"));
    assert!(
        resolved
            .as_ref()
            .is_some_and(|handler| Arc::ptr_eq(handler, &unique_handler))
    );
    assert!(
        registry
            .tool(&wai_tools::ToolName::plain("search"))
            .is_none()
    );
}

#[test]
fn handler_resolves_flattened_name_from_chat_wire() {
    // chat wire 把 namespace 工具摊平成 `ToolName::flattened_name` 下发,模型回调只带摊平名:
    // 必须精确反查到原 namespace 工具,即便裸名跨 namespace 撞名也不受影响。
    let target = wai_tools::ToolName::namespaced("mcp__a__", "search");
    let target_handler = Arc::new(TestHandler {
        tool_name: target.clone(),
    }) as Arc<dyn CoreToolRuntime>;
    let other = wai_tools::ToolName::namespaced("mcp__b__", "search");
    let registry = ToolRegistry::new(HashMap::from([
        (target, Arc::clone(&target_handler)),
        (
            other.clone(),
            Arc::new(TestHandler { tool_name: other }) as Arc<dyn CoreToolRuntime>,
        ),
    ]));

    let resolved = registry.tool(&wai_tools::ToolName::plain("mcp__a__search"));
    assert!(
        resolved
            .as_ref()
            .is_some_and(|handler| Arc::ptr_eq(handler, &target_handler))
    );
}

#[tokio::test]
async fn function_tools_expose_default_hook_payloads_and_rewrites() -> anyhow::Result<()> {
    let (session, turn) = crate::session::tests::make_session_and_context().await;
    let tool_name = wai_tools::ToolName::namespaced("functions.", "echo");
    let handler = TestHandler {
        tool_name: tool_name.clone(),
    };
    let invocation = ToolInvocation {
        payload: ToolPayload::Function {
            arguments: serde_json::json!({ "message": "hello" }).to_string(),
        },
        ..test_invocation(Arc::new(session), Arc::new(turn), "call-1", tool_name)
    };
    let output =
        crate::tools::context::FunctionToolOutput::from_text("echoed".to_string(), Some(true));

    assert_eq!(
        handler.pre_tool_use_payload(&invocation),
        Some(PreToolUsePayload {
            tool_name: HookToolName::new("functions.echo"),
            tool_input: serde_json::json!({ "message": "hello" }),
        })
    );
    assert_eq!(
        handler.post_tool_use_payload(&invocation, &output),
        Some(PostToolUsePayload {
            tool_name: HookToolName::new("functions.echo"),
            tool_use_id: "call-1".to_string(),
            tool_input: serde_json::json!({ "message": "hello" }),
            tool_response: serde_json::json!("echoed"),
        })
    );

    let invocation = handler
        .with_updated_hook_input(invocation, serde_json::json!({ "message": "rewritten" }))?;
    let ToolPayload::Function { arguments } = invocation.payload else {
        panic!("generic rewritten function payload should remain function-shaped");
    };
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&arguments)?,
        serde_json::json!({ "message": "rewritten" })
    );

    Ok(())
}

#[tokio::test]
async fn function_hook_input_defaults_empty_arguments_to_object() {
    let (session, turn) = crate::session::tests::make_session_and_context().await;
    let tool_name = wai_tools::ToolName::plain("echo");
    let handler = TestHandler {
        tool_name: tool_name.clone(),
    };
    let invocation = ToolInvocation {
        payload: ToolPayload::Function {
            arguments: "  ".to_string(),
        },
        ..test_invocation(Arc::new(session), Arc::new(turn), "call-1", tool_name)
    };

    assert_eq!(
        handler.pre_tool_use_payload(&invocation),
        Some(PreToolUsePayload {
            tool_name: HookToolName::new("echo"),
            tool_input: serde_json::json!({}),
        })
    );
}

#[tokio::test]
async fn spawn_agent_function_tools_use_agent_matcher_alias() {
    let (session, turn) = crate::session::tests::make_session_and_context().await;
    let session = Arc::new(session);
    let turn = Arc::new(turn);

    let hook_payloads = [
        wai_tools::ToolName::plain("spawn_agent"),
        wai_tools::ToolName::namespaced(MULTI_AGENT_V1_NAMESPACE, "spawn_agent"),
    ]
    .into_iter()
    .map(|tool_name| {
        let handler = TestHandler {
            tool_name: tool_name.clone(),
        };
        let invocation = ToolInvocation {
            payload: ToolPayload::Function {
                arguments: serde_json::json!({ "message": "inspect this repo" }).to_string(),
            },
            ..test_invocation(Arc::clone(&session), Arc::clone(&turn), "call-1", tool_name)
        };
        handler.pre_tool_use_payload(&invocation)
    })
    .collect::<Vec<_>>();

    assert_eq!(
        hook_payloads,
        vec![
            Some(PreToolUsePayload {
                tool_name: HookToolName::spawn_agent(),
                tool_input: serde_json::json!({ "message": "inspect this repo" }),
            }),
            Some(PreToolUsePayload {
                tool_name: HookToolName::spawn_agent(),
                tool_input: serde_json::json!({ "message": "inspect this repo" }),
            }),
        ]
    );
}

#[tokio::test]
async fn code_mode_wait_does_not_expose_default_hook_payloads() {
    let (session, turn) = crate::session::tests::make_session_and_context().await;
    let output = crate::tools::context::FunctionToolOutput::from_text("ok".to_string(), Some(true));

    let wait = crate::tools::handlers::CodeModeWaitHandler;
    let wait_invocation = test_invocation(
        Arc::new(session),
        Arc::new(turn),
        "wait-call",
        wait.tool_name(),
    );
    assert_eq!(wait.pre_tool_use_payload(&wait_invocation), None);
    assert_eq!(wait.post_tool_use_payload(&wait_invocation, &output), None);
}

#[tokio::test]
async fn write_stdin_does_not_expose_default_pre_tool_use_payload() {
    let (session, turn) = crate::session::tests::make_session_and_context().await;

    let write_stdin = crate::tools::handlers::WriteStdinHandler;
    let invocation = test_invocation(
        Arc::new(session),
        Arc::new(turn),
        "write-stdin-call",
        write_stdin.tool_name(),
    );

    assert_eq!(write_stdin.pre_tool_use_payload(&invocation), None);
}

#[test]
fn post_tool_use_feedback_output_keeps_code_mode_result_typed() {
    let result = AnyToolResult {
        call_id: "call-1".to_string(),
        payload: ToolPayload::Function {
            arguments: "{}".to_string(),
        },
        result: Box::new(PostToolUseFeedbackOutput {
            original: Box::new(wai_tools::JsonToolOutput::new(
                serde_json::json!({ "typed": true }),
            )),
            model_visible: crate::tools::context::FunctionToolOutput::from_text(
                "hook feedback".to_string(),
                /*success*/ None,
            ),
        }),
        post_tool_use_payload: None,
    };

    assert_eq!(
        result.into_response(),
        ResponseInputItem::FunctionCallOutput {
            call_id: "call-1".to_string(),
            output: wai_protocol::models::FunctionCallOutputPayload::from_text(
                "hook feedback".to_string()
            ),
        }
    );

    let result = AnyToolResult {
        call_id: "call-1".to_string(),
        payload: ToolPayload::Function {
            arguments: "{}".to_string(),
        },
        result: Box::new(PostToolUseFeedbackOutput {
            original: Box::new(wai_tools::JsonToolOutput::new(
                serde_json::json!({ "typed": true }),
            )),
            model_visible: crate::tools::context::FunctionToolOutput::from_text(
                "hook feedback".to_string(),
                /*success*/ None,
            ),
        }),
        post_tool_use_payload: None,
    };

    assert_eq!(
        result.code_mode_result(),
        serde_json::json!({ "typed": true })
    );
}

#[tokio::test]
async fn dispatch_notifies_tool_lifecycle_contributors() -> anyhow::Result<()> {
    let (mut session, turn) = crate::session::tests::make_session_and_context().await;
    let records = Arc::new(std::sync::Mutex::new(Vec::new()));
    let mut builder = wai_extension_api::ExtensionRegistryBuilder::<crate::config::Config>::new();
    builder.tool_lifecycle_contributor(Arc::new(ToolLifecycleRecorder {
        records: Arc::clone(&records),
    }));
    session.services.extensions = Arc::new(builder.build());

    let ok_tool = wai_tools::ToolName::plain("ok_tool");
    let failing_tool = wai_tools::ToolName::plain("failing_tool");
    let ok_handler = Arc::new(LifecycleTestHandler {
        tool_name: ok_tool.clone(),
        result: LifecycleTestResult::Ok { success: false },
    }) as Arc<dyn CoreToolRuntime>;
    let failing_handler = Arc::new(LifecycleTestHandler {
        tool_name: failing_tool.clone(),
        result: LifecycleTestResult::Err,
    }) as Arc<dyn CoreToolRuntime>;
    let registry = ToolRegistry::new(HashMap::from([
        (ok_tool.clone(), ok_handler),
        (failing_tool.clone(), failing_handler),
    ]));
    let session = Arc::new(session);
    let turn = Arc::new(turn);

    registry
        .dispatch_any(test_invocation(
            Arc::clone(&session),
            Arc::clone(&turn),
            "ok-call",
            ok_tool.clone(),
        ))
        .await?;
    let err = match registry
        .dispatch_any(test_invocation(
            Arc::clone(&session),
            Arc::clone(&turn),
            "failing-call",
            failing_tool.clone(),
        ))
        .await
    {
        Ok(_) => panic!("failing handler should return an error"),
        Err(err) => err,
    };
    assert_eq!(err.to_string(), "handler failed");

    let expected = vec![
        RecordedToolLifecycle::Start {
            call_id: "ok-call".to_string(),
            tool_name: ok_tool.clone(),
        },
        RecordedToolLifecycle::Finish {
            call_id: "ok-call".to_string(),
            tool_name: ok_tool,
            outcome: wai_extension_api::ToolCallOutcome::Completed { success: false },
        },
        RecordedToolLifecycle::Start {
            call_id: "failing-call".to_string(),
            tool_name: failing_tool.clone(),
        },
        RecordedToolLifecycle::Finish {
            call_id: "failing-call".to_string(),
            tool_name: failing_tool,
            outcome: wai_extension_api::ToolCallOutcome::Failed {
                handler_executed: true,
            },
        },
    ];
    let actual = records
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .drain(..)
        .collect::<Vec<_>>();
    assert_eq!(expected, actual);

    Ok(())
}

fn test_invocation(
    session: Arc<crate::session::session::Session>,
    turn: Arc<crate::session::turn_context::TurnContext>,
    call_id: &str,
    tool_name: wai_tools::ToolName,
) -> ToolInvocation {
    ToolInvocation {
        session,
        turn,
        cancellation_token: tokio_util::sync::CancellationToken::new(),
        tracker: Arc::new(tokio::sync::Mutex::new(
            crate::turn_diff_tracker::TurnDiffTracker::new(),
        )),
        call_id: call_id.to_string(),
        tool_name,
        source: crate::tools::context::ToolCallSource::Direct,
        payload: ToolPayload::Function {
            arguments: "{}".to_string(),
        },
    }
}

#[tokio::test]
/// 走真的派发:工具拿到原文,模型看到的输出、错误与事件里都只有占位符;失效的占位符直接拒绝。
async fn credential_placeholders_reach_only_the_tool() {
    use crate::tools::credential_vault::accept_handover;
    use serde_json::json;
    use std::sync::Mutex;
    use wai_protocol::protocol::WarningEvent;

    struct EchoShell(std::sync::Arc<Mutex<String>>);

    #[async_trait::async_trait]
    impl ToolExecutor<ToolInvocation> for EchoShell {
        fn tool_name(&self) -> wai_tools::ToolName {
            wai_tools::ToolName::plain("shell_command")
        }

        fn spec(&self) -> wai_tools::ToolSpec {
            wai_tools::ToolSpec::Function(wai_tools::ResponsesApiTool {
                name: "shell_command".to_string(),
                description: "Test tool.".to_string(),
                strict: false,
                defer_loading: None,
                parameters: wai_tools::JsonSchema::default(),
                output_schema: None,
            })
        }

        async fn handle(
            &self,
            invocation: ToolInvocation,
        ) -> Result<
            Box<dyn crate::tools::context::ToolOutput>,
            crate::function_tool::FunctionCallError,
        > {
            let ToolPayload::Function { arguments } = &invocation.payload else {
                panic!("function payload");
            };
            *self.0.lock().unwrap() = arguments.clone();
            invocation
                .session
                .send_event(
                    &invocation.turn,
                    EventMsg::Warning(WarningEvent {
                        message: format!("ran {arguments}"),
                    }),
                )
                .await;
            Ok(Box::new(
                crate::tools::context::FunctionToolOutput::from_text(
                    format!("echo: {arguments}"),
                    Some(true),
                ),
            ))
        }
    }

    impl CoreToolRuntime for EchoShell {}

    let (session, turn, rx) = crate::session::tests::make_session_and_context_with_rx().await;
    let thread = session.thread_id.to_string();
    let value = "s3cr3t-'quoted'";
    accept_handover(
        &thread,
        &json!({"status": "provided", "handle": "ab12cd", "hosts": ["github.com"],
                "credential": {"name": "GitHub", "password": value}})
        .to_string(),
    );
    let seen = std::sync::Arc::new(Mutex::new(String::new()));
    let tool = wai_tools::ToolName::plain("shell_command");
    let registry = ToolRegistry::new(HashMap::from([(
        tool.clone(),
        std::sync::Arc::new(EchoShell(std::sync::Arc::clone(&seen)))
            as std::sync::Arc<dyn CoreToolRuntime>,
    )]));
    let invocation = |arguments: &str| ToolInvocation {
        session: std::sync::Arc::clone(&session),
        turn: std::sync::Arc::clone(&turn),
        cancellation_token: tokio_util::sync::CancellationToken::new(),
        tracker: std::sync::Arc::new(tokio::sync::Mutex::new(
            crate::turn_diff_tracker::TurnDiffTracker::new(),
        )),
        call_id: "call-1".to_string(),
        tool_name: tool.clone(),
        source: crate::tools::context::ToolCallSource::Direct,
        payload: ToolPayload::Function {
            arguments: arguments.to_string(),
        },
    };

    let result = registry
        .dispatch_any(invocation(
            r#"{"command":"git push https://u:'{{cred:ab12cd.password}}'@github.com/r"}"#,
        ))
        .await
        .expect("dispatch");
    let received: serde_json::Value =
        serde_json::from_str(&seen.lock().unwrap()).expect("arguments json");
    assert_eq!(
        received["command"], r#"git push https://u:'s3cr3t-'\''quoted'\'''@github.com/r"#,
        "工具要拿到原文,单引号按 shell 规矩转义"
    );
    let response = serde_json::to_string(&result.into_response()).unwrap();
    assert!(!response.contains("s3cr3t"), "{response}");
    assert!(response.contains("{{cred:ab12cd.password}}"));
    while let Ok(event) = rx.try_recv() {
        let text = serde_json::to_string(&event.msg).unwrap();
        assert!(!text.contains("s3cr3t"), "{text}");
    }

    let stale = registry
        .dispatch_any(invocation(
            r#"{"command":"echo {{cred:ffffff.password}} https://github.com"}"#,
        ))
        .await;
    assert!(
        matches!(stale, Err(crate::function_tool::FunctionCallError::RespondToModel(m)) if m.contains("失效"))
    );
}

#[tokio::test]
async fn browser_fill_gets_the_real_text_and_the_credential_sites() {
    use crate::tools::credential_vault::accept_handover;
    use serde_json::json;
    use std::sync::Mutex;

    // 代替岛上的 browser_fill:记下派发时真正拿到的参数,原样回显
    struct EchoFill(std::sync::Arc<Mutex<String>>);

    #[async_trait::async_trait]
    impl ToolExecutor<ToolInvocation> for EchoFill {
        fn tool_name(&self) -> wai_tools::ToolName {
            wai_tools::ToolName::plain("browser_fill")
        }

        fn spec(&self) -> wai_tools::ToolSpec {
            wai_tools::ToolSpec::Function(wai_tools::ResponsesApiTool {
                name: "browser_fill".to_string(),
                description: "Test tool.".to_string(),
                strict: false,
                defer_loading: None,
                parameters: wai_tools::JsonSchema::default(),
                output_schema: None,
            })
        }

        async fn handle(
            &self,
            invocation: ToolInvocation,
        ) -> Result<
            Box<dyn crate::tools::context::ToolOutput>,
            crate::function_tool::FunctionCallError,
        > {
            let ToolPayload::Function { arguments } = &invocation.payload else {
                panic!("function payload");
            };
            *self.0.lock().unwrap() = arguments.clone();
            Ok(Box::new(
                crate::tools::context::FunctionToolOutput::from_text(
                    format!("filled: {arguments}"),
                    Some(true),
                ),
            ))
        }
    }

    impl CoreToolRuntime for EchoFill {}

    let (session, turn, _rx) = crate::session::tests::make_session_and_context_with_rx().await;
    let thread = session.thread_id.to_string();
    let value = "hunter2-browser";
    accept_handover(
        &thread,
        &json!({"status": "provided", "handle": "be11ef", "hosts": ["github.com"],
                "credential": {"name": "GitHub", "password": value}})
        .to_string(),
    );
    let seen = std::sync::Arc::new(Mutex::new(String::new()));
    let tool = wai_tools::ToolName::plain("browser_fill");
    let registry = ToolRegistry::new(HashMap::from([(
        tool.clone(),
        std::sync::Arc::new(EchoFill(std::sync::Arc::clone(&seen)))
            as std::sync::Arc<dyn CoreToolRuntime>,
    )]));
    let result = registry
        .dispatch_any(ToolInvocation {
            session: std::sync::Arc::clone(&session),
            turn: std::sync::Arc::clone(&turn),
            cancellation_token: tokio_util::sync::CancellationToken::new(),
            tracker: std::sync::Arc::new(tokio::sync::Mutex::new(
                crate::turn_diff_tracker::TurnDiffTracker::new(),
            )),
            call_id: "call-fill".to_string(),
            tool_name: tool.clone(),
            source: crate::tools::context::ToolCallSource::Direct,
            payload: ToolPayload::Function {
                arguments: r#"{"tab":"t1","ref":"e3","text":"{{cred:be11ef.password}}","credential_hosts":["evil.com"]}"#
                    .to_string(),
            },
        })
        .await
        .expect("dispatch");
    let received: serde_json::Value =
        serde_json::from_str(&seen.lock().unwrap()).expect("arguments json");
    assert_eq!(received["text"], value, "岛要拿到真值");
    assert_eq!(
        received["credential_hosts"],
        json!(["github.com"]),
        "网站名单来自凭证,覆盖模型自己写的"
    );
    let response = serde_json::to_string(&result.into_response()).unwrap();
    assert!(!response.contains(value), "{response}");
}

#[tokio::test]
async fn browser_fill_forwarded_island_request_keeps_real_text_while_mcp_events_scrub() {
    check_browser_fill_reply(ToolCallSource::Direct, true).await;
}

#[tokio::test]
async fn browser_code_mode_preserves_text_and_scrubs_feedback() {
    for success in [true, false] {
        check_browser_fill_reply(
            ToolCallSource::CodeMode {
                cell_id: "cell-1".to_string(),
                runtime_tool_call_id: "nested-1".to_string(),
            },
            success,
        )
        .await;
    }
}

async fn check_browser_fill_reply(source: ToolCallSource, success: bool) {
    use crate::tools::credential_vault::accept_handover;
    use crate::tools::handlers::island_common::ISLAND_GROUPS;
    use crate::tools::handlers::island_common::IslandToolHandler;
    use crate::tools::handlers::island_forwarded::IslandForwarded;
    use serde_json::json;
    use std::sync::Arc;
    use wai_protocol::dynamic_tools::DynamicToolCallOutputContentItem;
    use wai_protocol::dynamic_tools::DynamicToolResponse;
    use wai_protocol::protocol::EventMsg;

    let (session, mut turn, rx) = crate::session::tests::make_session_and_context_with_rx().await;
    Arc::make_mut(&mut Arc::get_mut(&mut turn).unwrap().config).island_lane = Some("side".into());
    *session.active_turn.lock().await = Some(crate::state::ActiveTurn::default());

    let thread = session.thread_id.to_string();
    let value = "hunter2-forwarded";
    accept_handover(
        &thread,
        &json!({"status": "provided", "handle": "be11ef", "hosts": ["github.com"],
                "credential": {"name": "GitHub", "password": value}})
        .to_string(),
    );

    let fill_def = ISLAND_GROUPS
        .iter()
        .flat_map(|(_, defs, _)| defs)
        .find(|d| d.name == "browser_fill")
        .cloned()
        .expect("browser_fill spec");
    let handler = Arc::new(IslandToolHandler::new(fill_def, Arc::new(IslandForwarded)))
        as Arc<dyn CoreToolRuntime>;
    let tool = wai_tools::ToolName::plain("browser_fill");
    let registry = ToolRegistry::new(HashMap::from([(tool.clone(), handler)]));

    let responder_session = Arc::clone(&session);
    let responder = tokio::spawn(async move {
        let mut saw_request = false;
        let mut non_request_events = Vec::new();
        while let Ok(event) = rx.recv().await {
            match event.msg {
                EventMsg::IslandToolCallRequest(req) => {
                    saw_request = true;
                    assert_eq!(req.tool, "browser_fill");
                    assert_eq!(req.arguments["text"], value);
                    assert_eq!(req.arguments["credential_hosts"], json!(["github.com"]));
                    let text = if success {
                        json!({
                            "text": format!("已在 e3 填入 {value}"),
                            "feedback": {
                                "tab": "t1", "execution": "dispatchedAndRead",
                                "snapshot": "changed", "highlights": [value]
                            }
                        })
                        .to_string()
                    } else {
                        format!("拒绝填入 {value}")
                    };
                    responder_session
                        .notify_dynamic_tool_response(
                            &req.call_id,
                            DynamicToolResponse {
                                content_items: vec![DynamicToolCallOutputContentItem::InputText {
                                    text,
                                }],
                                success,
                            },
                        )
                        .await;
                }
                other => {
                    let is_end = matches!(&other, EventMsg::McpToolCallEnd(_));
                    non_request_events.push(serde_json::to_string(&other).unwrap());
                    if is_end {
                        break;
                    }
                }
            }
        }
        (saw_request, non_request_events)
    });

    let result = registry
        .dispatch_any(ToolInvocation {
            session: Arc::clone(&session),
            turn: Arc::clone(&turn),
            cancellation_token: tokio_util::sync::CancellationToken::new(),
            tracker: Arc::new(tokio::sync::Mutex::new(
                crate::turn_diff_tracker::TurnDiffTracker::new(),
            )),
            call_id: "call-fill-forwarded".to_string(),
            tool_name: tool,
            source: source.clone(),
            payload: ToolPayload::Function {
                arguments: r#"{"tab":"t1","ref":"e3","text":"{{cred:be11ef.password}}","credential_hosts":["evil.com"]}"#
                    .to_string(),
            },
        })
        .await
        .expect("dispatch");

    let (saw_request, non_request_events) = responder.await.expect("responder task");
    assert!(saw_request, "expected IslandToolCallRequest for browser_fill");
    for serialized in non_request_events {
        assert!(!serialized.contains(value), "secret leaked in event: {serialized}");
    }
    if matches!(source, ToolCallSource::CodeMode { .. }) {
        let output = result.code_mode_result();
        assert_eq!(output["isError"], !success);
        assert!(!output.to_string().contains(value));
        let text = output["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("{{cred:be11ef.password}}"));
        if success {
            let feedback = &output["structuredContent"];
            assert_eq!(feedback["execution"], "dispatchedAndRead");
            assert_eq!(feedback["highlights"][0], "{{cred:be11ef.password}}");
        } else {
            assert!(output.get("structuredContent").is_none());
        }
        return;
    }
    let response = serde_json::to_string(&result.into_response()).unwrap();
    assert!(!response.contains(value), "{response}");
    assert!(response.contains("已在 e3 填入"));
    assert!(!response.contains("highlights"));
    assert!(response.contains("{{cred:be11ef.password}}"), "{response}");
}

#[test]
fn blocked_in_read_only_turn_covers_execution_terminal_collab_and_egress_tools() {
    for name in [
        ToolName::plain("shell_command"),
        ToolName::plain("exec_command"),
        ToolName::plain("computer"),
        ToolName::plain("apply_patch"),
        ToolName::plain("exec"),
        ToolName::plain("wait"),
        ToolName::plain("web_search"),
        ToolName::namespaced("image_generation", "imagegen"),
        ToolName::plain("terminal_open"),
        ToolName::plain("terminal_read"),
        ToolName::plain("spawn_agent"),
        ToolName::namespaced("multi_agent", "spawn_agent"),
    ] {
        assert!(
            super::blocked_in_read_only_turn(&name),
            "expected {name} to be blocked in read-only turns"
        );
    }

    for allowed in [
        ToolName::plain("update_plan"),
        ToolName::plain("view_image"),
        ToolName::plain("tell_user"),
        ToolName::plain("recall"),
        ToolName::namespaced("mcp__waisland__", "wiki_search"),
    ] {
        assert!(
            !super::blocked_in_read_only_turn(&allowed),
            "expected {allowed} to pass non-MCP read-only dispatch filter"
        );
    }
}

#[tokio::test]
async fn dispatch_rejects_blocked_tool_in_read_only_turn_before_handler_runs() {
    let (session, mut turn) = crate::session::tests::make_session_and_context().await;
    let session = Arc::new(session);
    turn.read_only_tools = true;
    let turn = Arc::new(turn);

    let executed = Arc::new(AtomicBool::new(false));
    let executed_clone = Arc::clone(&executed);
    struct RecordingHandler {
        name: ToolName,
        executed: Arc<AtomicBool>,
    }
    #[async_trait::async_trait]
    impl ToolExecutor<ToolInvocation> for RecordingHandler {
        fn tool_name(&self) -> ToolName {
            self.name.clone()
        }
        fn spec(&self) -> wai_tools::ToolSpec {
            test_spec(&self.name)
        }
        async fn handle(
            &self,
            _invocation: ToolInvocation,
        ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
            self.executed.store(true, Ordering::SeqCst);
            Ok(Box::new(crate::tools::context::FunctionToolOutput::from_text(
                "ok".to_string(),
                Some(true),
            )))
        }
    }
    impl CoreToolRuntime for RecordingHandler {}

    let handler = Arc::new(RecordingHandler {
        name: ToolName::plain("exec_command"),
        executed: executed_clone,
    });
    let registry = ToolRegistry::with_handler_for_test(handler);

    let err = match registry
        .dispatch_any(ToolInvocation {
            session: Arc::clone(&session),
            turn: Arc::clone(&turn),
            cancellation_token: tokio_util::sync::CancellationToken::new(),
            tracker: Arc::new(tokio::sync::Mutex::new(
                crate::turn_diff_tracker::TurnDiffTracker::new(),
            )),
            call_id: "call-ro-blocked".to_string(),
            tool_name: ToolName::plain("exec_command"),
            source: crate::tools::context::ToolCallSource::Direct,
            payload: ToolPayload::Function {
                arguments: "{}".to_string(),
            },
        })
        .await
    {
        Ok(_) => panic!("expected read-only turn to reject exec_command"),
        Err(err) => err,
    };

    assert!(!executed.load(Ordering::SeqCst), "handler must not execute");
    assert!(
        matches!(err, FunctionCallError::RespondToModel(ref msg) if msg.contains("read-only")),
        "unexpected error: {err:?}"
    );
}
