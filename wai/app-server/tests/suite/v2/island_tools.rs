//! 内核里的岛内工具经 `island/tool/call` 请客户端执行:条目按 MCP 工具(server `waisland`)出,
//! 不另出动态工具条目,客户端的回复原样进模型上下文。

use anyhow::Context;
use anyhow::Result;
use app_test_support::TestAppServer;
use app_test_support::create_final_assistant_message_sse_response;
use app_test_support::create_mock_responses_server_sequence_unchecked;
use app_test_support::to_response;
use core_test_support::responses;
use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;
use std::path::Path;
use std::time::Duration;
use tempfile::TempDir;
use tokio::time::timeout;
use wai_app_server_protocol::DynamicToolCallOutputContentItem;
use wai_app_server_protocol::DynamicToolCallResponse;
use wai_app_server_protocol::IslandToolCallParams;
use wai_app_server_protocol::ItemCompletedNotification;
use wai_app_server_protocol::ItemStartedNotification;
use wai_app_server_protocol::JSONRPCNotification;
use wai_app_server_protocol::JSONRPCResponse;
use wai_app_server_protocol::McpToolCallStatus;
use wai_app_server_protocol::RequestId;
use wai_app_server_protocol::ServerRequest;
use wai_app_server_protocol::ThreadItem;
use wai_app_server_protocol::ThreadResumeParams;
use wai_app_server_protocol::ThreadStartParams;
use wai_app_server_protocol::ThreadStartResponse;
use wai_app_server_protocol::TurnStartParams;
use wai_app_server_protocol::TurnStartResponse;
use wai_app_server_protocol::UserInput as V2UserInput;
use wai_protocol::models::FunctionCallOutputPayload;
use wiremock::MockServer;

const READ_TIMEOUT: Duration = Duration::from_secs(60);

#[tokio::test]
async fn island_tool_call_round_trips_through_the_client() -> Result<()> {
    let call_id = "island-call-1";
    let tool_args = json!({ "include_closed": true });
    let responses = vec![
        responses::sse(vec![
            responses::ev_response_created("resp-1"),
            json!({
                "type": "response.output_item.done",
                "item": {
                    "type": "function_call",
                    "call_id": call_id,
                    "name": "list_sidechats",
                    "arguments": serde_json::to_string(&tool_args)?,
                }
            }),
            responses::ev_completed("resp-1"),
        ]),
        create_final_assistant_message_sse_response("Done")?,
    ];
    let server = create_mock_responses_server_sequence_unchecked(responses).await;
    let codex_home = TempDir::new()?;
    create_config_toml(codex_home.path(), &server.uri())?;

    let mut mcp = TestAppServer::new(codex_home.path()).await?;
    timeout(READ_TIMEOUT, mcp.initialize()).await??;

    let thread_req = mcp
        .send_thread_start_request(ThreadStartParams::default())
        .await?;
    let thread_resp: JSONRPCResponse = timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(thread_req)),
    )
    .await??;
    let ThreadStartResponse { thread, .. } = to_response::<ThreadStartResponse>(thread_resp)?;

    let turn_req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread.id.clone(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: "看看侧聊".to_string(),
                text_elements: Vec::new(),
            }],
            ..Default::default()
        })
        .await?;
    let turn_resp: JSONRPCResponse = timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(turn_req)),
    )
    .await??;
    let TurnStartResponse { turn } = to_response::<TurnStartResponse>(turn_resp)?;

    let started = wait_for_item(&mut mcp, "item/started", call_id).await?;
    let ThreadItem::McpToolCall {
        server: srv,
        tool,
        status,
        ..
    } = started
    else {
        panic!("expected an MCP tool call item, got {started:?}");
    };
    assert_eq!(
        (srv.as_str(), tool.as_str()),
        ("waisland", "list_sidechats")
    );
    assert_eq!(status, McpToolCallStatus::InProgress);

    let request = timeout(READ_TIMEOUT, mcp.read_stream_until_request_message()).await??;
    let ServerRequest::IslandToolCall { request_id, params } = request else {
        panic!("expected island/tool/call, got {request:?}");
    };
    assert_eq!(
        params,
        IslandToolCallParams {
            thread_id: thread.id.clone(),
            turn_id: turn.id.clone(),
            call_id: call_id.to_string(),
            tool: "list_sidechats".to_string(),
            arguments: tool_args,
        }
    );
    let response = DynamicToolCallResponse {
        content_items: vec![DynamicToolCallOutputContentItem::InputText {
            text: "sidechats-ok".to_string(),
        }],
        success: true,
    };
    mcp.send_response(request_id, serde_json::to_value(response)?)
        .await?;

    let completed = wait_for_item(&mut mcp, "item/completed", call_id).await?;
    let ThreadItem::McpToolCall { status, result, .. } = completed else {
        panic!("expected an MCP tool call item, got {completed:?}");
    };
    assert_eq!(status, McpToolCallStatus::Completed);
    let text = serde_json::to_value(result.context("result")?)?;
    assert_eq!(text["content"][0]["text"], "sidechats-ok");

    timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_notification_message("turn/completed"),
    )
    .await??;

    let bodies = responses_bodies(&server).await?;
    let output = bodies
        .iter()
        .find_map(|body| function_call_output(body, call_id))
        .context("expected function_call_output in follow-up request")?;
    assert!(
        serde_json::to_string(&output)?.contains("sidechats-ok"),
        "{output:?}"
    );
    Ok(())
}

/// 等某个 call id 的条目通知;同一 id 出现动态工具条目即失败(不该有第二行)。
async fn wait_for_item(mcp: &mut TestAppServer, method: &str, call_id: &str) -> Result<ThreadItem> {
    loop {
        let notification: JSONRPCNotification = timeout(
            READ_TIMEOUT,
            mcp.read_stream_until_notification_message(method),
        )
        .await??;
        let Some(params) = notification.params else {
            continue;
        };
        let item = if method == "item/started" {
            serde_json::from_value::<ItemStartedNotification>(params)?.item
        } else {
            serde_json::from_value::<ItemCompletedNotification>(params)?.item
        };
        match &item {
            ThreadItem::DynamicToolCall { id, .. } if id == call_id => {
                panic!("island tools must not emit dynamic tool items")
            }
            ThreadItem::McpToolCall { id, .. } if id == call_id => return Ok(item),
            _ => {}
        }
    }
}

async fn responses_bodies(server: &MockServer) -> Result<Vec<Value>> {
    let requests = server
        .received_requests()
        .await
        .context("failed to fetch received requests")?;
    requests
        .into_iter()
        .filter(|req| req.url.path().ends_with("/responses"))
        .map(|req| {
            req.body_json::<Value>()
                .context("request body should be JSON")
        })
        .collect()
}

fn function_call_output(body: &Value, call_id: &str) -> Option<FunctionCallOutputPayload> {
    body.get("input")?
        .as_array()?
        .iter()
        .find(|item| {
            item.get("type").and_then(Value::as_str) == Some("function_call_output")
                && item.get("call_id").and_then(Value::as_str) == Some(call_id)
        })
        .and_then(|item| item.get("output"))
        .and_then(|output| serde_json::from_value(output.clone()).ok())
}

fn create_config_toml(codex_home: &Path, server_uri: &str) -> std::io::Result<()> {
    std::fs::write(
        codex_home.join("config.toml"),
        format!(
            r#"
model = "mock-model"
approval_policy = "never"
sandbox_mode = "read-only"

model_provider = "mock_provider"

[features]
island_sidechats = true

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

/// 主会话的线程是常年 resume 的老线程:先用普通配置建线程跑一轮,再在新进程里按主会话的 `-c` 参数
/// resume,角色说明只补进上下文一次,工单工具出现在模型拿到的工具里。
#[tokio::test]
async fn resumed_main_thread_gets_its_role_and_ticket_tools() -> Result<()> {
    let server = create_mock_responses_server_sequence_unchecked(vec![
        create_final_assistant_message_sse_response("一")?,
        create_final_assistant_message_sse_response("二")?,
        create_final_assistant_message_sse_response("三")?,
    ])
    .await;
    let codex_home = TempDir::new()?;
    create_config_toml(codex_home.path(), &server.uri())?;

    let thread_id = {
        let mut mcp = TestAppServer::new(codex_home.path()).await?;
        timeout(READ_TIMEOUT, mcp.initialize()).await??;
        let req = mcp
            .send_thread_start_request(ThreadStartParams::default())
            .await?;
        let resp: JSONRPCResponse = timeout(
            READ_TIMEOUT,
            mcp.read_stream_until_response_message(RequestId::Integer(req)),
        )
        .await??;
        let ThreadStartResponse { thread, .. } = to_response::<ThreadStartResponse>(resp)?;
        run_turn(&mut mcp, &thread.id).await?;
        thread.id
    };

    let args = ["-c", "features.island_tickets=true"];
    let mut mcp = TestAppServer::new_with_args(codex_home.path(), &args).await?;
    timeout(READ_TIMEOUT, mcp.initialize()).await??;
    let req = mcp
        .send_thread_resume_request(ThreadResumeParams {
            thread_id: thread_id.clone(),
            developer_instructions: Some(MAIN_ROLE.to_string()),
            ..Default::default()
        })
        .await?;
    timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(req)),
    )
    .await??;
    run_turn(&mut mcp, &thread_id).await?;
    run_turn(&mut mcp, &thread_id).await?;

    let bodies = responses_bodies(&server).await?;
    // 老线程接回来后,客户端给的角色说明补进上下文一次,之后不再重复。
    assert_eq!(
        serde_json::to_string(&bodies[0]["input"])?
            .matches(MAIN_ROLE)
            .count(),
        0
    );
    assert_eq!(
        serde_json::to_string(&bodies[1]["input"])?
            .matches(MAIN_ROLE)
            .count(),
        1
    );
    assert_eq!(
        serde_json::to_string(&bodies[2]["input"])?
            .matches(MAIN_ROLE)
            .count(),
        1
    );
    let names = tool_names(&bodies[1])?;
    assert!(
        names.iter().any(|n| n == "ticket_open"),
        "ticket_open missing from {names:?}"
    );
    Ok(())
}

const MAIN_ROLE: &str = "你是用户的总入口(测试用角色说明)";

async fn run_turn(mcp: &mut TestAppServer, thread_id: &str) -> Result<()> {
    let req = mcp
        .send_turn_start_request(TurnStartParams {
            thread_id: thread_id.to_string(),
            client_user_message_id: None,
            input: vec![V2UserInput::Text {
                text: "你好".to_string(),
                text_elements: Vec::new(),
            }],
            ..Default::default()
        })
        .await?;
    timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_response_message(RequestId::Integer(req)),
    )
    .await??;
    timeout(
        READ_TIMEOUT,
        mcp.read_stream_until_notification_message("turn/completed"),
    )
    .await??;
    Ok(())
}

fn tool_names(body: &Value) -> Result<Vec<String>> {
    Ok(body["tools"]
        .as_array()
        .context("tools")?
        .iter()
        .filter_map(|tool| tool.get("name").and_then(Value::as_str).map(str::to_string))
        .collect())
}
