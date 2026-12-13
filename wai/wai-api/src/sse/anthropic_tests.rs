//! Anthropic SSE 解析的单元测试：用合成事件流验证状态机的端到端行为。

use super::*;
use futures::TryStreamExt;
use pretty_assertions::assert_eq;
use serde_json::json;
use tokio_util::io::ReaderStream;

fn idle() -> Duration {
    Duration::from_millis(500)
}

/// 把 JSON 事件序列拼成 SSE 字节流，跑完整个解析循环，返回原始结果序列。
async fn run_sse_raw(events: Vec<serde_json::Value>) -> Vec<Result<ResponseEvent, ApiError>> {
    let mut body = String::new();
    for e in &events {
        let kind = e
            .get("type")
            .and_then(|v| v.as_str())
            .expect("fixture event missing type");
        body.push_str(&format!("event: {kind}\ndata: {e}\n\n"));
    }

    let (tx, mut rx) = mpsc::channel::<Result<ResponseEvent, ApiError>>(32);
    let stream = ReaderStream::new(std::io::Cursor::new(body))
        .map_err(|err| wai_client::TransportError::Network(err.to_string()));
    tokio::spawn(process_anthropic_sse(Box::pin(stream), tx, idle()));

    let mut out = Vec::new();
    while let Some(ev) = rx.recv().await {
        out.push(ev);
    }
    out
}

/// 同上，但断言全部成功并解包。
async fn run_sse(events: Vec<serde_json::Value>) -> Vec<ResponseEvent> {
    run_sse_raw(events)
        .await
        .into_iter()
        .map(|ev| ev.expect("unexpected error event"))
        .collect()
}

fn message_start() -> serde_json::Value {
    json!({
        "type": "message_start",
        "message": {
            "id": "msg_test_1",
            "usage": {
                "input_tokens": 100,
                "cache_read_input_tokens": 40,
                "cache_creation_input_tokens": 10
            }
        }
    })
}

/// 纯文本回复：Created → 文本增量 → OutputItemDone → Completed
#[tokio::test]
async fn streams_plain_text_turn() {
    let events = run_sse(vec![
        message_start(),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hel"}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "lo"}}),
        json!({"type": "content_block_stop", "index": 0}),
        json!({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 7}}),
        json!({"type": "message_stop"}),
    ])
    .await;

    assert!(matches!(events[0], ResponseEvent::Created));
    // block 开始时先注册活跃条目（id 与收尾条目一致）
    let ResponseEvent::OutputItemAdded(ResponseItem::Message { id: added_id, .. }) = &events[1]
    else {
        panic!("expected OutputItemAdded(Message), got {:?}", events[1]);
    };
    assert!(matches!(
        &events[2],
        ResponseEvent::OutputTextDelta { item_id, delta }
            if Some(item_id) == added_id.as_ref() && delta == "Hel"
    ));
    assert!(matches!(
        &events[3],
        ResponseEvent::OutputTextDelta { item_id, delta }
            if Some(item_id) == added_id.as_ref() && delta == "lo"
    ));
    let ResponseEvent::OutputItemDone(ResponseItem::Message {
        id: done_id,
        role,
        content,
        ..
    }) = &events[4]
    else {
        panic!("expected OutputItemDone(Message), got {:?}", events[4]);
    };
    assert_eq!(added_id, done_id, "added 与 done 必须携带同一 item id");
    assert_eq!(role, "assistant");
    assert_eq!(
        content,
        &vec![ContentItem::OutputText {
            text: "Hello".to_string()
        }]
    );
    let ResponseEvent::Completed {
        response_id,
        token_usage,
        end_turn,
    } = &events[5]
    else {
        panic!("expected Completed, got {:?}", events[5]);
    };
    assert_eq!(response_id, "msg_test_1");
    assert_eq!(*end_turn, Some(true));
    // 用量口径：input 含缓存（100+40+10），cached 单记 40
    let usage = token_usage.as_ref().unwrap();
    assert_eq!(usage.input_tokens, 150);
    assert_eq!(usage.cached_input_tokens, 40);
    assert_eq!(usage.output_tokens, 7);
    assert_eq!(usage.total_tokens, 157);
}

/// 工具调用轮：input_json_delta 增量 + FunctionCall 收尾 + end_turn=false
#[tokio::test]
async fn streams_tool_use_turn() {
    let events = run_sse(vec![
        message_start(),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "toolu_9", "name": "shell", "input": {}}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": "{\"command\":"}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": "[\"ls\"]}"}}),
        json!({"type": "content_block_stop", "index": 0}),
        json!({"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 12}}),
        json!({"type": "message_stop"}),
    ])
    .await;

    // tool_use 同样先注册骨架条目（arguments 为空）
    assert!(matches!(
        &events[1],
        ResponseEvent::OutputItemAdded(ResponseItem::FunctionCall { call_id, arguments, .. })
            if call_id == "toolu_9" && arguments.is_empty()
    ));
    assert!(matches!(
        &events[2],
        ResponseEvent::ToolCallInputDelta { item_id, call_id, delta }
            if item_id == "toolu_9" && call_id.as_deref() == Some("toolu_9") && delta == "{\"command\":"
    ));
    let ResponseEvent::OutputItemDone(ResponseItem::FunctionCall {
        name,
        arguments,
        call_id,
        ..
    }) = &events[4]
    else {
        panic!("expected OutputItemDone(FunctionCall), got {:?}", events[4]);
    };
    assert_eq!(name, "shell");
    assert_eq!(arguments, "{\"command\":[\"ls\"]}");
    assert_eq!(call_id, "toolu_9");
    assert!(matches!(
        &events[5],
        ResponseEvent::Completed { end_turn: Some(false), .. }
    ));
}

/// 无参工具：空 arguments 规整为 "{}"
#[tokio::test]
async fn tool_use_with_empty_input_normalizes_arguments() {
    let events = run_sse(vec![
        message_start(),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "toolu_0", "name": "noop", "input": {}}}),
        json!({"type": "content_block_stop", "index": 0}),
        json!({"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 1}}),
        json!({"type": "message_stop"}),
    ])
    .await;

    let ResponseEvent::OutputItemDone(ResponseItem::FunctionCall { arguments, .. }) = &events[2]
    else {
        panic!("expected FunctionCall, got {:?}", events[2]);
    };
    assert_eq!(arguments, "{}");
}

/// thinking 块：增量下发 + 签名累积进 Reasoning.encrypted_content
#[tokio::test]
async fn streams_thinking_block_with_signature() {
    let events = run_sse(vec![
        message_start(),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "let me think"}}),
        json!({"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sigAAA"}}),
        json!({"type": "content_block_stop", "index": 0}),
        json!({"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}),
        json!({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "answer"}}),
        json!({"type": "content_block_stop", "index": 1}),
        json!({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 20}}),
        json!({"type": "message_stop"}),
    ])
    .await;

    assert!(matches!(
        &events[1],
        ResponseEvent::OutputItemAdded(ResponseItem::Reasoning { .. })
    ));
    assert!(matches!(
        &events[2],
        ResponseEvent::ReasoningContentDelta {
            item_id: _,
            delta,
            content_index: 0,
        } if delta == "let me think"
    ));
    let ResponseEvent::OutputItemDone(ResponseItem::Reasoning {
        content,
        encrypted_content,
        ..
    }) = &events[3]
    else {
        panic!("expected Reasoning, got {:?}", events[3]);
    };
    assert_eq!(
        content,
        &Some(vec![ReasoningItemContent::ReasoningText {
            text: "let me think".to_string()
        }])
    );
    assert_eq!(encrypted_content.as_deref(), Some("sigAAA"));
}

/// error 事件：暂存并在流关闭时作为最终错误下发
#[tokio::test]
async fn surfaces_overloaded_error() {
    let results = run_sse_raw(vec![
        message_start(),
        json!({"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}),
    ])
    .await;

    assert!(matches!(results[0], Ok(ResponseEvent::Created)));
    assert!(matches!(results[1], Err(ApiError::ServerOverloaded)));
}

/// 上下文超限错误要映射为 ContextWindowExceeded，便于上层触发压缩
#[tokio::test]
async fn maps_context_window_error() {
    let results = run_sse_raw(vec![json!({
        "type": "error",
        "error": {"type": "invalid_request_error", "message": "prompt is too long: 1200000 tokens > 1000000 maximum"}
    })])
    .await;

    assert!(matches!(results[0], Err(ApiError::ContextWindowExceeded)));
}

/// 流在 message_stop 之前断开视为异常
#[tokio::test]
async fn premature_close_is_an_error() {
    let results = run_sse_raw(vec![
        message_start(),
        json!({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
    ])
    .await;

    let last = results.last().unwrap();
    assert!(matches!(last, Err(ApiError::Stream(msg)) if msg.contains("stream closed")));
}
