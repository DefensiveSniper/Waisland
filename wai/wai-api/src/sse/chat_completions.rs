//! OpenAI Chat Completions SSE 事件流解析。
//!
//! 把 `/chat/completions` 的流式分块（每条 `data: {chat.completion.chunk}`）翻译为 wai 内部
//! 统一的 [`ResponseEvent`]，使 chat 协议的响应与 Responses 协议共用下游全部处理逻辑
//! （会话状态机、UI 渲染、用量统计）。
//!
//! 与 Anthropic 的关键差异：
//! - **增量全在 `choices[0].delta` 里**：`content` 是正文、`reasoning_content`（DeepSeek /
//!   Kimi / GLM / 通义 / vLLM）或 `reasoning`（OpenRouter / Ollama）是思考，二者切换时收尾
//!   上一条目、开启新条目；
//! - **工具调用按 `tool_calls[].index` 分片**：`id` / `name` 只在该 index 的首片出现，
//!   `arguments` 是字符串碎片。碎片先缓冲，到 `finish_reason` / `[DONE]` / EOF 时按 index
//!   顺序整块发 Added → InputDelta → Done（FunctionCall 的流式入参下游本就不消费）；
//! - **end_turn 只看本轮有没有工具调用**：不少网关发起工具调用时 finish_reason 仍给 `stop`；
//! - **收尾两种都认**：标准是 `data: [DONE]`，部分网关直接 EOF；
//! - **usage 在末块**（请求带 `stream_options.include_usage`），该块 `choices` 为空数组；
//! - **工具调用的 `extra_content` 原样留存**：Gemini 3 经 OpenAI 兼容层把思考签名放在
//!   `tool_calls[].extra_content.google.thought_signature`，下一轮必须原样带回，否则 400。
//!   FunctionCall 没有容纳它的字段，故在该调用前补一个只承载它的 Reasoning 条目（明文为空，
//!   `encrypted_content` = [`EXTRA_CONTENT_MARKER`] + JSON），回放侧据此挂回紧随的工具调用；
//! - **正文开头的 `<think>…</think>` 切成思考条目**：MiniMax、部分 Qwen / R1 蒸馏部署把思考
//!   写在正文里。切出来的条目 `encrypted_content` = [`INLINE_THINK_MARKER`]，回放侧据此把它拼回
//!   正文，模型看到的上下文与它自己写的一致。只认本轮正文以 `<think>` 开头的情形，正文中途出现的
//!   标签原样当正文。

use crate::common::ResponseEvent;
use crate::common::ResponseStream;
use crate::endpoint::chat_completions::EXTRA_CONTENT_MARKER;
use crate::endpoint::chat_completions::INLINE_THINK_MARKER;
use crate::error::ApiError;
use eventsource_stream::Eventsource;
use futures::StreamExt;
use serde_json::Value;
use std::collections::BTreeMap;
use std::collections::HashMap;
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

/// 启动 Chat Completions SSE 解析任务，返回与 Responses 路径同构的事件流。
pub fn spawn_chat_completions_response_stream(
    stream_response: StreamResponse,
    idle_timeout: Duration,
) -> ResponseStream {
    let upstream_request_id = stream_response
        .headers
        .get("x-request-id")
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);

    let (tx_event, rx_event) = mpsc::channel::<Result<ResponseEvent, ApiError>>(1600);
    tokio::spawn(async move {
        process_chat_completions_sse(stream_response.bytes, tx_event, idle_timeout).await;
    });

    ResponseStream {
        rx_event,
        upstream_request_id,
    }
}

const THINK_OPEN: &str = "<think>";
const THINK_CLOSE: &str = "</think>";

/// 进行中的文本类条目（正文 / 思考二选一）。`inline` 标记思考来自正文里的 `<think>`。
enum ActiveItem {
    None,
    Text {
        item_id: String,
        text: String,
    },
    Reasoning {
        item_id: String,
        text: String,
        inline: bool,
    },
}

/// 正文开头内联思考的切分进度。
enum InlineThink {
    /// 本轮正文还没出现非空白字符：缓冲，等能判定是不是以 `<think>` 开头
    Undecided(String),
    /// 在 `<think>` 内；暂扣可能是半截 `</think>` 的尾巴
    Inside(String),
    /// 思考刚结束：吞掉 `</think>` 后紧跟的空白
    AfterThink,
    /// 普通正文
    Text,
}

/// 一个工具调用的累积状态。
#[derive(Default)]
struct ToolCallDraft {
    id: Option<String>,
    name: String,
    arguments: String,
    extra_content: Option<Value>,
}

/// 一次模型响应的聚合状态。
struct TurnState {
    response_id: String,
    created: bool,
    item_seq: u64,
    active: ActiveItem,
    /// 槽位 → 工具调用；槽位按首次出现的顺序分配，发出时即按此排序
    tool_calls: BTreeMap<u64, ToolCallDraft>,
    /// 上游 `index` → 当前槽位（同一 index 换了新 id 时分配新槽位）
    index_slots: HashMap<u64, u64>,
    next_slot: u64,
    saw_tool_call: bool,
    usage: Option<TokenUsage>,
    think: InlineThink,
}

impl Default for TurnState {
    fn default() -> Self {
        Self {
            response_id: String::new(),
            created: false,
            item_seq: 0,
            active: ActiveItem::None,
            tool_calls: BTreeMap::new(),
            index_slots: HashMap::new(),
            next_slot: 0,
            saw_tool_call: false,
            usage: None,
            think: InlineThink::Undecided(String::new()),
        }
    }
}

impl TurnState {
    fn new_item_id(&mut self, kind: &str) -> String {
        self.item_seq += 1;
        format!("{}-{kind}-{}", self.response_id, self.item_seq)
    }

    /// 首个分块到达：记下 response_id（缺失时合成一个）并下发 `Created`。
    fn ensure_created(&mut self, chunk: &Value, events: &mut Vec<ResponseEvent>) {
        if self.created {
            return;
        }
        self.created = true;
        self.response_id = chunk
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| {
                // 个别本地端点不给 id：用时间戳合成，只需在本会话内唯一
                let nanos = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or_default();
                format!("chatcmpl-{nanos}")
            });
        events.push(ResponseEvent::Created);
    }

    /// 收尾当前文本类条目（如有），推入对应的 `OutputItemDone`。
    fn finalize_active(&mut self, events: &mut Vec<ResponseEvent>) {
        match std::mem::replace(&mut self.active, ActiveItem::None) {
            ActiveItem::Text { item_id, text } => {
                events.push(ResponseEvent::OutputItemDone(message_item(item_id, text)));
            }
            ActiveItem::Reasoning {
                item_id,
                text,
                inline,
            } => {
                let marker = inline.then(|| INLINE_THINK_MARKER.to_string());
                events.push(ResponseEvent::OutputItemDone(reasoning_item(
                    item_id, text, marker,
                )));
            }
            ActiveItem::None => {}
        }
    }

    fn push_text(&mut self, delta: &str, events: &mut Vec<ResponseEvent>) {
        if !matches!(self.active, ActiveItem::Text { .. }) {
            self.finalize_active(events);
            let item_id = self.new_item_id("text");
            events.push(ResponseEvent::OutputItemAdded(message_item(
                item_id.clone(),
                String::new(),
            )));
            self.active = ActiveItem::Text {
                item_id,
                text: String::new(),
            };
        }
        if let ActiveItem::Text { item_id, text } = &mut self.active {
            text.push_str(delta);
            events.push(ResponseEvent::OutputTextDelta {
                item_id: item_id.clone(),
                delta: delta.to_string(),
            });
        }
    }

    fn push_reasoning(&mut self, delta: &str, inline: bool, events: &mut Vec<ResponseEvent>) {
        if !matches!(self.active, ActiveItem::Reasoning { inline: current, .. } if current == inline)
        {
            self.finalize_active(events);
            let item_id = self.new_item_id("reasoning");
            events.push(ResponseEvent::OutputItemAdded(reasoning_item(
                item_id.clone(),
                String::new(),
                None,
            )));
            self.active = ActiveItem::Reasoning {
                item_id,
                text: String::new(),
                inline,
            };
        }
        if let ActiveItem::Reasoning { item_id, text, .. } = &mut self.active {
            text.push_str(delta);
            events.push(ResponseEvent::ReasoningContentDelta {
                item_id: item_id.clone(),
                delta: delta.to_string(),
                content_index: 0,
            });
        }
    }

    /// 正文增量：本轮正文以 `<think>` 开头时，标签内的部分改走思考条目。
    fn push_content(&mut self, delta: &str, events: &mut Vec<ResponseEvent>) {
        match std::mem::replace(&mut self.think, InlineThink::Text) {
            InlineThink::Undecided(mut buffer) => {
                buffer.push_str(delta);
                let head = buffer.trim_start();
                if let Some(rest) = head.strip_prefix(THINK_OPEN) {
                    let rest = rest.to_string();
                    self.think = InlineThink::Inside(String::new());
                    self.push_content(&rest, events);
                } else if THINK_OPEN.starts_with(head) {
                    // 只有空白或半截 `<think`：还判定不了
                    self.think = InlineThink::Undecided(buffer);
                } else {
                    self.push_text(&buffer, events);
                }
            }
            InlineThink::Inside(mut pending) => {
                pending.push_str(delta);
                if let Some(end) = pending.find(THINK_CLOSE) {
                    if end > 0 {
                        self.push_reasoning(&pending[..end], true, events);
                    }
                    let rest = pending[end + THINK_CLOSE.len()..].to_string();
                    self.think = InlineThink::AfterThink;
                    self.push_content(&rest, events);
                } else {
                    // 末尾可能是半截 `</think>`，扣下等下一片
                    let keep = (1..THINK_CLOSE.len())
                        .rev()
                        .find(|&n| pending.ends_with(&THINK_CLOSE[..n]))
                        .unwrap_or(0);
                    let split = pending.len() - keep;
                    if split > 0 {
                        self.push_reasoning(&pending[..split], true, events);
                    }
                    self.think = InlineThink::Inside(pending[split..].to_string());
                }
            }
            InlineThink::AfterThink => {
                let rest = delta.trim_start();
                if rest.is_empty() {
                    self.think = InlineThink::AfterThink;
                } else {
                    self.push_text(rest, events);
                }
            }
            InlineThink::Text => self.push_text(delta, events),
        }
    }

    /// 正文告一段落（工具调用开始或本轮结束）：把切分时暂扣的内容按原归属发出。
    fn settle_content(&mut self, events: &mut Vec<ResponseEvent>) {
        match std::mem::replace(&mut self.think, InlineThink::Text) {
            InlineThink::Undecided(buffer) if !buffer.trim().is_empty() => {
                self.push_text(&buffer, events);
            }
            // 没闭合的思考（输出被截断）照样算思考
            InlineThink::Inside(pending) if !pending.is_empty() => {
                self.push_reasoning(&pending, true, events);
            }
            _ => {}
        }
    }

    /// 合并一个工具调用碎片。
    fn push_tool_call_fragment(
        &mut self,
        position: usize,
        fragment: &Value,
        events: &mut Vec<ResponseEvent>,
    ) {
        // 工具调用开始即收尾正文 / 思考，保证历史里的顺序是「思考 → 文本 → 调用」
        self.settle_content(events);
        self.finalize_active(events);
        self.saw_tool_call = true;

        // 个别兼容端点不给 index，退回数组位置
        let explicit_index = fragment.get("index").and_then(Value::as_u64);
        let index = explicit_index.unwrap_or(position as u64);
        let id = fragment
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty());
        let has_name = fragment
            .get("function")
            .and_then(|f| f.get("name"))
            .and_then(Value::as_str)
            .is_some_and(|name| !name.is_empty());

        // 该 index 已有调用时，判断这片是否其实是一个新调用：
        // - 带了不同的 id（部分网关把多个调用都标成同一 index）；
        // - 没有 index、又带着函数名，而已有调用名字与入参都齐了（整块下发、每块一个调用的端点）。
        let reuse = self.index_slots.get(&index).copied().filter(|slot| {
            let Some(existing) = self.tool_calls.get(slot) else {
                return false;
            };
            let id_conflict = matches!(
                (existing.id.as_deref(), id),
                (Some(existing_id), Some(new_id)) if existing_id != new_id
            );
            let whole_call_repeat = explicit_index.is_none()
                && has_name
                && !existing.name.is_empty()
                && !existing.arguments.is_empty();
            !id_conflict && !whole_call_repeat
        });
        let slot = match reuse {
            Some(slot) => slot,
            None => self.allocate_slot(index),
        };
        let draft = self.tool_calls.entry(slot).or_default();
        if let Some(id) = id
            && draft.id.is_none()
        {
            draft.id = Some(id.to_string());
        }
        if let Some(function) = fragment.get("function") {
            if let Some(name) = function.get("name").and_then(Value::as_str)
                && !name.is_empty()
            {
                // 名字只在首片出现；个别网关每片重复全名，以更长的那份为准，不拼接
                if draft.name.is_empty() || name.starts_with(draft.name.as_str()) {
                    draft.name = name.to_string();
                }
            }
            if let Some(arguments) = function.get("arguments").and_then(Value::as_str) {
                draft.arguments.push_str(arguments);
            }
        }
        if let Some(extra) = fragment.get("extra_content").filter(|v| v.is_object()) {
            draft.extra_content = Some(extra.clone());
        }
    }

    fn allocate_slot(&mut self, index: u64) -> u64 {
        let slot = self.next_slot;
        self.next_slot += 1;
        self.index_slots.insert(index, slot);
        slot
    }

    /// 把缓冲的工具调用按槽位顺序整块发出：Added(空入参) → InputDelta(全量) → Done(全量)。
    fn flush_tool_calls(&mut self, events: &mut Vec<ResponseEvent>) {
        self.settle_content(events);
        self.finalize_active(events);
        let drafts = std::mem::take(&mut self.tool_calls);
        self.index_slots.clear();
        for (slot, draft) in drafts {
            if draft.name.is_empty() {
                debug!("chat sse: 丢弃没有函数名的工具调用碎片（槽位 {slot}）");
                continue;
            }
            let call_id = draft
                .id
                .unwrap_or_else(|| format!("{}-fc-{slot}", self.response_id));
            // 无参工具可能返回空串，规整为合法 JSON 空对象
            let arguments = if draft.arguments.trim().is_empty() {
                "{}".to_string()
            } else {
                draft.arguments
            };
            if let Some(extra) = draft.extra_content {
                let item_id = self.new_item_id("extra");
                events.push(ResponseEvent::OutputItemAdded(reasoning_item(
                    item_id.clone(),
                    String::new(),
                    None,
                )));
                events.push(ResponseEvent::OutputItemDone(reasoning_item(
                    item_id,
                    String::new(),
                    Some(format!("{EXTRA_CONTENT_MARKER}{extra}")),
                )));
            }
            events.push(ResponseEvent::OutputItemAdded(ResponseItem::FunctionCall {
                id: Some(call_id.clone()),
                name: draft.name.clone(),
                namespace: None,
                arguments: String::new(),
                call_id: call_id.clone(),
            }));
            events.push(ResponseEvent::ToolCallInputDelta {
                item_id: call_id.clone(),
                call_id: Some(call_id.clone()),
                delta: arguments.clone(),
            });
            events.push(ResponseEvent::OutputItemDone(ResponseItem::FunctionCall {
                id: None,
                name: draft.name,
                namespace: None,
                arguments,
                call_id,
            }));
        }
    }

    /// 是否结束本轮：出现工具调用即等待工具结果（未结束）；否则正常结束。
    fn end_turn(&self) -> Option<bool> {
        Some(!self.saw_tool_call)
    }
}

/// 主循环：逐条读取 SSE 分块并翻译下发；`[DONE]` 或 EOF 即视为本轮完成。
pub(crate) async fn process_chat_completions_sse(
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
                debug!("chat SSE 传输错误: {e:#}");
                let _ = tx_event.send(Err(ApiError::Stream(e.to_string()))).await;
                return;
            }
            // EOF：部分网关不发 [DONE]，同样按正常收尾处理
            Ok(None) => {
                finish(&mut state, response_error, &tx_event).await;
                return;
            }
            Err(_) => {
                let _ = tx_event
                    .send(Err(ApiError::Stream("idle timeout waiting for SSE".into())))
                    .await;
                return;
            }
        };

        trace!("chat SSE chunk: {}", &sse.data);

        let data = sse.data.trim();
        if data == "[DONE]" {
            finish(&mut state, response_error, &tx_event).await;
            return;
        }
        if data.is_empty() {
            continue;
        }

        let chunk: Value = match serde_json::from_str(data) {
            Ok(value) => value,
            Err(e) => {
                debug!("chat SSE 解析失败: {e}, data: {data}");
                continue;
            }
        };

        // 流内错误（OpenRouter 等在 SSE 开始后才下发 {error:{...}}）：暂存，收尾时下发
        if let Some(error) = chunk.get("error").filter(|e| !e.is_null()) {
            response_error = Some(map_chat_error(error));
            continue;
        }

        let events = handle_chunk(&mut state, &chunk);
        for event in events {
            if tx_event.send(Ok(event)).await.is_err() {
                return;
            }
        }
    }
}

/// 收尾：发出残留条目与工具调用，再下发 `Completed`（或暂存的错误）。
async fn finish(
    state: &mut TurnState,
    response_error: Option<ApiError>,
    tx_event: &mpsc::Sender<Result<ResponseEvent, ApiError>>,
) {
    if let Some(error) = response_error {
        let _ = tx_event.send(Err(error)).await;
        return;
    }
    if !state.created {
        let _ = tx_event
            .send(Err(ApiError::Stream(
                "chat completions stream closed before any response".into(),
            )))
            .await;
        return;
    }
    let mut tail = Vec::new();
    state.flush_tool_calls(&mut tail);
    // 回了 200 却一条输出都没有(无正文、无思考、无工具调用):上游这次根本没生成。
    // 按断流报错交给上层重试,不当成正常结束让本轮空着收场。
    // 正文与思考条目都经 new_item_id 计数;工具调用可能早在 finish_reason 分块就已发出,看 saw_tool_call。
    if state.item_seq == 0 && !state.saw_tool_call {
        let _ = tx_event
            .send(Err(ApiError::Stream("模型这次没有返回任何内容".into())))
            .await;
        return;
    }
    for event in tail {
        if tx_event.send(Ok(event)).await.is_err() {
            return;
        }
    }
    let _ = tx_event
        .send(Ok(ResponseEvent::Completed {
            response_id: state.response_id.clone(),
            token_usage: state.usage.clone(),
            end_turn: state.end_turn(),
        }))
        .await;
}

/// 单个 SSE 分块 → wai 事件列表。
fn handle_chunk(state: &mut TurnState, chunk: &Value) -> Vec<ResponseEvent> {
    let mut events = Vec::new();
    state.ensure_created(chunk, &mut events);

    // 只取第一个候选（wai 从不请求 n>1）
    if let Some(choice) = chunk
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|choices| choices.first())
    {
        if let Some(delta) = choice.get("delta") {
            let reasoning = delta
                .get("reasoning_content")
                .and_then(Value::as_str)
                .or_else(|| delta.get("reasoning").and_then(Value::as_str))
                .filter(|text| !text.is_empty());
            if let Some(reasoning) = reasoning {
                state.push_reasoning(reasoning, false, &mut events);
            }
            if let Some(content) = delta
                .get("content")
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
            {
                state.push_content(content, &mut events);
            }
            if let Some(tool_calls) = delta.get("tool_calls").and_then(Value::as_array) {
                for (position, fragment) in tool_calls.iter().enumerate() {
                    state.push_tool_call_fragment(position, fragment, &mut events);
                }
            }
        }
        if let Some(reason) = choice.get("finish_reason").and_then(Value::as_str) {
            if reason == "length" {
                debug!("chat sse: 输出达到 max_tokens 上限，本轮内容可能被截断");
            }
            // 输出已结束：立刻发出缓冲的工具调用，让工具在等 usage 末块期间就能开跑
            state.flush_tool_calls(&mut events);
        }
    }

    if let Some(usage) = chunk.get("usage").filter(|u| u.is_object()) {
        state.usage = Some(token_usage(usage));
    }

    events
}

/// usage → wai 的 TokenUsage。
///
/// 口径与 Responses 一致：`prompt_tokens` 含缓存命中部分（OpenAI 的
/// `prompt_tokens_details.cached_tokens`、DeepSeek 的 `prompt_cache_hit_tokens` 单独记为缓存），
/// `completion_tokens` 含思考 token（`completion_tokens_details.reasoning_tokens` 单列）。
fn token_usage(usage: &Value) -> TokenUsage {
    let int = |value: Option<&Value>| value.and_then(Value::as_i64).unwrap_or(0);
    let input_tokens = int(usage.get("prompt_tokens"));
    let output_tokens = int(usage.get("completion_tokens"));
    let cached_input_tokens = usage
        .get("prompt_tokens_details")
        .and_then(|details| details.get("cached_tokens"))
        .and_then(Value::as_i64)
        .or_else(|| usage.get("prompt_cache_hit_tokens").and_then(Value::as_i64))
        .unwrap_or(0);
    let reasoning_output_tokens = int(usage
        .get("completion_tokens_details")
        .and_then(|details| details.get("reasoning_tokens")));
    let total_tokens = usage
        .get("total_tokens")
        .and_then(Value::as_i64)
        .unwrap_or(input_tokens + output_tokens);
    TokenUsage {
        input_tokens,
        cached_input_tokens,
        output_tokens,
        reasoning_output_tokens,
        total_tokens,
    }
}

/// 构造一个 assistant 文本条目（骨架 text 为空，收尾时带全量文本）。
fn message_item(item_id: String, text: String) -> ResponseItem {
    ResponseItem::Message {
        id: Some(item_id),
        role: "assistant".to_string(),
        content: vec![ContentItem::OutputText { text }],
        phase: None,
    }
}

/// 构造一个思考条目：明文入 content；`encrypted_content` 只用来带本模块的两种标记
/// （内联思考、工具调用的 extra_content），回放侧据此区分。
fn reasoning_item(
    item_id: String,
    text: String,
    encrypted_content: Option<String>,
) -> ResponseItem {
    let content = if text.is_empty() {
        Some(vec![])
    } else {
        Some(vec![ReasoningItemContent::ReasoningText { text }])
    };
    ResponseItem::Reasoning {
        id: item_id,
        summary: vec![],
        content,
        encrypted_content,
    }
}

/// 流内错误对象 `{error:{message,type,code}}` → wai 统一错误类型。
fn map_chat_error(error: &Value) -> ApiError {
    let message = error
        .get("message")
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| error.as_str().map(str::to_string))
        .unwrap_or_else(|| error.to_string());
    let kind = error.get("type").and_then(Value::as_str).unwrap_or("");
    // code 有字符串（OpenAI）也有数字（OpenRouter 用 HTTP 状态码）
    let code_str = error.get("code").and_then(Value::as_str).unwrap_or("");
    let code_num = error.get("code").and_then(Value::as_i64).unwrap_or(0);
    let lower = message.to_lowercase();

    if code_str == "context_length_exceeded"
        || lower.contains("maximum context length")
        || lower.contains("context length")
        || lower.contains("context window")
        || lower.contains("prompt is too long")
    {
        return ApiError::ContextWindowExceeded;
    }
    if code_str == "insufficient_quota" {
        return ApiError::QuotaExceeded;
    }
    if code_num == 429
        || code_str == "rate_limit_exceeded"
        || kind == "rate_limit_error"
        || kind == "rate_limit_exceeded"
    {
        return ApiError::Retryable {
            message,
            delay: None,
        };
    }
    if (500..600).contains(&code_num) || kind == "server_error" || kind == "overloaded_error" {
        return ApiError::Retryable {
            message,
            delay: None,
        };
    }
    if (400..500).contains(&code_num) || kind == "invalid_request_error" {
        return ApiError::InvalidRequest { message };
    }
    ApiError::Stream(message)
}

#[cfg(test)]
#[path = "chat_completions_tests.rs"]
mod tests;
