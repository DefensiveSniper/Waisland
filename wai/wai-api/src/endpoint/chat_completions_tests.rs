//! Chat Completions 请求体构建的单元测试。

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

fn reasoning(text: &str, encrypted: Option<&str>) -> ResponseItem {
    ResponseItem::Reasoning {
        id: "r1".to_string(),
        summary: vec![],
        content: Some(vec![ReasoningItemContent::ReasoningText {
            text: text.to_string(),
        }]),
        encrypted_content: encrypted.map(str::to_string),
    }
}

fn function_call(call_id: &str, name: &str, arguments: &str) -> ResponseItem {
    ResponseItem::FunctionCall {
        id: None,
        name: name.to_string(),
        namespace: None,
        arguments: arguments.to_string(),
        call_id: call_id.to_string(),
    }
}

fn function_output(call_id: &str, body: FunctionCallOutputBody) -> ResponseItem {
    ResponseItem::FunctionCallOutput {
        call_id: call_id.to_string(),
        output: FunctionCallOutputPayload {
            body,
            success: Some(true),
        },
    }
}

fn request(input: Vec<ResponseItem>) -> ChatCompletionsRequest {
    ChatCompletionsRequest {
        model: "deepseek-chat".to_string(),
        system: "You are wai.".to_string(),
        input,
        tools: vec![],
        parallel_tool_calls: true,
        reasoning_effort: None,
    }
}

fn roles(messages: &[Value]) -> Vec<&str> {
    messages
        .iter()
        .map(|m| m["role"].as_str().unwrap())
        .collect()
}

/// 基础形状：system 首条、流式、带 usage；无工具时不发 tools / tool_choice。
#[test]
fn body_has_system_first_and_streams_usage() {
    let body = build_chat_completions_body(&request(vec![user_text("hi")]));
    assert_eq!(body["model"], json!("deepseek-chat"));
    assert_eq!(body["stream"], json!(true));
    assert_eq!(body["stream_options"], json!({ "include_usage": true }));
    assert_eq!(
        body["messages"],
        json!([
            { "role": "system", "content": "You are wai." },
            { "role": "user", "content": "hi" },
        ])
    );
    assert!(body.get("tools").is_none());
    assert!(body.get("tool_choice").is_none());
    assert!(body.get("reasoning_effort").is_none());
}

/// 有工具才发 tools + tool_choice；关闭并行时显式 false；effort 透传。
#[test]
fn body_tool_fields_only_with_tools() {
    let mut req = request(vec![user_text("hi")]);
    req.tools = vec![json!({ "type": "function", "function": { "name": "shell" } })];
    req.parallel_tool_calls = false;
    req.reasoning_effort = Some("high".to_string());
    let body = build_chat_completions_body(&req);
    assert_eq!(body["tool_choice"], json!("auto"));
    assert_eq!(body["parallel_tool_calls"], json!(false));
    assert_eq!(body["reasoning_effort"], json!("high"));
}

/// 一轮输出（思考 + 文本 + 两个调用）合成一条 assistant 消息，其后紧跟两条 tool 消息。
#[test]
fn assistant_turn_merges_reasoning_text_and_tool_calls() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("列目录"),
            reasoning("先 ls", None),
            assistant_text("我来看看"),
            function_call("call_a", "shell", "{\"cmd\":\"ls\"}"),
            function_call("call_b", "noop", ""),
            function_output("call_a", FunctionCallOutputBody::Text("a.txt".to_string())),
            function_output("call_b", FunctionCallOutputBody::Text("ok".to_string())),
            reasoning("完成", None),
            assistant_text("目录里有 a.txt"),
        ],
    );
    assert_eq!(
        roles(&messages),
        vec!["user", "assistant", "tool", "tool", "assistant"]
    );
    assert_eq!(
        messages[1],
        json!({
            "role": "assistant",
            "content": "我来看看",
            "reasoning_content": "先 ls",
            "tool_calls": [
                { "id": "call_a", "type": "function",
                  "function": { "name": "shell", "arguments": "{\"cmd\":\"ls\"}" } },
                { "id": "call_b", "type": "function",
                  "function": { "name": "noop", "arguments": "{}" } },
            ],
        })
    );
    assert_eq!(
        messages[2],
        json!({ "role": "tool", "tool_call_id": "call_a", "content": "a.txt" })
    );
    // DeepSeek / Kimi 要求每条 assistant 消息都带回 reasoning_content
    assert_eq!(messages[4]["reasoning_content"], json!("完成"));
}

/// 只有工具调用没有文本：content 按规范为 null。
#[test]
fn tool_only_assistant_message_has_null_content() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("go"),
            function_call("call_a", "noop", "{}"),
            function_output("call_a", FunctionCallOutputBody::Text("ok".to_string())),
        ],
    );
    assert_eq!(messages[1]["content"], Value::Null);
    assert!(messages[1].get("reasoning_content").is_none());
}

/// 其它协议的加密思考（Responses / Anthropic 签名）chat 端点不认，不回放。
#[test]
fn encrypted_reasoning_from_other_wires_is_not_replayed() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("hi"),
            reasoning("signed thinking", Some("SIG")),
            assistant_text("hello"),
        ],
    );
    assert!(messages[1].get("reasoning_content").is_none());
}

/// 工具结果里的图：tool 消息只放文本，图在这批 tool 消息之后单独成一条 user 消息。
#[test]
fn tool_output_images_follow_all_tool_messages() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("看图"),
            function_call("call_a", "view_image", "{\"path\":\"a.png\"}"),
            function_call("call_b", "shell", "{}"),
            function_output(
                "call_a",
                FunctionCallOutputBody::ContentItems(vec![
                    FunctionCallOutputContentItem::InputImage {
                        image_url: "data:image/jpg;base64,AAAA".to_string(),
                        detail: Some(ImageDetail::High),
                    },
                ]),
            ),
            function_output("call_b", FunctionCallOutputBody::Text("ok".to_string())),
        ],
    );
    assert_eq!(
        roles(&messages),
        vec!["user", "assistant", "tool", "tool", "user"]
    );
    assert!(messages[2]["content"].is_string(), "tool 消息只能是文本");
    let parts = messages[4]["content"]
        .as_array()
        .expect("带图的 user 消息用分块数组");
    let image = parts
        .iter()
        .find(|p| p["type"] == json!("image_url"))
        .expect("图片分块");
    assert_eq!(
        image["image_url"],
        json!({ "url": "data:image/jpeg;base64,AAAA", "detail": "high" })
    );
}

/// 中途补充的 user 输入夹在调用与结果之间：顺延到 tool 消息之后，保证 tool 紧跟 tool_calls。
#[test]
fn user_input_between_call_and_output_is_deferred() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("go"),
            function_call("call_a", "shell", "{}"),
            user_text("顺便看看 b"),
            function_output("call_a", FunctionCallOutputBody::Text("ok".to_string())),
        ],
    );
    assert_eq!(roles(&messages), vec!["user", "assistant", "tool", "user"]);
    assert_eq!(messages[3]["content"], json!("顺便看看 b"));
}

/// 找不到对应调用的工具结果不能当 tool 消息发（会 400），退化为 user 文本。
#[test]
fn orphan_tool_output_becomes_user_text() {
    let messages = convert_items_to_chat_messages(
        "",
        &[function_output(
            "lost",
            FunctionCallOutputBody::Text("data".to_string()),
        )],
    );
    assert_eq!(roles(&messages), vec!["user"]);
    assert!(messages[0]["content"].as_str().unwrap().contains("data"));
}

/// 连续的 user / developer 消息合成一条（部分模板要求 user/assistant 交替）。
#[test]
fn consecutive_user_side_messages_merge() {
    let developer = ResponseItem::Message {
        id: None,
        role: "developer".to_string(),
        content: vec![ContentItem::InputText {
            text: "<permissions>".to_string(),
        }],
        phase: None,
    };
    let messages = convert_items_to_chat_messages("", &[developer, user_text("hi")]);
    assert_eq!(
        messages,
        vec![json!({ "role": "user", "content": "<permissions>\n\nhi" })]
    );
}

/// Responses wire 旧会话里的 namespace 调用与 freeform 调用按本协议的形态回放。
#[test]
fn namespaced_and_custom_calls_replay_in_chat_shape() {
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("go"),
            ResponseItem::FunctionCall {
                id: None,
                name: "create_reminder".to_string(),
                namespace: Some("mcp__waisland__".to_string()),
                arguments: "{}".to_string(),
                call_id: "c1".to_string(),
            },
            ResponseItem::CustomToolCall {
                id: None,
                status: None,
                call_id: "c2".to_string(),
                name: "apply_patch".to_string(),
                input: "*** Begin Patch".to_string(),
            },
        ],
    );
    let calls = messages[1]["tool_calls"].as_array().unwrap();
    assert_eq!(
        calls[0]["function"]["name"],
        json!("mcp__waisland__create_reminder")
    );
    assert_eq!(
        calls[1]["function"]["arguments"],
        json!("{\"input\":\"*** Begin Patch\"}")
    );
}

/// Gemini 3 的思考签名（tool_call.extra_content）由紧邻调用的 Reasoning 条目承载，
/// 回放时原样挂回该调用；不跨条目串到别的调用上。
#[test]
fn extra_content_replays_onto_following_tool_call() {
    let marker = |json: &str| ResponseItem::Reasoning {
        id: "x".to_string(),
        summary: vec![],
        content: Some(vec![]),
        encrypted_content: Some(format!("{EXTRA_CONTENT_MARKER}{json}")),
    };
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("go"),
            marker(r#"{"google":{"thought_signature":"SIG"}}"#),
            function_call("call_a", "a", "{}"),
            function_call("call_b", "b", "{}"),
        ],
    );
    let calls = messages[1]["tool_calls"].as_array().unwrap();
    assert_eq!(
        calls[0]["extra_content"],
        json!({ "google": { "thought_signature": "SIG" } })
    );
    assert!(calls[1].get("extra_content").is_none());
    assert!(messages[1].get("reasoning_content").is_none());
}

/// 内联思考条目回放时拼回正文开头（MiniMax 等要求保留），不走 reasoning_content。
#[test]
fn inline_think_replays_inside_content() {
    let inline = ResponseItem::Reasoning {
        id: "r".to_string(),
        summary: vec![],
        content: Some(vec![ReasoningItemContent::ReasoningText {
            text: "\n先想一想\n".to_string(),
        }]),
        encrypted_content: Some(INLINE_THINK_MARKER.to_string()),
    };
    let messages = convert_items_to_chat_messages(
        "",
        &[user_text("hi"), inline.clone(), assistant_text("答案")],
    );
    assert_eq!(
        messages[1],
        json!({ "role": "assistant", "content": "<think>\n先想一想\n</think>\n\n答案" })
    );

    // 只有思考、紧接工具调用：content 就是思考本身，不置 null
    let messages = convert_items_to_chat_messages(
        "",
        &[
            user_text("hi"),
            inline,
            function_call("call_a", "noop", "{}"),
        ],
    );
    assert_eq!(messages[1]["content"], json!("<think>\n先想一想\n</think>"));
}

#[test]
fn inter_agent_messages_and_agent_message_items_convert_to_plain_user_messages() {
    use wai_protocol::AgentPath;
    use wai_protocol::models::AgentMessageInputContent;
    use wai_protocol::protocol::InterAgentCommunication;

    let legacy_agent_msg = ResponseItem::AgentMessage {
        author: "/root".to_string(),
        recipient: "/root/reader_02".to_string(),
        content: vec![AgentMessageInputContent::EncryptedContent {
            encrypted_content: "You are PaperReader for paper B.".to_string(),
        }],
    };
    let subagent_messages = convert_items_to_chat_messages("sys", &[legacy_agent_msg]);
    assert_eq!(subagent_messages.len(), 2);
    assert_eq!(subagent_messages[1]["role"], json!("user"));
    assert_eq!(
        subagent_messages[1]["content"],
        json!("Sender: /root\nRecipient: /root/reader_02\n\nYou are PaperReader for paper B.")
    );

    let notification = InterAgentCommunication::new(
        AgentPath::try_from("/root/reader_01").unwrap(),
        AgentPath::root(),
        vec![],
        "<subagent_notification>\n{\"agent_path\":\"/root/reader_01\",\"status\":{\"completed\":\"summary\"}}\n</subagent_notification>".to_string(),
        /*trigger_turn*/ false,
    );
    let parent_messages = convert_items_to_chat_messages(
        "sys",
        &[
            user_text("start"),
            function_call("call_wait", "wait_agent", "{}"),
            function_output(
                "call_wait",
                FunctionCallOutputBody::Text(
                    "{\"message\":\"Wait completed.\",\"timed_out\":false}".to_string(),
                ),
            ),
            ResponseItem::from(notification.to_response_input_item()),
        ],
    );
    assert_eq!(parent_messages.len(), 5);
    assert_eq!(parent_messages[3]["role"], json!("tool"));
    assert_eq!(parent_messages[4]["role"], json!("user"));
    assert!(
        parent_messages[4]["content"]
            .as_str()
            .unwrap()
            .contains("Sender: /root/reader_01")
    );
    assert!(
        parent_messages[4]["content"]
            .as_str()
            .unwrap()
            .contains("<subagent_notification>")
    );
}
