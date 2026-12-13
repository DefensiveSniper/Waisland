//! Chat Completions SSE 解析的单元测试：用合成分块流验证状态机的端到端行为。

use super::*;
use futures::TryStreamExt;
use pretty_assertions::assert_eq;
use serde_json::json;
use tokio_util::io::ReaderStream;

fn idle() -> Duration {
    Duration::from_millis(500)
}

/// 把分块拼成 SSE 字节流（`done` 决定末尾是否带 `[DONE]`），跑完整个解析循环。
async fn run_sse_raw(chunks: Vec<Value>, done: bool) -> Vec<Result<ResponseEvent, ApiError>> {
    let mut body = String::new();
    for chunk in &chunks {
        body.push_str(&format!("data: {chunk}\n\n"));
    }
    if done {
        body.push_str("data: [DONE]\n\n");
    }

    let (tx, mut rx) = mpsc::channel::<Result<ResponseEvent, ApiError>>(64);
    let stream = ReaderStream::new(std::io::Cursor::new(body))
        .map_err(|err| wai_client::TransportError::Network(err.to_string()));
    tokio::spawn(process_chat_completions_sse(Box::pin(stream), tx, idle()));

    let mut out = Vec::new();
    while let Some(ev) = rx.recv().await {
        out.push(ev);
    }
    out
}

async fn run_sse(chunks: Vec<Value>) -> Vec<ResponseEvent> {
    run_sse_raw(chunks, true)
        .await
        .into_iter()
        .map(|ev| ev.expect("unexpected error event"))
        .collect()
}

fn delta(delta: Value) -> Value {
    json!({
        "id": "chatcmpl-1",
        "object": "chat.completion.chunk",
        "choices": [{ "index": 0, "delta": delta, "finish_reason": null }],
    })
}

fn finish(reason: &str) -> Value {
    json!({
        "id": "chatcmpl-1",
        "choices": [{ "index": 0, "delta": {}, "finish_reason": reason }],
    })
}

fn usage_chunk() -> Value {
    json!({
        "id": "chatcmpl-1",
        "choices": [],
        "usage": {
            "prompt_tokens": 100,
            "completion_tokens": 20,
            "total_tokens": 120,
            "prompt_tokens_details": { "cached_tokens": 40 },
            "completion_tokens_details": { "reasoning_tokens": 5 }
        }
    })
}

fn completed(events: &[ResponseEvent]) -> (Option<TokenUsage>, Option<bool>) {
    match events.last() {
        Some(ResponseEvent::Completed {
            token_usage,
            end_turn,
            ..
        }) => (token_usage.clone(), *end_turn),
        other => panic!("最后一个事件必须是 Completed，实际: {other:?}"),
    }
}

/// 纯文本：Created → Added → 文本增量 → Done → Completed（带用量，end_turn=true）
#[tokio::test]
async fn text_reply_streams_and_completes_with_usage() {
    let events = run_sse(vec![
        delta(json!({ "role": "assistant", "content": "" })),
        delta(json!({ "content": "你" })),
        delta(json!({ "content": "好" })),
        finish("stop"),
        usage_chunk(),
    ])
    .await;

    assert!(matches!(events[0], ResponseEvent::Created));
    let deltas: Vec<&str> = events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputTextDelta { delta, .. } => Some(delta.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(deltas, vec!["你", "好"]);

    let added_id = events.iter().find_map(|e| match e {
        ResponseEvent::OutputItemAdded(ResponseItem::Message { id, .. }) => id.clone(),
        _ => None,
    });
    let done = events.iter().find_map(|e| match e {
        ResponseEvent::OutputItemDone(ResponseItem::Message { id, content, .. }) => {
            Some((id.clone(), content.clone()))
        }
        _ => None,
    });
    let (done_id, content) = done.expect("文本条目必须收尾");
    assert_eq!(added_id, done_id, "Added 与 Done 必须同 id");
    assert_eq!(
        content,
        vec![ContentItem::OutputText {
            text: "你好".to_string()
        }]
    );

    let (usage, end_turn) = completed(&events);
    assert_eq!(end_turn, Some(true));
    assert_eq!(
        usage,
        Some(TokenUsage {
            input_tokens: 100,
            cached_input_tokens: 40,
            output_tokens: 20,
            reasoning_output_tokens: 5,
            total_tokens: 120,
        })
    );
}

/// 思考（reasoning_content）→ 正文：思考条目先收尾，内容进 Reasoning.content，无加密载荷。
#[tokio::test]
async fn reasoning_content_becomes_reasoning_item_before_text() {
    let events = run_sse(vec![
        delta(json!({ "reasoning_content": "想一" })),
        delta(json!({ "reasoning_content": "想" })),
        delta(json!({ "content": "答案" })),
        finish("stop"),
    ])
    .await;

    let done_kinds: Vec<&str> = events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputItemDone(ResponseItem::Reasoning { .. }) => Some("reasoning"),
            ResponseEvent::OutputItemDone(ResponseItem::Message { .. }) => Some("message"),
            _ => None,
        })
        .collect();
    assert_eq!(done_kinds, vec!["reasoning", "message"]);

    let reasoning = events.iter().find_map(|e| match e {
        ResponseEvent::OutputItemDone(ResponseItem::Reasoning {
            content,
            encrypted_content,
            ..
        }) => Some((content.clone(), encrypted_content.clone())),
        _ => None,
    });
    assert_eq!(
        reasoning,
        Some((
            Some(vec![ReasoningItemContent::ReasoningText {
                text: "想一想".to_string()
            }]),
            None
        ))
    );
    // 没有 usage 末块时不伪造全零用量
    assert_eq!(completed(&events).0, None);
}

/// OpenRouter / Ollama 用 `reasoning` 字段名，同样识别为思考。
#[tokio::test]
async fn reasoning_field_alias_is_recognized() {
    let events = run_sse(vec![delta(json!({ "reasoning": "嗯" })), finish("stop")]).await;
    assert!(events.iter().any(|e| matches!(
        e,
        ResponseEvent::ReasoningContentDelta { delta, .. } if delta == "嗯"
    )));
}

/// 两个并行工具调用按 index 分片累积：按顺序整块发出，end_turn=false。
#[tokio::test]
async fn parallel_tool_calls_accumulate_by_index() {
    let events = run_sse(vec![
        delta(json!({ "content": "我查一下" })),
        delta(json!({ "tool_calls": [{
            "index": 0, "id": "call_a", "type": "function",
            "function": { "name": "shell", "arguments": "" }
        }]})),
        delta(json!({ "tool_calls": [{ "index": 0, "function": { "arguments": "{\"cmd\":" } }]})),
        delta(json!({ "tool_calls": [{ "index": 0, "function": { "arguments": "\"ls\"}" } }]})),
        delta(json!({ "tool_calls": [{
            "index": 1, "id": "call_b", "type": "function",
            "function": { "name": "read_file", "arguments": "{}" }
        }]})),
        finish("tool_calls"),
        usage_chunk(),
    ])
    .await;

    let calls: Vec<(String, String, String)> = events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputItemDone(ResponseItem::FunctionCall {
                name,
                arguments,
                call_id,
                ..
            }) => Some((call_id.clone(), name.clone(), arguments.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(
        calls,
        vec![
            (
                "call_a".to_string(),
                "shell".to_string(),
                "{\"cmd\":\"ls\"}".to_string()
            ),
            (
                "call_b".to_string(),
                "read_file".to_string(),
                "{}".to_string()
            ),
        ]
    );

    // 文本条目必须在工具调用之前收尾（历史顺序：文本 → 调用）
    let text_done = events
        .iter()
        .position(|e| {
            matches!(
                e,
                ResponseEvent::OutputItemDone(ResponseItem::Message { .. })
            )
        })
        .expect("文本收尾");
    let first_call = events
        .iter()
        .position(|e| {
            matches!(
                e,
                ResponseEvent::OutputItemAdded(ResponseItem::FunctionCall { .. })
            )
        })
        .expect("工具调用");
    assert!(text_done < first_call);
    assert_eq!(completed(&events).1, Some(false));
}

/// 网关在工具调用时仍给 finish_reason=stop：end_turn 以「是否出现工具调用」为准。
#[tokio::test]
async fn tool_call_with_stop_finish_reason_still_continues_turn() {
    let events = run_sse(vec![
        delta(json!({ "tool_calls": [{
            "index": 0, "id": "call_a",
            "function": { "name": "noop", "arguments": "" }
        }]})),
        finish("stop"),
    ])
    .await;
    let args = events.iter().find_map(|e| match e {
        ResponseEvent::OutputItemDone(ResponseItem::FunctionCall { arguments, .. }) => {
            Some(arguments.clone())
        }
        _ => None,
    });
    assert_eq!(args.as_deref(), Some("{}"), "空入参规整为 {{}}");
    assert_eq!(completed(&events).1, Some(false));
}

/// 同一 index 换了新 id（部分网关把多个调用都标成 index 0）：视为两个调用。
#[tokio::test]
async fn same_index_with_new_id_starts_new_call() {
    let events = run_sse(vec![
        delta(json!({ "tool_calls": [{
            "index": 0, "id": "call_a", "function": { "name": "a", "arguments": "{}" }
        }]})),
        delta(json!({ "tool_calls": [{
            "index": 0, "id": "call_b", "function": { "name": "b", "arguments": "{}" }
        }]})),
        finish("tool_calls"),
    ])
    .await;
    let ids: Vec<String> = events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputItemDone(ResponseItem::FunctionCall { call_id, .. }) => {
                Some(call_id.clone())
            }
            _ => None,
        })
        .collect();
    assert_eq!(ids, vec!["call_a".to_string(), "call_b".to_string()]);
}

/// 没有 id 的工具调用合成稳定 call_id。
#[tokio::test]
async fn missing_tool_call_id_is_synthesized() {
    let events = run_sse(vec![
        delta(json!({ "tool_calls": [{ "index": 0, "function": { "name": "a", "arguments": "{}" } }]})),
        finish("tool_calls"),
    ])
    .await;
    let call_id = events.iter().find_map(|e| match e {
        ResponseEvent::OutputItemDone(ResponseItem::FunctionCall { call_id, .. }) => {
            Some(call_id.clone())
        }
        _ => None,
    });
    assert_eq!(call_id.as_deref(), Some("chatcmpl-1-fc-0"));
}

/// 不发 [DONE] 直接 EOF 的网关：同样正常收尾。
#[tokio::test]
async fn eof_without_done_still_completes() {
    let events: Vec<ResponseEvent> = run_sse_raw(
        vec![delta(json!({ "content": "ok" })), finish("stop")],
        false,
    )
    .await
    .into_iter()
    .map(|ev| ev.expect("unexpected error"))
    .collect();
    assert_eq!(completed(&events).1, Some(true));
}

/// 流内错误：上下文超限映射为专属错误类型（便于上层自动压缩），且不发 Completed。
#[tokio::test]
async fn in_stream_context_error_maps_to_context_window_exceeded() {
    let events = run_sse_raw(
        vec![json!({
            "error": {
                "message": "This model's maximum context length is 128000 tokens.",
                "type": "invalid_request_error",
                "code": "context_length_exceeded"
            }
        })],
        true,
    )
    .await;
    assert_eq!(events.len(), 1);
    assert!(matches!(events[0], Err(ApiError::ContextWindowExceeded)));
}

/// OpenRouter 风格数字 code：429 可重试。
#[test]
fn numeric_rate_limit_code_is_retryable() {
    let error = map_chat_error(&json!({ "code": 429, "message": "Rate limit exceeded" }));
    assert!(matches!(error, ApiError::Retryable { .. }));
}

/// 空流（连接上了但一个分块都没有）报错而不是假装完成。
#[tokio::test]
async fn empty_stream_is_an_error() {
    let events = run_sse_raw(vec![], true).await;
    assert!(matches!(events.as_slice(), [Err(ApiError::Stream(_))]));
}

/// Gemini OpenAI 兼容层：工具调用不带 index、思考签名在 extra_content。签名必须落成紧邻
/// 该调用之前的 Reasoning 条目，供下一轮回放。
#[tokio::test]
async fn gemini_extra_content_is_kept_before_its_call() {
    let events = run_sse(vec![
        delta(json!({ "role": "assistant", "tool_calls": [{
            "extra_content": { "google": { "thought_signature": "SIG" } },
            "function": { "arguments": "{\"city\":\"Paris\"}", "name": "get_weather" },
            "id": "function-call-1", "type": "function"
        }]})),
        finish("tool_calls"),
    ])
    .await;
    let done: Vec<&ResponseItem> = events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputItemDone(item) => Some(item),
            _ => None,
        })
        .collect();
    let [
        ResponseItem::Reasoning {
            encrypted_content, ..
        },
        ResponseItem::FunctionCall { call_id, .. },
    ] = done.as_slice()
    else {
        panic!("应为 [签名 Reasoning, FunctionCall]，实际: {done:?}");
    };
    assert_eq!(
        encrypted_content.as_deref(),
        Some(r#"wai-chat-extra-content:{"google":{"thought_signature":"SIG"}}"#)
    );
    assert_eq!(call_id, "function-call-1");
}

fn done_items(events: &[ResponseEvent]) -> Vec<ResponseItem> {
    events
        .iter()
        .filter_map(|e| match e {
            ResponseEvent::OutputItemDone(item) => Some(item.clone()),
            _ => None,
        })
        .collect()
}

/// 正文以 `<think>` 开头：标签内切成带内联标记的思考条目，`</think>` 后的空白吞掉，
/// 其余是正文；标签被拆在分片边界上也能认出来。
#[tokio::test]
async fn leading_inline_think_is_split_into_reasoning() {
    let events = run_sse(vec![
        delta(json!({ "content": "\n<th" })),
        delta(json!({ "content": "ink>\n先想" })),
        delta(json!({ "content": "一想\n</thi" })),
        delta(json!({ "content": "nk>\n\n答" })),
        delta(json!({ "content": "案" })),
        finish("stop"),
    ])
    .await;
    assert_eq!(
        done_items(&events),
        vec![
            ResponseItem::Reasoning {
                id: "chatcmpl-1-reasoning-1".to_string(),
                summary: vec![],
                content: Some(vec![ReasoningItemContent::ReasoningText {
                    text: "\n先想一想\n".to_string()
                }]),
                encrypted_content: Some(INLINE_THINK_MARKER.to_string()),
            },
            ResponseItem::Message {
                id: Some("chatcmpl-1-text-2".to_string()),
                role: "assistant".to_string(),
                content: vec![ContentItem::OutputText {
                    text: "答案".to_string()
                }],
                phase: None,
            },
        ]
    );
}

/// 正文不以 `<think>` 开头：中途出现的标签原样当正文。
#[tokio::test]
async fn think_tag_in_the_middle_stays_text() {
    let events = run_sse(vec![
        delta(json!({ "content": "用 <think> 标签" })),
        delta(json!({ "content": "包住思考" })),
        finish("stop"),
    ])
    .await;
    let texts: Vec<ResponseItem> = done_items(&events);
    assert_eq!(texts.len(), 1);
    assert!(matches!(
        &texts[0],
        ResponseItem::Message { content, .. }
            if content == &vec![ContentItem::OutputText { text: "用 <think> 标签包住思考".to_string() }]
    ));
}

/// 思考没闭合就结束（输出被截断）：已收到的部分仍算思考；随后的工具调用照常发出。
#[tokio::test]
async fn unclosed_inline_think_settles_as_reasoning() {
    let events = run_sse(vec![
        delta(json!({ "content": "<think>想到一半</" })),
        delta(json!({ "tool_calls": [{
            "index": 0, "id": "call_a", "function": { "name": "noop", "arguments": "{}" }
        }]})),
        finish("tool_calls"),
    ])
    .await;
    let done = done_items(&events);
    assert!(matches!(
        &done[0],
        ResponseItem::Reasoning { content: Some(c), encrypted_content: Some(m), .. }
            if m == INLINE_THINK_MARKER
                && c == &vec![ReasoningItemContent::ReasoningText { text: "想到一半</".to_string() }]
    ));
    assert!(matches!(&done[1], ResponseItem::FunctionCall { call_id, .. } if call_id == "call_a"));
}
