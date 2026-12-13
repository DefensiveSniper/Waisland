//! OpenAI Chat Completions 协议端点客户端（`POST {base_url}/chat/completions`）。
//!
//! wai 原生只讲 OpenAI Responses 协议；本模块为 `wire_api = "chat"` 的自定义 provider
//! 提供 Chat Completions 协议支持，覆盖只提供 OpenAI 兼容 chat 端点的上游
//! （DeepSeek / Kimi / 通义 / GLM 官方 API、OpenRouter、Ollama / LM Studio / vLLM 等）。
//!
//! 设计要点（与 [`crate::endpoint::anthropic_messages`] 对偶）：
//! - 复用 [`EndpointSession`] 的传输 / 重试 / 鉴权管线；鉴权本来就是
//!   `Authorization: Bearer <key>`，无需改写；
//! - 请求体翻译：wai 会话历史（`ResponseItem` 序列）→ `messages` 数组。chat 协议的硬规则是
//!   「一轮 assistant 输出（思考 + 文本 + 全部工具调用）是**一条** assistant 消息，其后紧跟
//!   每个 `tool_call_id` 各一条 `role:"tool"` 消息」，详见 [`convert_items_to_chat_messages`]；
//! - 思考回放：assistant 消息带回 `reasoning_content`。DeepSeek（带工具时）与 Kimi 要求历史里
//!   **每条** assistant 消息原样带回，缺失即 400；只在历史里真有 chat 产出的思考时才写该字段，
//!   于是从不产出思考的上游（OpenAI 官方等）永远收不到这个它会拒绝的字段；
//! - 工具调用的 `extra_content`（Gemini 3 的思考签名）由流解析存成紧邻调用的 Reasoning 条目，
//!   回放时原样挂回该调用；
//! - 正文里的内联思考（`<think>…</think>`）被流解析切成思考条目供岛折叠，回放时拼回正文开头，
//!   要求保留它的模型（MiniMax 等）看到的上下文与它自己写的一致；
//! - SSE 响应翻译见兄弟模块 [`crate::sse::chat_completions`]。

use crate::auth::SharedAuthProvider;
use crate::common::ResponseStream;
use crate::endpoint::image_source::NormalizedImageSource;
use crate::endpoint::image_source::normalize_image_source;
use crate::endpoint::session::EndpointSession;
use crate::error::ApiError;
use crate::provider::Provider;
use crate::sse::spawn_chat_completions_response_stream;
use http::HeaderMap;
use http::HeaderValue;
use http::Method;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use std::collections::HashSet;
use std::sync::Arc;
use tracing::debug;
use wai_client::HttpTransport;
use wai_client::RequestTelemetry;
use wai_protocol::ToolName;
use wai_protocol::models::ContentItem;
use wai_protocol::models::FunctionCallOutputBody;
use wai_protocol::models::FunctionCallOutputContentItem;
use wai_protocol::models::ImageDetail;
use wai_protocol::models::ReasoningItemContent;
use wai_protocol::models::ResponseItem;
use wai_protocol::protocol::InterAgentCommunication;
use wai_protocol::protocol::format_agent_message_text;
use wai_protocol::protocol::format_inter_agent_text;

/// 承载工具调用 `extra_content` 的 Reasoning 条目在 `encrypted_content` 里的前缀，后接原 JSON。
pub const EXTRA_CONTENT_MARKER: &str = "wai-chat-extra-content:";
/// 从正文 `<think>…</think>` 切出来的思考条目的 `encrypted_content`。
pub(crate) const INLINE_THINK_MARKER: &str = "wai-chat-inline-think";

/// Chat Completions 请求参数。
///
/// 由 core 层组装（模型 slug、系统提示词、会话历史、已转换的工具定义），
/// 本模块负责翻译为最终的 JSON 请求体。
#[derive(Debug, Clone, Serialize)]
pub struct ChatCompletionsRequest {
    /// 模型 slug，例如 `deepseek-chat`。
    pub model: String,
    /// 系统提示词（wai 的 base instructions）→ 首条 `role:"system"` 消息。
    pub system: String,
    /// 会话历史（wai 内部表示，按时间顺序）。
    pub input: Vec<ResponseItem>,
    /// 已转换为 chat 形状的工具定义：`{"type":"function","function":{…}}`。
    pub tools: Vec<Value>,
    /// 是否允许模型在一轮里并行发起多个工具调用（为假时才显式下发 `false`）。
    pub parallel_tool_calls: bool,
    /// 推理强度 → 顶层 `reasoning_effort`；`None` 时省略（由 core 判定模型是否支持）。
    pub reasoning_effort: Option<String>,
}

/// Chat Completions 协议的流式客户端。
///
/// 与 [`crate::endpoint::anthropic_messages::AnthropicMessagesClient`] 同构：构造时注入传输层、provider 端点
/// 配置与鉴权，`stream_request` 发起一次流式对话请求。
pub struct ChatCompletionsClient<T: HttpTransport> {
    session: EndpointSession<T>,
}

impl<T: HttpTransport> ChatCompletionsClient<T> {
    pub fn new(transport: T, provider: Provider, auth: SharedAuthProvider) -> Self {
        Self {
            session: EndpointSession::new(transport, provider, auth),
        }
    }

    pub fn with_telemetry(self, request: Option<Arc<dyn RequestTelemetry>>) -> Self {
        Self {
            session: self.session.with_request_telemetry(request),
        }
    }

    /// 发起一次流式 `/chat/completions` 请求，返回与 Responses 路径同构的事件流。
    pub async fn stream_request(
        &self,
        request: &ChatCompletionsRequest,
        extra_headers: HeaderMap,
    ) -> Result<ResponseStream, ApiError> {
        let body = build_chat_completions_body(request);
        let stream_response = self
            .session
            .stream_with(
                Method::POST,
                "chat/completions",
                extra_headers,
                Some(body),
                |req| {
                    req.headers.insert(
                        http::header::ACCEPT,
                        HeaderValue::from_static("text/event-stream"),
                    );
                },
            )
            .await?;

        Ok(spawn_chat_completions_response_stream(
            stream_response,
            self.session.provider().stream_idle_timeout,
        ))
    }
}

/// 组装完整的 `/chat/completions` 请求体。
///
/// 只放各家都认的通用字段：`max_tokens` / `max_completion_tokens` 各家口径不一且超上限会
/// 400，故留给模型自身上限；`tool_choice` 只与 `tools` 同时出现
/// （单发会被 OpenAI 拒绝）。
fn build_chat_completions_body(request: &ChatCompletionsRequest) -> Value {
    let messages = convert_items_to_chat_messages(&request.system, &request.input);
    let mut body = json!({
        "model": request.model,
        "messages": messages,
        "stream": true,
        // 末块带用量；不发则大多数端点流式时不给 usage
        "stream_options": { "include_usage": true },
    });
    if !request.tools.is_empty() {
        body["tools"] = json!(request.tools);
        body["tool_choice"] = json!("auto");
        if !request.parallel_tool_calls {
            // 各家默认允许并行调用，只在需要关闭时显式下发
            body["parallel_tool_calls"] = json!(false);
        }
    }
    if let Some(effort) = request.reasoning_effort.as_deref() {
        body["reasoning_effort"] = json!(effort);
    }
    body
}

/// 进行中的一条 assistant 消息：同一轮模型输出的思考、文本与工具调用合在一起。
#[derive(Default)]
struct AssistantDraft {
    text: String,
    reasoning: String,
    /// 模型写在正文里的思考，回放时按原样包回 `<think>` 放在正文开头
    inline_think: String,
    tool_calls: Vec<Value>,
}

impl AssistantDraft {
    fn is_empty(&self) -> bool {
        self.text.is_empty() && self.inline_think.is_empty() && self.tool_calls.is_empty()
    }

    fn content(&self) -> Value {
        match (self.inline_think.is_empty(), self.text.is_empty()) {
            (true, true) => Value::Null,
            (true, false) => json!(self.text),
            (false, true) => json!(format!("<think>{}</think>", self.inline_think)),
            (false, false) => json!(format!(
                "<think>{}</think>\n\n{}",
                self.inline_think, self.text
            )),
        }
    }
}

/// 历史 → `messages` 的累积器。
///
/// 三个缓冲各管一类内容，保证 chat 协议的消息顺序约束：
/// - `assistant`：连续的 Reasoning / assistant 文本 / 工具调用合成一条 assistant 消息；
/// - `user_parts`：连续的 user（含 system / developer）内容合成一条 user 消息，满足部分
///   模板「user/assistant 交替」的要求；
/// - `tool_images`：工具结果里的图。`role:"tool"` 的 content 只能是文本，图要另起一条
///   user 消息，而且必须等这一批 tool 消息都发完再插（插在中间会打断「tool_calls 之后
///   紧跟全部 tool 消息」的规则）。
#[derive(Default)]
struct ChatMessageBuilder {
    messages: Vec<Value>,
    assistant: Option<AssistantDraft>,
    user_parts: Vec<Value>,
    tool_images: Vec<Value>,
    /// 已经出现在 assistant `tool_calls` 里的 call_id，用来识别失配的工具结果
    known_call_ids: HashSet<String>,
}

impl ChatMessageBuilder {
    fn assistant(&mut self) -> &mut AssistantDraft {
        // assistant 内容开始前，先把挂起的 user 内容与工具图发出去
        self.flush_user();
        self.assistant.get_or_insert_with(AssistantDraft::default)
    }

    fn flush_assistant(&mut self) {
        let Some(draft) = self.assistant.take() else {
            return;
        };
        if draft.is_empty() {
            // 只有思考、没有文本也没有工具调用（被中断的一轮）：发出去也没有意义
            return;
        }
        let mut message = json!({
            "role": "assistant",
            // 有工具调用而无文本时按规范置 null
            "content": draft.content(),
        });
        if !draft.reasoning.is_empty() {
            message["reasoning_content"] = json!(draft.reasoning);
        }
        if !draft.tool_calls.is_empty() {
            for call in &draft.tool_calls {
                if let Some(id) = call.get("id").and_then(Value::as_str) {
                    self.known_call_ids.insert(id.to_string());
                }
            }
            message["tool_calls"] = json!(draft.tool_calls);
        }
        self.messages.push(message);
    }

    /// 把挂起的工具图与 user 内容合成一条 user 消息发出（工具图在前：它们对应的 tool 消息
    /// 已经发出，图紧随其后才看得懂）。
    fn flush_user(&mut self) {
        let mut parts = std::mem::take(&mut self.tool_images);
        parts.append(&mut self.user_parts);
        if parts.is_empty() {
            return;
        }
        self.messages
            .push(json!({ "role": "user", "content": user_content(parts) }));
    }

    fn push_user_part(&mut self, part: Value) {
        self.flush_assistant();
        self.user_parts.push(part);
    }

    fn push_tool_message(&mut self, call_id: &str, text: String, images: Vec<Value>) {
        self.flush_assistant();
        if !self.known_call_ids.contains(call_id) {
            // 找不到对应工具调用的结果（历史被截断等）：作为 tool 消息发出会被 400，
            // 退化成一段 user 文本，保留信息
            self.user_parts.push(json!({
                "type": "text",
                "text": format!("[tool output for call {call_id}]\n{text}"),
            }));
            self.user_parts.extend(images);
            return;
        }
        // 夹在工具调用与工具结果之间的 user 内容（中途补充的输入）不在这里发：tool 消息必须
        // 紧跟 tool_calls，挂起的 user 内容顺延到这批 tool 消息之后
        self.messages.push(json!({
            "role": "tool",
            "tool_call_id": call_id,
            "content": text,
        }));
        if !images.is_empty() {
            self.tool_images.push(json!({
                "type": "text",
                "text": format!("Image output of tool call {call_id}:"),
            }));
            self.tool_images.extend(images);
        }
    }

    fn finish(mut self) -> Vec<Value> {
        self.flush_assistant();
        self.flush_user();
        self.messages
    }
}

/// user 消息的 content：纯文本合成一个字符串（兼容只认字符串的端点），带图才用分块数组。
fn user_content(parts: Vec<Value>) -> Value {
    let all_text = parts
        .iter()
        .all(|part| part.get("type").and_then(Value::as_str) == Some("text"));
    if !all_text {
        return Value::Array(parts);
    }
    let text = parts
        .iter()
        .filter_map(|part| part.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n\n");
    Value::String(text)
}

/// 把 wai 会话历史翻译为 chat `messages` 数组（首条为 system 提示词）。
///
/// 映射关系：
/// - `Message{assistant}`          → assistant 消息的 `content`
/// - `Message{user/system/developer}` → user 消息（system 提示词已单列为首条；历史中途的
///   system / developer 消息按 user 处理，与 Anthropic 路径一致，避免部分模板
///   「system 只能在开头」的报错）
/// - `Reasoning`                   → assistant 消息的 `reasoning_content`（仅 chat 自己产出的思考）
/// - `FunctionCall` / `CustomToolCall` → assistant 消息的 `tool_calls`
/// - `FunctionCallOutput` / `CustomToolCallOutput` → `role:"tool"` 消息（图另起 user 消息）
/// - 其余条目是 Responses 协议专属（web search、本地 shell 等），安全跳过
fn convert_items_to_chat_messages(system: &str, items: &[ResponseItem]) -> Vec<Value> {
    let mut builder = ChatMessageBuilder::default();
    if !system.is_empty() {
        builder
            .messages
            .push(json!({ "role": "system", "content": system }));
    }

    // 流解析把工具调用的 extra_content 存成紧邻该调用之前的 Reasoning 条目；只交给紧随其后的
    // 那个调用，中间夹了别的条目即作废
    let mut pending_extra: Option<Value> = None;
    for item in items {
        let extra = pending_extra.take();
        match item {
            ResponseItem::Message { role, content, .. } if role == "assistant" => {
                // Direct callers may pass raw inter-agent envelopes; emit them as user text.
                if let Some(comm) = InterAgentCommunication::from_message_content(content) {
                    let text = format_inter_agent_text(
                        comm.author.as_str(),
                        comm.recipient.as_str(),
                        &comm.other_recipients,
                        comm.body_text(),
                    );
                    if !text.is_empty() {
                        builder.push_user_part(json!({ "type": "text", "text": text }));
                    }
                    continue;
                }
                let text = content
                    .iter()
                    .filter_map(|c| match c {
                        ContentItem::OutputText { text } | ContentItem::InputText { text } => {
                            Some(text.as_str())
                        }
                        // assistant 消息在 chat 协议里不能带图
                        ContentItem::InputImage { .. } => None,
                    })
                    .collect::<String>();
                if text.is_empty() {
                    continue;
                }
                let draft = builder.assistant();
                if !draft.text.is_empty() {
                    draft.text.push_str("\n\n");
                }
                draft.text.push_str(&text);
            }
            ResponseItem::Message { content, .. } => {
                for content_item in content {
                    match content_item {
                        ContentItem::InputText { text } | ContentItem::OutputText { text } => {
                            if !text.is_empty() {
                                builder.push_user_part(json!({ "type": "text", "text": text }));
                            }
                        }
                        ContentItem::InputImage { image_url, detail } => {
                            if let Some(part) = image_part(image_url, *detail) {
                                builder.push_user_part(part);
                            }
                        }
                    }
                }
            }
            ResponseItem::Reasoning {
                content,
                encrypted_content,
                ..
            } => {
                let text = content
                    .as_ref()
                    .map(|items| {
                        items
                            .iter()
                            .map(|c| match c {
                                ReasoningItemContent::ReasoningText { text }
                                | ReasoningItemContent::Text { text } => text.as_str(),
                            })
                            .collect::<String>()
                    })
                    .unwrap_or_default();
                match encrypted_content.as_deref() {
                    Some(INLINE_THINK_MARKER) => builder.assistant().inline_think.push_str(&text),
                    Some(encrypted) => {
                        // 其余加密载荷里只有 extra_content 是本协议的；Responses 加密推理、
                        // Anthropic 签名这些 chat 端点不认
                        pending_extra = encrypted
                            .strip_prefix(EXTRA_CONTENT_MARKER)
                            .and_then(|raw| serde_json::from_str(raw).ok());
                    }
                    None if !text.is_empty() => builder.assistant().reasoning.push_str(&text),
                    None => {}
                }
            }
            ResponseItem::FunctionCall {
                name,
                namespace,
                arguments,
                call_id,
                ..
            } => {
                // 来自 Responses wire 旧会话的 namespace 调用按同一规则摊平，与本协议下发的
                // 工具名保持一致
                let name = ToolName::new(namespace.clone(), name.clone()).flattened_name();
                let arguments = normalize_arguments(arguments);
                let mut call = tool_call(call_id, &name, arguments);
                if let Some(extra) = extra {
                    call["extra_content"] = extra;
                }
                builder.assistant().tool_calls.push(call);
            }
            ResponseItem::CustomToolCall {
                name,
                input,
                call_id,
                ..
            } => {
                // freeform 调用（Responses wire 旧会话）→ 与本协议的降级形态一致的 `{input}`
                let arguments = json!({ "input": input }).to_string();
                builder
                    .assistant()
                    .tool_calls
                    .push(tool_call(call_id, name, arguments));
            }
            ResponseItem::AgentMessage {
                author,
                recipient,
                content,
            } => {
                let text = format_agent_message_text(author, recipient, content);
                if !text.is_empty() {
                    builder.push_user_part(json!({ "type": "text", "text": text }));
                }
            }
            ResponseItem::FunctionCallOutput { call_id, output }
            | ResponseItem::CustomToolCallOutput {
                call_id, output, ..
            } => {
                let (text, images) = tool_output_parts(&output.body);
                builder.push_tool_message(call_id, text, images);
            }
            other => {
                debug!("chat completions: 跳过不支持的历史条目类型: {other:?}");
            }
        }
    }
    builder.finish()
}

fn tool_call(call_id: &str, name: &str, arguments: String) -> Value {
    json!({
        "id": call_id,
        "type": "function",
        "function": { "name": name, "arguments": arguments },
    })
}

/// 工具入参必须是 JSON 字符串；空串（无参工具）规整为 `{}`，避免严格端点拒收。
fn normalize_arguments(arguments: &str) -> String {
    if arguments.trim().is_empty() {
        "{}".to_string()
    } else {
        arguments.to_string()
    }
}

/// 工具执行结果 → (tool 消息文本, 额外的 user 图片分块)。
fn tool_output_parts(body: &FunctionCallOutputBody) -> (String, Vec<Value>) {
    match body {
        FunctionCallOutputBody::Text(text) => (text.clone(), Vec::new()),
        FunctionCallOutputBody::ContentItems(items) => {
            let mut text = String::new();
            let mut images = Vec::new();
            for item in items {
                match item {
                    FunctionCallOutputContentItem::InputText { text: chunk } => {
                        text.push_str(chunk);
                    }
                    FunctionCallOutputContentItem::InputImage { image_url, detail } => {
                        if let Some(part) = image_part(image_url, *detail) {
                            images.push(part);
                        }
                    }
                    FunctionCallOutputContentItem::EncryptedContent { .. } => {}
                }
            }
            if text.is_empty() && !images.is_empty() {
                text = "(image returned in the following user message)".to_string();
            }
            (text, images)
        }
    }
}

/// 图片 URL → chat `image_url` 分块（经共享规范化器，见 [`crate::endpoint::image_source`]）。
///
/// data URL 按归一后的 media_type 重组；http(s) URL 原样交给上游抓取；本地路径 / 无法解析
/// → None（跳过该图，绝不当作 url 误发）。`detail` 只下发 chat 协议认的 low / high。
fn image_part(image_url: &str, detail: Option<ImageDetail>) -> Option<Value> {
    let url = match normalize_image_source(image_url)? {
        NormalizedImageSource::Base64 { media_type, data } => {
            format!("data:{media_type};base64,{data}")
        }
        NormalizedImageSource::Remote { url } => url,
    };
    let mut image = json!({ "url": url });
    match detail {
        Some(ImageDetail::Low) => image["detail"] = json!("low"),
        Some(ImageDetail::High) => image["detail"] = json!("high"),
        _ => {}
    }
    Some(json!({ "type": "image_url", "image_url": image }))
}

#[cfg(test)]
#[path = "chat_completions_tests.rs"]
mod tests;
