//! Anthropic Messages SSE 事件流解析。
//!
//! 把 Anthropic 的流式事件（`message_start` / `content_block_*` / `message_delta`
//! / `message_stop`）翻译为 wai 内部统一的 [`ResponseEvent`]，使 Anthropic 协议
//! 的响应与 Responses 协议共用下游全部处理逻辑（会话状态机、UI 渲染、用量统计）。
//!
//! 事件映射总表：
//!
//! | Anthropic 事件                      | wai 事件                                  |
//! |-------------------------------------|-------------------------------------------|
//! | `message_start`                     | `Created`（并记录 response_id / 输入用量）|
//! | `content_block_delta:text_delta`    | `OutputTextDelta`                         |
//! | `content_block_delta:thinking_delta`| `ReasoningContentDelta`                   |
//! | `content_block_delta:input_json_delta` | `ToolCallInputDelta`                   |
//! | `content_block_stop`（text）        | `OutputItemDone(Message)`                 |
//! | `content_block_stop`（thinking）    | `OutputItemDone(Reasoning)`               |
//! | `content_block_stop`（tool_use）    | `OutputItemDone(FunctionCall)`            |
//! | `message_stop`                      | `Completed`（带 token 用量与 end_turn）   |
//! | `error`                             | 映射为对应的 [`ApiError`]                 |

use crate::common::ResponseEvent;
use crate::common::ResponseStream;
use crate::error::ApiError;
use eventsource_stream::Eventsource;
use futures::StreamExt;
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeMap;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::timeout;
use tracing::debug;
use tracing::trace;
use wai_client::ByteStream;
use wai_client::StreamResponse;
use wai_protocol::models::ContentItem;
use wai_protocol::models::ReasoningItemContent;
use wai_protocol::models::ResponseItem;
use wai_protocol::protocol::TokenUsage;

/// Anthropic 官方返回的请求 ID 响应头。
const ANTHROPIC_REQUEST_ID_HEADER: &str = "request-id";

/// 启动 Anthropic SSE 解析任务，返回与 Responses 路径同构的事件流。
pub fn spawn_anthropic_response_stream(
    stream_response: StreamResponse,
    idle_timeout: Duration,
) -> ResponseStream {
    let upstream_request_id = stream_response
        .headers
        .get(ANTHROPIC_REQUEST_ID_HEADER)
        .or_else(|| stream_response.headers.get("x-request-id"))
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);

    let (tx_event, rx_event) = mpsc::channel::<Result<ResponseEvent, ApiError>>(1600);
    tokio::spawn(async move {
        process_anthropic_sse(stream_response.bytes, tx_event, idle_timeout).await;
    });

    ResponseStream {
        rx_event,
        upstream_request_id,
    }
}

/// Anthropic SSE 单条事件的反序列化外壳（按需取字段，未知字段忽略）。
#[derive(Debug, Deserialize)]
struct AnthropicStreamEvent {
    #[serde(rename = "type")]
    kind: String,
    message: Option<Value>,
    index: Option<u64>,
    content_block: Option<Value>,
    delta: Option<Value>,
    usage: Option<Value>,
    error: Option<Value>,
}

/// 流式生成过程中单个 content block 的累积状态。
///
/// `item_id` 在 block 开始时生成并保持稳定：core 的回合状态机要求
/// `OutputItemAdded` 与 `OutputItemDone` 携带同一 id，否则 UI 会出现
/// "开始"与"完成"对不上的重复条目。
enum BlockState {
    Text {
        item_id: String,
        text: String,
    },
    Thinking {
        item_id: String,
        text: String,
        signature: String,
    },
    RedactedThinking {
        item_id: String,
        data: String,
    },
    ToolUse {
        id: String,
        name: String,
        json: String,
    },
    /// 未识别的 block 类型（如服务端工具结果），收尾时安全跳过
    Unknown,
}

/// 一次模型响应（message）的聚合状态。
#[derive(Default)]
struct TurnState {
    response_id: String,
    /// Anthropic 的 input_tokens 不含缓存命中部分，三者分开记录
    input_tokens: i64,
    cache_read_tokens: i64,
    cache_creation_tokens: i64,
    output_tokens: i64,
    stop_reason: Option<String>,
    /// index → 进行中的 content block
    blocks: BTreeMap<u64, BlockState>,
}

impl TurnState {
    /// 汇总为 wai 的 TokenUsage。
    ///
    /// 口径对齐 Responses 路径：`input_tokens` 为含缓存的全量输入，
    /// `cached_input_tokens` 单独记缓存命中部分。
    fn token_usage(&self) -> TokenUsage {
        let total_input = self.input_tokens + self.cache_read_tokens + self.cache_creation_tokens;
        TokenUsage {
            input_tokens: total_input,
            cached_input_tokens: self.cache_read_tokens,
            output_tokens: self.output_tokens,
            // Anthropic 不单独拆分思考 token，记 0
            reasoning_output_tokens: 0,
            total_tokens: total_input + self.output_tokens,
        }
    }

    /// stop_reason → end_turn 语义映射。
    ///
    /// - `end_turn` / `stop_sequence` / `refusal`：模型主动结束本轮
    /// - `tool_use`：等待工具结果，回合未结束
    /// - `max_tokens`：输出被截断；按"本轮结束"处理（与 Claude Code 行为一致，
    ///   重试无法解决截断，让上层把已有内容呈现给用户）
    fn end_turn(&self) -> Option<bool> {
        match self.stop_reason.as_deref() {
            Some("end_turn") | Some("stop_sequence") | Some("refusal") => Some(true),
            Some("tool_use") => Some(false),
            Some("max_tokens") => {
                debug!("anthropic sse: 输出达到 max_tokens 上限，本轮内容可能被截断");
                Some(true)
            }
            _ => None,
        }
    }
}

/// 主循环：逐条读取 SSE 事件并翻译下发。
///
/// 终止语义与 Responses 路径一致：
/// - 发出 `Completed` 后立即返回；
/// - 收到 `error` 事件先暂存，流自然关闭时作为最终错误下发；
/// - 流在 `message_stop` 之前关闭视为异常。
pub(crate) async fn process_anthropic_sse(
    stream: ByteStream,
    tx_event: mpsc::Sender<Result<ResponseEvent, ApiError>>,
    idle_timeout: Duration,
) {
    let mut stream = stream.eventsource();
    let mut state = TurnState::default();
    let mut response_error: Option<ApiError> = None;

    loop {
        let response = timeout(idle_timeout, stream.next()).await;
        let sse = match response {
            Ok(Some(Ok(sse))) => sse,
            Ok(Some(Err(e))) => {
                debug!("anthropic SSE 传输错误: {e:#}");
                let _ = tx_event.send(Err(ApiError::Stream(e.to_string()))).await;
                return;
            }
            Ok(None) => {
                // 流关闭：优先下发暂存的服务端错误
                let error = response_error.unwrap_or(ApiError::Stream(
                    "stream closed before message_stop".into(),
                ));
                let _ = tx_event.send(Err(error)).await;
                return;
            }
            Err(_) => {
                let _ = tx_event
                    .send(Err(ApiError::Stream("idle timeout waiting for SSE".into())))
                    .await;
                return;
            }
        };

        trace!("anthropic SSE event: {}", &sse.data);

        // 以 data JSON 内的 type 字段为准（部分中转网关不透传 event: 行）
        let event: AnthropicStreamEvent = match serde_json::from_str(&sse.data) {
            Ok(event) => event,
            Err(e) => {
                debug!("anthropic SSE 解析失败: {e}, data: {}", &sse.data);
                continue;
            }
        };

        match handle_anthropic_event(&mut state, event) {
            HandleOutcome::Events(events) => {
                for event in events {
                    if tx_event.send(Ok(event)).await.is_err() {
                        return;
                    }
                }
            }
            HandleOutcome::Completed(event) => {
                let _ = tx_event.send(Ok(event)).await;
                return;
            }
            HandleOutcome::Error(error) => {
                // 与 Responses 路径一致：暂存错误，等流关闭后下发
                response_error = Some(error);
            }
            HandleOutcome::Ignore => {}
        }
    }
}

/// 单条事件的处理结果。
enum HandleOutcome {
    /// 翻译出零或多个事件，继续读流
    Events(Vec<ResponseEvent>),
    /// 本轮响应完成（发完即收尾）
    Completed(ResponseEvent),
    /// 服务端错误事件（暂存，等流关闭）
    Error(ApiError),
    /// 心跳等无需处理的事件
    Ignore,
}

/// Anthropic 事件 → wai 事件的状态机核心。
fn handle_anthropic_event(state: &mut TurnState, event: AnthropicStreamEvent) -> HandleOutcome {
    match event.kind.as_str() {
        "message_start" => {
            let Some(message) = event.message else {
                return HandleOutcome::Ignore;
            };
            if let Some(id) = message.get("id").and_then(Value::as_str) {
                state.response_id = id.to_string();
            }
            if let Some(usage) = message.get("usage") {
                read_usage_into(state, usage);
            }
            HandleOutcome::Events(vec![ResponseEvent::Created])
        }
        "content_block_start" => {
            let (Some(index), Some(block)) = (event.index, event.content_block.as_ref()) else {
                return HandleOutcome::Ignore;
            };
            let block_state = match block.get("type").and_then(Value::as_str) {
                Some("text") => BlockState::Text {
                    item_id: format!("{}-text-{index}", state.response_id),
                    text: String::new(),
                },
                Some("thinking") => BlockState::Thinking {
                    item_id: format!("{}-thinking-{index}", state.response_id),
                    text: String::new(),
                    signature: String::new(),
                },
                // redacted_thinking 的 data 在 start 事件中一次性给全
                Some("redacted_thinking") => BlockState::RedactedThinking {
                    item_id: format!("{}-thinking-{index}", state.response_id),
                    data: block
                        .get("data")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                },
                Some("tool_use") => BlockState::ToolUse {
                    id: block
                        .get("id")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                    name: block
                        .get("name")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                    json: String::new(),
                },
                other => {
                    debug!("anthropic sse: 未识别的 content block 类型: {other:?}");
                    BlockState::Unknown
                }
            };
            // core 的回合状态机要求：增量事件到达前必须先用 OutputItemAdded
            // 注册"活跃条目"（缺失会触发 without-active-item 断言），
            // 因此 block 一开始就下发骨架条目
            let added = added_item_for_block(&block_state);
            state.blocks.insert(index, block_state);
            match added {
                Some(item) => HandleOutcome::Events(vec![ResponseEvent::OutputItemAdded(item)]),
                None => HandleOutcome::Ignore,
            }
        }
        "content_block_delta" => {
            let (Some(index), Some(delta)) = (event.index, event.delta.as_ref()) else {
                return HandleOutcome::Ignore;
            };
            let Some(block) = state.blocks.get_mut(&index) else {
                return HandleOutcome::Ignore;
            };
            match delta.get("type").and_then(Value::as_str) {
                Some("text_delta") => {
                    let piece = delta
                        .get("text")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    let BlockState::Text { item_id, text } = block else {
                        return HandleOutcome::Ignore;
                    };
                    text.push_str(piece);
                    HandleOutcome::Events(vec![ResponseEvent::OutputTextDelta {
                        item_id: item_id.clone(),
                        delta: piece.to_string(),
                    }])
                }
                Some("thinking_delta") => {
                    let piece = delta
                        .get("thinking")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    let BlockState::Thinking { item_id, text, .. } = block else {
                        return HandleOutcome::Ignore;
                    };
                    text.push_str(piece);
                    HandleOutcome::Events(vec![ResponseEvent::ReasoningContentDelta {
                        item_id: item_id.clone(),
                        delta: piece.to_string(),
                        content_index: index as i64,
                    }])
                }
                Some("signature_delta") => {
                    // thinking 块的签名：累积后随 OutputItemDone 一起带回
                    if let BlockState::Thinking { signature, .. } = block {
                        signature.push_str(
                            delta
                                .get("signature")
                                .and_then(Value::as_str)
                                .unwrap_or_default(),
                        );
                    }
                    HandleOutcome::Ignore
                }
                Some("input_json_delta") => {
                    let piece = delta
                        .get("partial_json")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    if let BlockState::ToolUse { id, json, .. } = block {
                        json.push_str(piece);
                        HandleOutcome::Events(vec![ResponseEvent::ToolCallInputDelta {
                            item_id: id.clone(),
                            call_id: Some(id.clone()),
                            delta: piece.to_string(),
                        }])
                    } else {
                        HandleOutcome::Ignore
                    }
                }
                other => {
                    debug!("anthropic sse: 未识别的 delta 类型: {other:?}");
                    HandleOutcome::Ignore
                }
            }
        }
        "content_block_stop" => {
            let Some(index) = event.index else {
                return HandleOutcome::Ignore;
            };
            let Some(block) = state.blocks.remove(&index) else {
                return HandleOutcome::Ignore;
            };
            match finalize_block(block) {
                Some(item) => HandleOutcome::Events(vec![ResponseEvent::OutputItemDone(item)]),
                None => HandleOutcome::Ignore,
            }
        }
        "message_delta" => {
            if let Some(delta) = event.delta.as_ref()
                && let Some(stop_reason) = delta.get("stop_reason").and_then(Value::as_str)
            {
                state.stop_reason = Some(stop_reason.to_string());
            }
            if let Some(usage) = event.usage.as_ref() {
                read_usage_into(state, usage);
            }
            HandleOutcome::Ignore
        }
        "message_stop" => HandleOutcome::Completed(ResponseEvent::Completed {
            response_id: state.response_id.clone(),
            token_usage: Some(state.token_usage()),
            end_turn: state.end_turn(),
        }),
        "error" => {
            let (error_type, message) = event
                .error
                .as_ref()
                .map(|error| {
                    (
                        error
                            .get("type")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown")
                            .to_string(),
                        error
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown anthropic error")
                            .to_string(),
                    )
                })
                .unwrap_or_else(|| ("unknown".to_string(), "unknown anthropic error".to_string()));
            HandleOutcome::Error(map_anthropic_error(&error_type, message))
        }
        // 心跳事件
        "ping" => HandleOutcome::Ignore,
        other => {
            debug!("anthropic sse: 未识别的事件类型: {other}");
            HandleOutcome::Ignore
        }
    }
}

/// block 开始时下发的骨架条目（与收尾条目同 id，内容为空）。
fn added_item_for_block(block: &BlockState) -> Option<ResponseItem> {
    match block {
        BlockState::Text { item_id, .. } => Some(ResponseItem::Message {
            id: Some(item_id.clone()),
            role: "assistant".to_string(),
            content: vec![ContentItem::OutputText {
                text: String::new(),
            }],
            phase: None,
        }),
        BlockState::Thinking { item_id, .. } | BlockState::RedactedThinking { item_id, .. } => {
            Some(ResponseItem::Reasoning {
                id: item_id.clone(),
                summary: vec![],
                content: Some(vec![]),
                encrypted_content: None,
            })
        }
        BlockState::ToolUse { id, name, .. } => Some(ResponseItem::FunctionCall {
            id: Some(id.clone()),
            name: name.clone(),
            namespace: None,
            arguments: String::new(),
            call_id: id.clone(),
        }),
        BlockState::Unknown => None,
    }
}

/// content block 收尾：转换为 wai 的 ResponseItem。
fn finalize_block(block: BlockState) -> Option<ResponseItem> {
    match block {
        BlockState::Text { item_id, text } => Some(ResponseItem::Message {
            id: Some(item_id),
            role: "assistant".to_string(),
            content: vec![ContentItem::OutputText { text }],
            phase: None,
        }),
        // thinking → Reasoning：思考文本入 content，签名入 encrypted_content，
        // 与请求构建侧（anthropic_messages.rs）的回放约定对偶
        BlockState::Thinking {
            item_id,
            text,
            signature,
        } => Some(ResponseItem::Reasoning {
            id: item_id,
            summary: vec![],
            content: Some(vec![ReasoningItemContent::ReasoningText { text }]),
            encrypted_content: (!signature.is_empty()).then_some(signature),
        }),
        BlockState::RedactedThinking { item_id, data } => Some(ResponseItem::Reasoning {
            id: item_id,
            summary: vec![],
            content: None,
            encrypted_content: Some(data),
        }),
        BlockState::ToolUse { id, name, json } => Some(ResponseItem::FunctionCall {
            id: None,
            name,
            namespace: None,
            // 模型可能对无参工具返回空串，规整为合法 JSON 空对象
            arguments: if json.is_empty() {
                "{}".to_string()
            } else {
                json
            },
            call_id: id,
        }),
        BlockState::Unknown => None,
    }
}

/// 读取 usage 对象里的各项计数（message_start 与 message_delta 均可能携带）。
fn read_usage_into(state: &mut TurnState, usage: &Value) {
    if let Some(value) = usage.get("input_tokens").and_then(Value::as_i64) {
        state.input_tokens = value;
    }
    if let Some(value) = usage.get("cache_read_input_tokens").and_then(Value::as_i64) {
        state.cache_read_tokens = value;
    }
    if let Some(value) = usage
        .get("cache_creation_input_tokens")
        .and_then(Value::as_i64)
    {
        state.cache_creation_tokens = value;
    }
    if let Some(value) = usage.get("output_tokens").and_then(Value::as_i64) {
        state.output_tokens = value;
    }
}

/// Anthropic 错误事件 → wai 统一错误类型。
fn map_anthropic_error(error_type: &str, message: String) -> ApiError {
    match error_type {
        "overloaded_error" => ApiError::ServerOverloaded,
        // 限流与服务端瞬时故障均可重试
        "rate_limit_error" | "api_error" | "timeout_error" => ApiError::Retryable {
            message,
            delay: None,
        },
        "authentication_error" | "permission_error" | "billing_error" | "not_found_error" => {
            ApiError::InvalidRequest { message }
        }
        "invalid_request_error" => {
            // 上下文超限有专属错误类型，便于上层触发自动压缩
            if message.contains("prompt is too long") || message.contains("context window") {
                ApiError::ContextWindowExceeded
            } else {
                ApiError::InvalidRequest { message }
            }
        }
        _ => ApiError::Stream(format!("{error_type}: {message}")),
    }
}

#[cfg(test)]
#[path = "anthropic_tests.rs"]
mod tests;
