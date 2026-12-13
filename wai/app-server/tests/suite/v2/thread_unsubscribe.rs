use anyhow::Result;
use app_test_support::TestAppServer;
use app_test_support::create_mock_responses_server_repeating_assistant;
use app_test_support::to_response;
use wai_app_server_protocol::DynamicToolCallOutputContentItem;
use wai_app_server_protocol::DynamicToolCallParams;
use wai_app_server_protocol::DynamicToolCallResponse;
use wai_app_server_protocol::DynamicToolSpec;
use wai_app_server_protocol::ItemStartedNotification;
use wai_app_server_protocol::JSONRPCResponse;
use wai_app_server_protocol::RequestId;
use wai_app_server_protocol::ServerRequest;
use wai_app_server_protocol::ThreadItem;
use wai_app_server_protocol::ThreadLoadedListParams;
use wai_app_server_protocol::ThreadLoadedListResponse;
use wai_app_server_protocol::ThreadReadParams;
use wai_app_server_protocol::ThreadReadResponse;
use wai_app_server_protocol::ThreadResumeParams;
use wai_app_server_protocol::ThreadResumeResponse;
use wai_app_server_protocol::ThreadStartParams;
use wai_app_server_protocol::ThreadStartResponse;
use wai_app_server_protocol::ThreadStatus;
use wai_app_server_protocol::ThreadUnsubscribeParams;
use wai_app_server_protocol::ThreadUnsubscribeResponse;
use wai_app_server_protocol::ThreadUnsubscribeStatus;
use wai_app_server_protocol::TurnStartParams;
use wai_app_server_protocol::TurnStartResponse;
use wai_app_server_protocol::UserInput as V2UserInput;
use core_test_support::responses;
use core_test_support::streaming_sse::StreamingSseChunk;
use core_test_support::streaming_sse::start_streaming_sse_server;
use pretty_assertions::assert_eq;
use serde_json::json;
use tempfile::TempDir;
use tokio::time::timeout;

const DEFAULT_READ_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
#[tokio::test]
async fn thread_unsubscribe_keeps_thread_loaded_until_idle_timeout() -> Result<()> {
    let server = create_mock_responses_server_repeating_assistant("Done").await;
    let codex_home = TempDir::new()?;
    create_config_toml(codex_home.path(), &server.uri())?;

    let mut mcp = TestAppServer::new(codex_home.path()).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_id = start_thread(&mut mcp).await?;

    let unsubscribe_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_id.clone(),
            unload: None,
        })
        .await?;
    let unsubscribe_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(unsubscribe_id)),
    )
    .await??;
    let unsubscribe = to_response::<ThreadUnsubscribeResponse>(unsubscribe_resp)?;
    assert_eq!(unsubscribe.status, ThreadUnsubscribeStatus::Unsubscribed);

    assert!(
        timeout(
            std::time::Duration::from_millis(250),
            mcp.read_stream_until_notification_message("thread/closed"),
        )
        .await
        .is_err()
    );

    let list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(list_id)),
    )
    .await??;
    let ThreadLoadedListResponse { data, next_cursor } =
        to_response::<ThreadLoadedListResponse>(list_resp)?;
    assert_eq!(data, vec![thread_id]);
    assert_eq!(next_cursor, None);

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_during_turn_keeps_turn_running() -> Result<()> {
    let call_id = "deterministic-wait-call";
    let tool_name = "deterministic_wait";
    let tool_args = json!({});
    let tool_call_arguments = serde_json::to_string(&tool_args)?;

    let tmp = TempDir::new()?;
    let codex_home = tmp.path().join("codex_home");
    std::fs::create_dir(&codex_home)?;
    let working_directory = tmp.path().join("workdir");
    std::fs::create_dir(&working_directory)?;

    let (server, mut completions) = start_streaming_sse_server(vec![
        vec![StreamingSseChunk {
            gate: None,
            body: responses::sse(vec![
                responses::ev_response_created("resp-1"),
                responses::ev_function_call(call_id, tool_name, &tool_call_arguments),
                responses::ev_completed("resp-1"),
            ]),
        }],
        vec![StreamingSseChunk {
            gate: None,
            body: responses::sse(vec![
                responses::ev_response_created("resp-2"),
                responses::ev_assistant_message("msg-1", "Done"),
                responses::ev_completed("resp-2"),
            ]),
        }],
    ])
    .await;
    let first_response_completed = completions.remove(0);
    let final_response_completed = completions.remove(0);
    create_config_toml(&codex_home, server.uri())?;

    let mut mcp = TestAppServer::new(&codex_home).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_req = mcp
        .send_thread_start_request(ThreadStartParams {
            model: Some("mock-model".to_string()),
            dynamic_tools: Some(vec![DynamicToolSpec {
                namespace: None,
                name: tool_name.to_string(),
                description: "Deterministic wait tool".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false,
                }),
                defer_loading: false,
            }]),
            ..Default::default()
        })
        .await?;
    let thread_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(thread_req)),
    )
    .await??;
    let ThreadStartResponse { thread, .. } = to_response::<ThreadStartResponse>(thread_resp)?;
    let thread_id = thread.id;

    let turn_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_id.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: "run deterministic tool".to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(working_directory),
            ..Default::default()
        })
        .await?;
    let turn_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_resp)?;

    timeout(
        DEFAULT_READ_TIMEOUT,
        server.wait_for_request_count(/*count*/ 1),
    )
    .await?;
    timeout(DEFAULT_READ_TIMEOUT, first_response_completed).await??;

    let started = timeout(
        DEFAULT_READ_TIMEOUT,
        wait_for_dynamic_tool_started(&mut mcp, call_id),
    )
    .await??;
    assert_eq!(started.thread_id, thread_id);

    let request = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_request_message(),
    )
    .await??;
    let (request_id, params) = match request {
        ServerRequest::DynamicToolCall { request_id, params } => (request_id, params),
        other => panic!("expected DynamicToolCall request, got {other:?}"),
    };
    assert_eq!(
        params,
        DynamicToolCallParams {
            thread_id: thread_id.clone(),
            turn_id: started.turn_id,
            call_id: call_id.to_string(),
            namespace: None,
            tool: tool_name.to_string(),
            arguments: tool_args,
        }
    );

    let unsubscribe_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_id.clone(),
            unload: None,
        })
        .await?;
    let unsubscribe_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(unsubscribe_id)),
    )
    .await??;
    let unsubscribe = to_response::<ThreadUnsubscribeResponse>(unsubscribe_resp)?;
    assert_eq!(unsubscribe.status, ThreadUnsubscribeStatus::Unsubscribed);

    let closed_while_tool_call_blocked = timeout(
        std::time::Duration::from_millis(250),
        mcp.read_stream_until_notification_message("thread/closed"),
    );
    let closed_while_tool_call_blocked = closed_while_tool_call_blocked.await;
    assert!(closed_while_tool_call_blocked.is_err());

    let response = DynamicToolCallResponse {
        content_items: vec![DynamicToolCallOutputContentItem::InputText {
            text: "dynamic-ok".to_string(),
        }],
        success: true,
    };
    mcp.send_response(request_id, serde_json::to_value(response)?)
        .await?;

    timeout(
        DEFAULT_READ_TIMEOUT,
        server.wait_for_request_count(/*count*/ 2),
    )
    .await?;
    timeout(DEFAULT_READ_TIMEOUT, final_response_completed).await??;
    server.shutdown().await;

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_preserves_cached_status_before_idle_unload() -> Result<()> {
    let server = responses::start_mock_server().await;
    let _response_mock = responses::mount_sse_once(
        &server,
        responses::sse_failed("resp-1", "server_error", "simulated failure"),
    )
    .await;
    let codex_home = TempDir::new()?;
    create_config_toml(codex_home.path(), &server.uri())?;

    let mut mcp = TestAppServer::new(codex_home.path()).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_id = start_thread(&mut mcp).await?;

    let turn_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_id.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: "fail this turn".to_string(),
                text_elements: Vec::new(),
            }],
            ..Default::default()
        })
        .await?;
    let turn_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_resp)?;
    timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_notification_message("error"),
    )
    .await??;

    let read_id = mcp
        .send_thread_read_request(ThreadReadParams {
            thread_id: thread_id.clone(),
            include_turns: false,
        })
        .await?;
    let read_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(read_id)),
    )
    .await??;
    let ThreadReadResponse { thread, .. } = to_response::<ThreadReadResponse>(read_resp)?;
    assert_eq!(thread.status, ThreadStatus::SystemError);

    let unsubscribe_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_id.clone(),
            unload: None,
        })
        .await?;
    let unsubscribe_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(unsubscribe_id)),
    )
    .await??;
    let unsubscribe = to_response::<ThreadUnsubscribeResponse>(unsubscribe_resp)?;
    assert_eq!(unsubscribe.status, ThreadUnsubscribeStatus::Unsubscribed);
    assert!(
        timeout(
            std::time::Duration::from_millis(250),
            mcp.read_stream_until_notification_message("thread/closed"),
        )
        .await
        .is_err()
    );

    let resume_id = mcp
        .send_thread_resume_request(ThreadResumeParams {
            thread_id,
            cwd: Some(codex_home.path().to_string_lossy().to_string()),
            ..Default::default()
        })
        .await?;
    let resume_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(resume_id)),
    )
    .await??;
    let resume: ThreadResumeResponse = to_response::<ThreadResumeResponse>(resume_resp)?;
    assert_eq!(resume.thread.status, ThreadStatus::SystemError);

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_reports_not_subscribed_before_idle_unload() -> Result<()> {
    let server = create_mock_responses_server_repeating_assistant("Done").await;
    let codex_home = TempDir::new()?;
    create_config_toml(codex_home.path(), &server.uri())?;

    let mut mcp = TestAppServer::new(codex_home.path()).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_id = start_thread(&mut mcp).await?;

    let first_unsubscribe_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_id.clone(),
            unload: None,
        })
        .await?;
    let first_unsubscribe_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(first_unsubscribe_id)),
    )
    .await??;
    let first_unsubscribe = to_response::<ThreadUnsubscribeResponse>(first_unsubscribe_resp)?;
    assert_eq!(
        first_unsubscribe.status,
        ThreadUnsubscribeStatus::Unsubscribed
    );

    let second_unsubscribe_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id,
            unload: None,
        })
        .await?;
    let second_unsubscribe_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(second_unsubscribe_id)),
    )
    .await??;
    let second_unsubscribe = to_response::<ThreadUnsubscribeResponse>(second_unsubscribe_resp)?;
    assert_eq!(
        second_unsubscribe.status,
        ThreadUnsubscribeStatus::NotSubscribed
    );

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_unload_stops_spawned_subagent_tree_and_keeps_other_thread_running()
-> Result<()> {
    const PARENT_A_PROMPT: &str = "spawn child for A";
    const CHILD_A1_PROMPT: &str = "child A1 long work";
    const SPAWN_CALL_ID: &str = "spawn-a1-call";
    const THREAD_B_PROMPT: &str = "run B deterministic wait";
    const B_TOOL_CALL_ID: &str = "b-wait-call";
    const B_TOOL_NAME: &str = "deterministic_wait";

    let server = responses::start_mock_server().await;
    let spawn_args = serde_json::to_string(&json!({ "message": CHILD_A1_PROMPT }))?;

    // A 首轮调用 spawn_agent 派生子线程 A1；收到 agent_id 后 A 结束首轮。
    let _a_spawn = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, PARENT_A_PROMPT) && !body_contains(req, SPAWN_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-a-1"),
            responses::ev_function_call_with_namespace(
                SPAWN_CALL_ID,
                "multi_agent_v1",
                "spawn_agent",
                &spawn_args,
            ),
            responses::ev_completed("resp-a-1"),
        ]),
    )
    .await;
    let _a_followup = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, PARENT_A_PROMPT) && body_contains(req, SPAWN_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-a-2"),
            responses::ev_assistant_message("msg-a-2", "A spawned child"),
            responses::ev_completed("resp-a-2"),
        ]),
    )
    .await;

    // A1 的模型请求挂起 30s，模拟卸载 A 时子线程仍在调用模型。
    wiremock::Mock::given(wiremock::matchers::method("POST"))
        .and(wiremock::matchers::path_regex(".*/responses$"))
        .and(|req: &wiremock::Request| {
            body_contains(req, CHILD_A1_PROMPT) && !body_contains(req, SPAWN_CALL_ID)
        })
        .respond_with(
            wiremock::ResponseTemplate::new(200)
                .set_delay(std::time::Duration::from_secs(30))
                .insert_header("content-type", "text/event-stream")
                .set_body_string(responses::sse(vec![
                    responses::ev_response_created("resp-a1-late"),
                    responses::ev_assistant_message("msg-a1-late", "should be stopped"),
                    responses::ev_completed("resp-a1-late"),
                ])),
        )
        .mount(&server)
        .await;

    // B 调 deterministic_wait 停住，待 A 整棵树卸载后再放行 B 完成。
    let b_tool_args = serde_json::to_string(&json!({}))?;
    let _b_call = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, THREAD_B_PROMPT) && !body_contains(req, B_TOOL_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-b-1"),
            responses::ev_function_call(B_TOOL_CALL_ID, B_TOOL_NAME, &b_tool_args),
            responses::ev_completed("resp-b-1"),
        ]),
    )
    .await;
    let _b_done = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, THREAD_B_PROMPT) && body_contains(req, B_TOOL_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-b-2"),
            responses::ev_assistant_message("msg-b-2", "B finished"),
            responses::ev_completed("resp-b-2"),
        ]),
    )
    .await;

    let tmp = TempDir::new()?;
    let codex_home = tmp.path().join("codex_home");
    std::fs::create_dir(&codex_home)?;
    let workdir = tmp.path().join("workdir");
    std::fs::create_dir(&workdir)?;
    std::fs::write(
        codex_home.join("config.toml"),
        format!(
            r#"
model = "mock-model"
approval_policy = "never"
sandbox_mode = "danger-full-access"
model_provider = "mock_provider"

[features]
multi_agent = true

[model_providers.mock_provider]
name = "Mock provider for test"
base_url = "{server_uri}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
"#,
            server_uri = server.uri()
        ),
    )?;

    let mut mcp = TestAppServer::new(&codex_home).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    // 启动会话 A 与会话 B（共用同一 app-server 进程）。
    let thread_a = start_thread(&mut mcp).await?;
    let thread_b_req = mcp
        .send_thread_start_request(ThreadStartParams {
            model: Some("mock-model".to_string()),
            dynamic_tools: Some(vec![DynamicToolSpec {
                namespace: None,
                name: B_TOOL_NAME.to_string(),
                description: "Deterministic wait tool".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false,
                }),
                defer_loading: false,
            }]),
            ..Default::default()
        })
        .await?;
    let thread_b_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(thread_b_req)),
    )
    .await??;
    let ThreadStartResponse { thread: tb, .. } = to_response::<ThreadStartResponse>(thread_b_resp)?;
    let thread_b = tb.id;

    // A 发起一轮派生子线程 A1。
    let turn_a_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_a.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: PARENT_A_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir.clone()),
            ..Default::default()
        })
        .await?;
    let turn_a_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_a_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_a_resp)?;

    // 等 A 的首轮完成（此时 A1 已派生并进入 30s 挂起的模型请求）。
    let child_a1 = loop {
        let notif = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_notification_message("item/completed"),
        )
        .await??;
        if let Some(params) = notif.params
            && let Ok(completed) =
                serde_json::from_value::<wai_app_server_protocol::ItemCompletedNotification>(params)
            && let ThreadItem::CollabAgentToolCall {
                receiver_thread_ids,
                ..
            } = completed.item
            && let Some(cid) = receiver_thread_ids.first()
        {
            break cid.clone();
        }
    };

    // B 发起一轮并在 deterministic_wait 工具调用处暂停。
    let turn_b_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_b.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: THREAD_B_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir),
            ..Default::default()
        })
        .await?;
    let turn_b_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_b_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_b_resp)?;

    let b_request = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_request_message(),
    )
    .await??;
    let b_request_id = match b_request {
        ServerRequest::DynamicToolCall { request_id, params } => {
            assert_eq!(params.thread_id, thread_b);
            assert_eq!(params.call_id, B_TOOL_CALL_ID);
            request_id
        }
        other => panic!("expected DynamicToolCall for B, got {other:?}"),
    };

    // 卸载前 A、A1、B 三条线程均处于加载态。
    let before_list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let before_list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(before_list_id)),
    )
    .await??;
    let ThreadLoadedListResponse {
        data: before_loaded,
        ..
    } = to_response::<ThreadLoadedListResponse>(before_list_resp)?;
    assert!(before_loaded.contains(&thread_a));
    assert!(before_loaded.contains(&child_a1));
    assert!(before_loaded.contains(&thread_b));

    // 对 A 执行 unload=true 卸载：应同时回收 A 与其子线程 A1，保留 B。
    let unsub_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_a.clone(),
            unload: Some(true),
        })
        .await?;
    let unsub_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(unsub_id)),
    )
    .await??;
    let unsub = to_response::<ThreadUnsubscribeResponse>(unsub_resp)?;
    assert_eq!(unsub.status, ThreadUnsubscribeStatus::Unsubscribed);

    let after_list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let after_list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(after_list_id)),
    )
    .await??;
    let ThreadLoadedListResponse {
        data: after_loaded, ..
    } = to_response::<ThreadLoadedListResponse>(after_list_resp)?;
    assert_eq!(after_loaded, vec![thread_b.clone()]);

    // 放行 B 的工具调用，验证 B 的任务继续完成。
    mcp.send_response(
        b_request_id,
        serde_json::to_value(DynamicToolCallResponse {
            content_items: vec![DynamicToolCallOutputContentItem::InputText {
                text: "ok".to_string(),
            }],
            success: true,
        })?,
    )
    .await?;

    loop {
        let notif = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_notification_message("turn/completed"),
        )
        .await??;
        if let Some(params) = notif.params
            && params.get("threadId").and_then(|v| v.as_str()) == Some(thread_b.as_str())
        {
            break;
        }
    }

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_unload_stops_in_flight_spawn_and_keeps_other_thread_running()
-> Result<()> {
    const PARENT_A_PROMPT: &str = "spawn A1 which spawns A2 during unload";
    const CHILD_A1_PROMPT: &str = "child A1 spawns A2";
    const GRANDCHILD_A2_PROMPT: &str = "grandchild A2 long work";
    const SPAWN_A1_CALL_ID: &str = "spawn-a1-concurrent";
    const SPAWN_A2_CALL_ID: &str = "spawn-a2-concurrent";
    const THREAD_B_PROMPT: &str = "run B while A unloads tree";
    const B_TOOL_CALL_ID: &str = "b-wait-call-2";
    const B_TOOL_NAME: &str = "deterministic_wait";

    let server = responses::start_mock_server().await;
    let spawn_a1_args = serde_json::to_string(&json!({ "message": CHILD_A1_PROMPT }))?;
    let spawn_a2_args = serde_json::to_string(&json!({ "message": GRANDCHILD_A2_PROMPT }))?;

    // A 派生 A1；A1 在卸载窗口内收到返回并派生孙线程 A2，A2 挂起 30s 模拟仍在运行的后台子智能体。
    let _a_spawn = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, PARENT_A_PROMPT) && !body_contains(req, SPAWN_A1_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-a-c1"),
            responses::ev_function_call_with_namespace(
                SPAWN_A1_CALL_ID,
                "multi_agent_v1",
                "spawn_agent",
                &spawn_a1_args,
            ),
            responses::ev_completed("resp-a-c1"),
        ]),
    )
    .await;
    let _a_followup = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, PARENT_A_PROMPT) && body_contains(req, SPAWN_A1_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-a-c2"),
            responses::ev_assistant_message("msg-a-c2", "A done"),
            responses::ev_completed("resp-a-c2"),
        ]),
    )
    .await;

    // A1 命中模型请求时通知测试端并短暂延迟返回 spawn_agent(A2)，确保卸载与派生并发交错。
    let a1_model_hit = std::sync::Arc::new(tokio::sync::Notify::new());
    let a1_hit_tx = std::sync::Arc::clone(&a1_model_hit);
    let a1_spawn_body = responses::sse(vec![
        responses::ev_response_created("resp-a1-c1"),
        responses::ev_function_call_with_namespace(
            SPAWN_A2_CALL_ID,
            "multi_agent_v1",
            "spawn_agent",
            &spawn_a2_args,
        ),
        responses::ev_completed("resp-a1-c1"),
    ]);
    wiremock::Mock::given(wiremock::matchers::method("POST"))
        .and(wiremock::matchers::path_regex(".*/responses$"))
        .and(|req: &wiremock::Request| {
            body_contains(req, CHILD_A1_PROMPT)
                && !body_contains(req, SPAWN_A1_CALL_ID)
                && !body_contains(req, SPAWN_A2_CALL_ID)
        })
        .respond_with(move |_req: &wiremock::Request| {
            a1_hit_tx.notify_one();
            wiremock::ResponseTemplate::new(200)
                .set_delay(std::time::Duration::from_millis(25))
                .insert_header("content-type", "text/event-stream")
                .set_body_string(a1_spawn_body.clone())
        })
        .mount(&server)
        .await;
    let _a1_followup = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, CHILD_A1_PROMPT) && body_contains(req, SPAWN_A2_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-a1-c2"),
            responses::ev_assistant_message("msg-a1-c2", "A1 spawned A2"),
            responses::ev_completed("resp-a1-c2"),
        ]),
    )
    .await;

    // A2 挂起 30s，验证卸载不会遗漏在途派生的孙线程。
    wiremock::Mock::given(wiremock::matchers::method("POST"))
        .and(wiremock::matchers::path_regex(".*/responses$"))
        .and(|req: &wiremock::Request| {
            body_contains(req, GRANDCHILD_A2_PROMPT) && !body_contains(req, SPAWN_A2_CALL_ID)
        })
        .respond_with(
            wiremock::ResponseTemplate::new(200)
                .set_delay(std::time::Duration::from_secs(30))
                .insert_header("content-type", "text/event-stream")
                .set_body_string(responses::sse(vec![
                    responses::ev_response_created("resp-a2-late"),
                    responses::ev_assistant_message("msg-a2-late", "should not finish"),
                    responses::ev_completed("resp-a2-late"),
                ])),
        )
        .mount(&server)
        .await;

    let b_tool_args = serde_json::to_string(&json!({}))?;
    let _b_call = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, THREAD_B_PROMPT) && !body_contains(req, B_TOOL_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-b-c1"),
            responses::ev_function_call(B_TOOL_CALL_ID, B_TOOL_NAME, &b_tool_args),
            responses::ev_completed("resp-b-c1"),
        ]),
    )
    .await;
    let _b_done = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| {
            body_contains(req, THREAD_B_PROMPT) && body_contains(req, B_TOOL_CALL_ID)
        },
        responses::sse(vec![
            responses::ev_response_created("resp-b-c2"),
            responses::ev_assistant_message("msg-b-c2", "B finished"),
            responses::ev_completed("resp-b-c2"),
        ]),
    )
    .await;

    let tmp = TempDir::new()?;
    let codex_home = tmp.path().join("codex_home");
    std::fs::create_dir(&codex_home)?;
    let workdir = tmp.path().join("workdir");
    std::fs::create_dir(&workdir)?;
    std::fs::write(
        codex_home.join("config.toml"),
        format!(
            r#"
model = "mock-model"
approval_policy = "never"
sandbox_mode = "danger-full-access"
model_provider = "mock_provider"

[features]
multi_agent = true

[agents]
max_depth = 3

[model_providers.mock_provider]
name = "Mock provider for test"
base_url = "{server_uri}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
"#,
            server_uri = server.uri()
        ),
    )?;

    let mut mcp = TestAppServer::new(&codex_home).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_a = start_thread(&mut mcp).await?;
    let thread_b_req = mcp
        .send_thread_start_request(ThreadStartParams {
            model: Some("mock-model".to_string()),
            dynamic_tools: Some(vec![DynamicToolSpec {
                namespace: None,
                name: B_TOOL_NAME.to_string(),
                description: "Deterministic wait tool".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false,
                }),
                defer_loading: false,
            }]),
            ..Default::default()
        })
        .await?;
    let thread_b_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(thread_b_req)),
    )
    .await??;
    let ThreadStartResponse { thread: tb, .. } = to_response::<ThreadStartResponse>(thread_b_resp)?;
    let thread_b = tb.id;

    // A 发起派生 A1，随后 B 发起回合停在 deterministic_wait。
    let turn_a_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_a.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: PARENT_A_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir.clone()),
            ..Default::default()
        })
        .await?;
    let turn_a_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_a_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_a_resp)?;

    // 等 A 完成 spawn_agent(A1)，确认 A1 已进入派发链。
    loop {
        let notif = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_notification_message("item/completed"),
        )
        .await??;
        if let Some(params) = notif.params
            && let Ok(completed) =
                serde_json::from_value::<wai_app_server_protocol::ItemCompletedNotification>(params)
            && matches!(completed.item, ThreadItem::CollabAgentToolCall { .. })
        {
            break;
        }
    }

    let turn_b_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_b.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: THREAD_B_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir),
            ..Default::default()
        })
        .await?;
    let turn_b_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_b_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_b_resp)?;

    let b_request = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_request_message(),
    )
    .await??;
    let b_request_id = match b_request {
        ServerRequest::DynamicToolCall { request_id, params } => {
            assert_eq!(params.thread_id, thread_b);
            request_id
        }
        other => panic!("expected DynamicToolCall for B, got {other:?}"),
    };

    // 确认 A1 已进入模型调用并在 25ms 后触发 spawn_agent(A2)，立刻对 A 发 unload=true。
    timeout(DEFAULT_READ_TIMEOUT, a1_model_hit.notified()).await?;
    let unsub_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_a,
            unload: Some(true),
        })
        .await?;
    let unsub_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(unsub_id)),
    )
    .await??;
    let unsub = to_response::<ThreadUnsubscribeResponse>(unsub_resp)?;
    assert_eq!(unsub.status, ThreadUnsubscribeStatus::Unsubscribed);

    let after_list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let after_list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(after_list_id)),
    )
    .await??;
    let ThreadLoadedListResponse {
        data: after_loaded, ..
    } = to_response::<ThreadLoadedListResponse>(after_list_resp)?;
    assert_eq!(after_loaded, vec![thread_b.clone()]);

    // 稍等后再复查一次，确认卸载返回后没有延迟落地的派生线程残留。
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let settled_list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let settled_list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(settled_list_id)),
    )
    .await??;
    let ThreadLoadedListResponse {
        data: settled_loaded,
        ..
    } = to_response::<ThreadLoadedListResponse>(settled_list_resp)?;
    assert_eq!(settled_loaded, vec![thread_b.clone()]);

    // 放行 B，验证另一会话照常完成。
    mcp.send_response(
        b_request_id,
        serde_json::to_value(DynamicToolCallResponse {
            content_items: vec![DynamicToolCallOutputContentItem::InputText {
                text: "ok".to_string(),
            }],
            success: true,
        })?,
    )
    .await?;

    loop {
        let notif = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_notification_message("turn/completed"),
        )
        .await??;
        if let Some(params) = notif.params
            && params.get("threadId").and_then(|v| v.as_str()) == Some(thread_b.as_str())
        {
            break;
        }
    }

    Ok(())
}

#[tokio::test]
async fn thread_unsubscribe_unload_timeout_keeps_closing_state_until_terminated() -> Result<()> {
    const TURN1_PROMPT: &str = "materialize rollout before slow unload";
    const TURN2_PROMPT: &str = "hang during unload timeout test";
    const TURN3_PROMPT: &str = "run real turn after resumed instance";

    let server = responses::start_mock_server().await;
    let _turn1 = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| body_contains(req, TURN1_PROMPT) && !body_contains(req, TURN3_PROMPT),
        responses::sse(vec![
            responses::ev_response_created("resp-timeout-1"),
            responses::ev_assistant_message("msg-timeout-1", "turn 1 done"),
            responses::ev_completed("resp-timeout-1"),
        ]),
    )
    .await;
    let _turn3 = responses::mount_sse_once_match(
        &server,
        |req: &wiremock::Request| body_contains(req, TURN3_PROMPT),
        responses::sse(vec![
            responses::ev_response_created("resp-timeout-3"),
            responses::ev_assistant_message("msg-timeout-3", "turn 3 done on resumed thread"),
            responses::ev_completed("resp-timeout-3"),
        ]),
    )
    .await;

    let turn2_hit = std::sync::Arc::new(tokio::sync::Notify::new());
    let turn2_hit_tx = std::sync::Arc::clone(&turn2_hit);
    let turn2_body = responses::sse(vec![
        responses::ev_response_created("resp-timeout-2"),
        responses::ev_assistant_message("msg-timeout-2", "late reply"),
        responses::ev_completed("resp-timeout-2"),
    ]);
    wiremock::Mock::given(wiremock::matchers::method("POST"))
        .and(wiremock::matchers::path_regex(".*/responses$"))
        .and(|req: &wiremock::Request| body_contains(req, TURN2_PROMPT))
        .respond_with(move |_req: &wiremock::Request| {
            turn2_hit_tx.notify_one();
            wiremock::ResponseTemplate::new(200)
                .set_delay(std::time::Duration::from_secs(30))
                .insert_header("content-type", "text/event-stream")
                .set_body_string(turn2_body.clone())
        })
        .mount(&server)
        .await;

    let tmp = TempDir::new()?;
    let codex_home = tmp.path().join("codex_home");
    std::fs::create_dir(&codex_home)?;
    let workdir = tmp.path().join("workdir");
    std::fs::create_dir(&workdir)?;
    create_config_toml(&codex_home, &server.uri())?;

    // 将卸载关停超时压到 0ms，确定性触发超时路径并验证关闭态保留与后台收尾。
    let mut mcp = TestAppServer::new_with_env(
        &codex_home,
        &[("WAI_APP_SERVER_UNLOAD_SHUTDOWN_TIMEOUT_MS", Some("0"))],
    )
    .await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let thread_a = start_thread(&mut mcp).await?;

    // 先跑完一轮让 rollout 落盘，后续关停结束后可真实冷恢复同一线程。
    let turn1_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_a.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: TURN1_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir.clone()),
            ..Default::default()
        })
        .await?;
    let turn1_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn1_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn1_resp)?;
    timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_notification_message("turn/completed"),
    )
    .await??;

    // 发起挂起回合，确认模型请求在途后连续发 unload、loaded/list 与 resume。
    let turn2_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_a.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: TURN2_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir.clone()),
            ..Default::default()
        })
        .await?;
    let turn2_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn2_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn2_resp)?;
    timeout(DEFAULT_READ_TIMEOUT, turn2_hit.notified()).await?;

    let unsub_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_a.clone(),
            unload: Some(true),
        })
        .await?;
    // 紧接着补发一次重复 unsubscribe，覆盖双路径同时关停同一旧实例的场景。
    let dup_unsub_id = mcp
        .send_thread_unsubscribe_request(ThreadUnsubscribeParams {
            thread_id: thread_a.clone(),
            unload: Some(true),
        })
        .await?;
    let during_list_id = mcp
        .send_thread_loaded_list_request(ThreadLoadedListParams::default())
        .await?;
    let early_resume_id = mcp
        .send_thread_resume_request(ThreadResumeParams {
            thread_id: thread_a.clone(),
            ..Default::default()
        })
        .await?;

    let unsub_err = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_error_message(RequestId::Integer(unsub_id)),
    )
    .await??;
    assert!(
        unsub_err.error.message.contains("shutdown timed out"),
        "expected unload timeout error, got: {}",
        unsub_err.error.message
    );
    let _dup_unsub_err = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_error_message(RequestId::Integer(dup_unsub_id)),
    )
    .await??;

    let during_list_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(during_list_id)),
    )
    .await??;
    let ThreadLoadedListResponse {
        data: during_loaded,
        ..
    } = to_response::<ThreadLoadedListResponse>(during_list_resp)?;
    assert!(
        during_loaded.contains(&thread_a),
        "timed-out thread should remain visible in thread/loaded/list while shutting down"
    );

    let early_resume_err = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_error_message(RequestId::Integer(early_resume_id)),
    )
    .await??;
    assert!(
        early_resume_err.error.message.contains("is closing"),
        "resume should be rejected while old instance is closing, got: {}",
        early_resume_err.error.message
    );

    // 等后台收尾真正终止旧实例后，loaded/list 清零且恢复成功。
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let list_id = mcp
            .send_thread_loaded_list_request(ThreadLoadedListParams::default())
            .await?;
        let list_resp: JSONRPCResponse = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_response_message(RequestId::Integer(list_id)),
        )
        .await??;
        let ThreadLoadedListResponse { data: loaded, .. } =
            to_response::<ThreadLoadedListResponse>(list_resp)?;
        if !loaded.contains(&thread_a) {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "thread {thread_a} never finished deferred unload"
        );
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }

    let resume_id = mcp
        .send_thread_resume_request(ThreadResumeParams {
            thread_id: thread_a.clone(),
            ..Default::default()
        })
        .await?;
    let resume_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(resume_id)),
    )
    .await??;
    let resumed: ThreadResumeResponse = to_response::<ThreadResumeResponse>(resume_resp)?;
    assert_eq!(resumed.thread.id, thread_a);

    // 在恢复后的新实例上实际跑完一轮，验证不会被旧卸载路径误删。
    let turn3_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_a.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: TURN3_PROMPT.to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir),
            ..Default::default()
        })
        .await?;
    let turn3_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn3_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn3_resp)?;
    loop {
        let notif = timeout(
            DEFAULT_READ_TIMEOUT,
            mcp.read_stream_until_notification_message("turn/completed"),
        )
        .await??;
        if let Some(params) = notif.params
            && params.get("threadId").and_then(|v| v.as_str()) == Some(thread_a.as_str())
        {
            break;
        }
    }

    Ok(())
}

#[tokio::test]
async fn thread_start_with_island_lane_job_persists_job_originator_in_rollout() -> Result<()> {
    let server = create_mock_responses_server_repeating_assistant("job done").await;
    let tmp = TempDir::new()?;
    let codex_home = tmp.path().join("codex_home");
    std::fs::create_dir(&codex_home)?;
    let workdir = tmp.path().join("workdir");
    std::fs::create_dir(&workdir)?;
    create_config_toml(&codex_home, &server.uri())?;

    let mut mcp = TestAppServer::new(&codex_home).await?;
    timeout(DEFAULT_READ_TIMEOUT, mcp.initialize()).await??;

    let mut config_overrides = std::collections::HashMap::new();
    config_overrides.insert("island_lane".to_string(), json!("job"));
    let start_id = mcp
        .send_thread_start_request(ThreadStartParams {
            model: Some("mock-model".to_string()),
            config: Some(config_overrides),
            ..Default::default()
        })
        .await?;
    let start_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(start_id)),
    )
    .await??;
    let ThreadStartResponse { thread, .. } = to_response::<ThreadStartResponse>(start_resp)?;
    let rollout_path = thread
        .path
        .clone()
        .expect("job thread should report rollout path");

    // 跑一轮触发 rollout 落盘，随后直接核验 JSONL 首条 session_meta.originator。
    let turn_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread.id.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: "run scheduled job".to_string(),
                text_elements: Vec::new(),
            }],
            cwd: Some(workdir),
            ..Default::default()
        })
        .await?;
    let turn_resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_req)),
    )
    .await??;
    let _: TurnStartResponse = to_response::<TurnStartResponse>(turn_resp)?;
    timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_notification_message("turn/completed"),
    )
    .await??;

    let content = std::fs::read_to_string(&rollout_path)?;
    let first_line = content
        .lines()
        .next()
        .expect("rollout JSONL should have session_meta header");
    let header: serde_json::Value = serde_json::from_str(first_line)?;
    assert_eq!(header["type"], json!("session_meta"));
    assert_eq!(
        header["payload"]["originator"],
        json!("wai-island-job"),
        "job lane rollout must persist originator wai-island-job, got: {header}"
    );

    Ok(())
}

fn body_contains(req: &wiremock::Request, text: &str) -> bool {
    String::from_utf8(req.body.clone())
        .ok()
        .is_some_and(|body| body.contains(text))
}

async fn wait_for_dynamic_tool_started(
    mcp: &mut TestAppServer,
    call_id: &str,
) -> Result<ItemStartedNotification> {
    loop {
        let notification = mcp
            .read_stream_until_notification_message("item/started")
            .await?;
        let Some(params) = notification.params else {
            continue;
        };
        let started: ItemStartedNotification = serde_json::from_value(params)?;
        if matches!(&started.item, ThreadItem::DynamicToolCall { id, .. } if id == call_id) {
            return Ok(started);
        }
    }
}

fn create_config_toml(codex_home: &std::path::Path, server_uri: &str) -> std::io::Result<()> {
    let config_toml = codex_home.join("config.toml");
    std::fs::write(
        config_toml,
        format!(
            r#"
model = "mock-model"
approval_policy = "never"
sandbox_mode = "danger-full-access"

model_provider = "mock_provider"

[model_providers.mock_provider]
name = "Mock provider for test"
base_url = "{server_uri}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
"#
        ),
    )
}

async fn start_thread(mcp: &mut TestAppServer) -> Result<String> {
    let req_id = mcp
        .send_thread_start_request(ThreadStartParams {
            model: Some("mock-model".to_string()),
            ..Default::default()
        })
        .await?;
    let resp: JSONRPCResponse = timeout(
        DEFAULT_READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(req_id)),
    )
    .await??;
    let ThreadStartResponse { thread, .. } = to_response::<ThreadStartResponse>(resp)?;
    Ok(thread.id)
}
