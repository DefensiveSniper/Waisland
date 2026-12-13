//! Anthropic Messages 请求体构建的单元测试。

use super::*;
use pretty_assertions::assert_eq;
use wai_protocol::models::FunctionCallOutputPayload;

fn user_text(text: &str) -> ResponseItem {
    ResponseItem::Message {
        id: None,
        role: "user".to_string(),
        content: vec![ContentItem::InputText {
            text: text.to_string(),
        }],
        phase: None,
    }
}

fn assistant_text(text: &str) -> ResponseItem {
    ResponseItem::Message {
        id: None,
        role: "assistant".to_string(),
        content: vec![ContentItem::OutputText {
            text: text.to_string(),
        }],
        phase: None,
    }
}

fn request_with_input(input: Vec<ResponseItem>) -> AnthropicMessagesRequest {
    AnthropicMessagesRequest {
        model: "claude-fable-5".to_string(),
        max_tokens: 32000,
        system: "You are wai.".to_string(),
        input,
        tools: vec![],
        parallel_tool_calls: false,
        adaptive_thinking: false,
        output_effort: None,
    }
}

/// 连续同角色条目必须合并为一条消息，保证 user/assistant 交替
#[test]
fn merges_consecutive_same_role_items() {
    let items = vec![
        user_text("hello"),
        assistant_text("hi"),
        // assistant 文本后紧跟 assistant 工具调用 → 应合并进同一条 assistant 消息
        ResponseItem::FunctionCall {
            id: None,
            name: "shell".to_string(),
            namespace: None,
            arguments: r#"{"command":["ls"]}"#.to_string(),
            call_id: "toolu_1".to_string(),
        },
        ResponseItem::FunctionCallOutput {
            call_id: "toolu_1".to_string(),
            output: FunctionCallOutputPayload {
                body: FunctionCallOutputBody::Text("file.txt".to_string()),
                success: None,
            },
        },
    ];

    let messages = convert_items_to_anthropic_messages(&items);
    assert_eq!(messages.len(), 3);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");
    let assistant_blocks = messages[1]["content"].as_array().unwrap();
    assert_eq!(assistant_blocks.len(), 2);
    assert_eq!(assistant_blocks[0]["type"], "text");
    assert_eq!(assistant_blocks[1]["type"], "tool_use");
    assert_eq!(assistant_blocks[1]["id"], "toolu_1");
    assert_eq!(assistant_blocks[1]["input"]["command"][0], "ls");
    // 工具结果归入 user 轮
    assert_eq!(messages[2]["role"], "user");
    assert_eq!(messages[2]["content"][0]["type"], "tool_result");
    assert_eq!(messages[2]["content"][0]["tool_use_id"], "toolu_1");
    assert_eq!(messages[2]["content"][0]["content"], "file.txt");
}

/// 失败的工具结果需要带 is_error 标记
#[test]
fn tool_result_failure_sets_is_error() {
    let items = vec![ResponseItem::FunctionCallOutput {
        call_id: "toolu_2".to_string(),
        output: FunctionCallOutputPayload {
            body: FunctionCallOutputBody::Text("boom".to_string()),
            success: Some(false),
        },
    }];

    let messages = convert_items_to_anthropic_messages(&items);
    assert_eq!(messages[0]["content"][0]["is_error"], true);
}

/// 带签名的 thinking 块按原样回放；无签名的跳过
#[test]
fn replays_thinking_blocks_with_signature() {
    let items = vec![
        ResponseItem::Reasoning {
            id: "r1".to_string(),
            summary: vec![],
            content: Some(vec![ReasoningItemContent::ReasoningText {
                text: "thinking...".to_string(),
            }]),
            encrypted_content: Some("sig123".to_string()),
        },
        // 无签名 thinking：无法回放，应跳过
        ResponseItem::Reasoning {
            id: "r2".to_string(),
            summary: vec![],
            content: Some(vec![ReasoningItemContent::ReasoningText {
                text: "unsigned".to_string(),
            }]),
            encrypted_content: None,
        },
        // redacted thinking：content 为空、data 走 encrypted_content
        ResponseItem::Reasoning {
            id: "r3".to_string(),
            summary: vec![],
            content: None,
            encrypted_content: Some("opaque-data".to_string()),
        },
    ];

    let messages = convert_items_to_anthropic_messages(&items);
    assert_eq!(messages.len(), 1);
    let blocks = messages[0]["content"].as_array().unwrap();
    assert_eq!(blocks.len(), 2);
    assert_eq!(blocks[0]["type"], "thinking");
    assert_eq!(blocks[0]["thinking"], "thinking...");
    assert_eq!(blocks[0]["signature"], "sig123");
    assert_eq!(blocks[1]["type"], "redacted_thinking");
    assert_eq!(blocks[1]["data"], "opaque-data");
}

/// data URL 图片转换为 base64 source
#[test]
fn converts_data_url_images() {
    let block = image_block_from_url("data:image/png;base64,AAAA").unwrap();
    assert_eq!(block["source"]["type"], "base64");
    assert_eq!(block["source"]["media_type"], "image/png");
    assert_eq!(block["source"]["data"], "AAAA");

    let url_block = image_block_from_url("https://example.com/a.png").unwrap();
    assert_eq!(url_block["source"]["type"], "url");
}

/// 请求体顶层字段：system / tools / tool_choice / thinking
#[test]
fn builds_request_body_top_level_fields() {
    let mut request = request_with_input(vec![user_text("hi")]);
    request.tools = vec![serde_json::json!({
        "name": "shell",
        "description": "run shell",
        "input_schema": {"type": "object"},
    })];
    request.adaptive_thinking = true;
    request.output_effort = Some("low".to_string());

    let body = build_anthropic_messages_body(&request);
    assert_eq!(body["model"], "claude-fable-5");
    assert_eq!(body["max_tokens"], 32000);
    assert_eq!(body["stream"], true);
    assert_eq!(
        body["system"],
        json!([{
            "type": "text",
            "text": "You are wai.",
            "cache_control": {"type": "ephemeral"},
        }])
    );
    assert_eq!(body["tools"][0]["name"], "shell");
    assert_eq!(
        body["tools"][0]["cache_control"],
        json!({"type": "ephemeral"})
    );
    // parallel_tool_calls=false → 显式关闭并行工具调用
    assert_eq!(body["tool_choice"]["type"], "auto");
    assert_eq!(body["tool_choice"]["disable_parallel_tool_use"], true);
    assert_eq!(body["thinking"]["type"], "adaptive");
    assert_eq!(body["output_config"]["effort"], "low");
    assert_eq!(
        body["messages"][0]["content"][0]["cache_control"],
        json!({"type": "ephemeral"})
    );
}

/// 不带工具时：tool_choice / tools / thinking / output_config 字段必须整体省略
#[test]
fn omits_tools_and_thinking_when_unset() {
    let request = request_with_input(vec![user_text("hi")]);
    let body = build_anthropic_messages_body(&request);
    assert!(body.get("tools").is_none());
    assert!(body.get("tool_choice").is_none());
    assert!(body.get("thinking").is_none());
    assert!(body.get("output_config").is_none());
}

/// 多轮历史挂双滚动断点（len-3 与 len-1），连同 tools/system 总数不超过 4 个。
#[test]
fn attaches_rolling_cache_breakpoints_across_turns() {
    let mut request = request_with_input(vec![
        user_text("u1"),
        assistant_text("a1"),
        user_text("u2"),
        assistant_text("a2"),
        user_text("u3"),
    ]);
    request.tools = vec![
        json!({"name": "t1", "description": "d1", "input_schema": {"type": "object"}}),
        json!({"name": "t2", "description": "d2", "input_schema": {"type": "object"}}),
    ];

    let body = build_anthropic_messages_body(&request);
    assert!(body["tools"][0].get("cache_control").is_none());
    assert_eq!(
        body["tools"][1]["cache_control"],
        json!({"type": "ephemeral"})
    );
    assert_eq!(
        body["system"][0]["cache_control"],
        json!({"type": "ephemeral"})
    );
    assert!(body["messages"][0]["content"][0].get("cache_control").is_none());
    assert!(body["messages"][1]["content"][0].get("cache_control").is_none());
    assert_eq!(
        body["messages"][2]["content"][0]["cache_control"],
        json!({"type": "ephemeral"})
    );
    assert!(body["messages"][3]["content"][0].get("cache_control").is_none());
    assert_eq!(
        body["messages"][4]["content"][0]["cache_control"],
        json!({"type": "ephemeral"})
    );
}

/// 消息尾断点必须跳过 thinking / redacted_thinking 块，避免 Anthropic 400。
#[test]
fn skips_thinking_blocks_when_attaching_cache_control() {
    let request = request_with_input(vec![
        assistant_text("answer"),
        ResponseItem::Reasoning {
            id: "r1".to_string(),
            summary: vec![],
            content: Some(vec![ReasoningItemContent::ReasoningText {
                text: "plan".to_string(),
            }]),
            encrypted_content: Some("sig".to_string()),
        },
    ]);

    let body = build_anthropic_messages_body(&request);
    let blocks = body["messages"][0]["content"].as_array().unwrap();
    assert_eq!(blocks.len(), 2);
    assert_eq!(blocks[0]["cache_control"], json!({"type": "ephemeral"}));
    assert!(blocks[1].get("cache_control").is_none());
}

/// Responses wire 旧会话里的 namespace 调用按摊平名回放，与本协议下发的工具名一致。
#[test]
fn namespaced_function_call_replays_with_flattened_name() {
    let messages = convert_items_to_anthropic_messages(&[
        user_text("go"),
        ResponseItem::FunctionCall {
            id: None,
            name: "create_reminder".to_string(),
            namespace: Some("mcp__waisland__".to_string()),
            arguments: "{}".to_string(),
            call_id: "toolu_1".to_string(),
        },
    ]);
    assert_eq!(
        messages[1]["content"][0]["name"],
        json!("mcp__waisland__create_reminder")
    );
}

#[test]
fn inter_agent_messages_and_agent_message_items_convert_to_plain_user_blocks() {
    use wai_protocol::AgentPath;
    use wai_protocol::models::AgentMessageInputContent;
    use wai_protocol::protocol::InterAgentCommunication;

    let legacy_agent_msg = ResponseItem::AgentMessage {
        author: "/root".to_string(),
        recipient: "/root/scout".to_string(),
        content: vec![AgentMessageInputContent::EncryptedContent {
            encrypted_content: "Search papers on topic X.".to_string(),
        }],
    };
    let subagent_messages = convert_items_to_anthropic_messages(&[legacy_agent_msg]);
    assert_eq!(subagent_messages.len(), 1);
    assert_eq!(subagent_messages[0]["role"], json!("user"));
    assert_eq!(
        subagent_messages[0]["content"][0],
        json!({
            "type": "text",
            "text": "Sender: /root\nRecipient: /root/scout\n\nSearch papers on topic X."
        })
    );

    let notification = InterAgentCommunication::new(
        AgentPath::try_from("/root/scout").unwrap(),
        AgentPath::root(),
        vec![],
        "<subagent_notification>done</subagent_notification>".to_string(),
        /*trigger_turn*/ false,
    );
    let parent_messages = convert_items_to_anthropic_messages(&[
        user_text("start"),
        assistant_text("waiting"),
        ResponseItem::from(notification.to_response_input_item()),
    ]);
    assert_eq!(parent_messages.len(), 3);
    assert_eq!(parent_messages[2]["role"], json!("user"));
    assert_eq!(
        parent_messages[2]["content"][0]["text"],
        json!("Sender: /root/scout\nRecipient: /root\n\n<subagent_notification>done</subagent_notification>")
    );
}
