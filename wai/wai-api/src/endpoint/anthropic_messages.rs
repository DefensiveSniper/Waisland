//! Anthropic Messages 协议端点客户端（`POST {base_url}/messages`）。
//!
//! wai 原生只讲 OpenAI Responses 协议；本模块为 `wire_api = "anthropic"` 的
//! 自定义 provider 提供 Anthropic Messages 协议支持，可直连 Anthropic 官方 API
//! 或 new-api 类兼容网关。
//!
//! 设计要点：
//! - 复用 [`EndpointSession`] 的传输 / 重试 / 鉴权管线，与 Responses 路径行为一致；
//! - 鉴权头转换：内部统一的 `Authorization: Bearer <key>` 会被改写为 Anthropic
//!   规范的 `x-api-key: <key>`（官方 API 在两个头同时存在时会直接 401）；
//! - 请求体翻译：wai 会话历史（`ResponseItem` 序列）→ Anthropic `messages` 数组，
//!   连续同角色内容合并为一条消息，满足 user/assistant 交替的协议要求；
//! - SSE 响应翻译见兄弟模块 [`crate::sse::anthropic`]。

use crate::auth::AuthProvider;
use crate::auth::SharedAuthProvider;
use crate::common::ResponseStream;
use crate::endpoint::image_source::NormalizedImageSource;
use crate::endpoint::image_source::normalize_image_source;
use crate::endpoint::session::EndpointSession;
use crate::error::ApiError;
use crate::provider::Provider;
use crate::sse::spawn_anthropic_response_stream;
use async_trait::async_trait;
use http::HeaderMap;
use http::HeaderValue;
use http::Method;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;
use tracing::debug;
use wai_client::HttpTransport;
use wai_client::RequestTelemetry;
use wai_protocol::ToolName;
use wai_protocol::models::ContentItem;
use wai_protocol::models::FunctionCallOutputBody;
use wai_protocol::models::FunctionCallOutputContentItem;
use wai_protocol::models::ReasoningItemContent;
use wai_protocol::models::ResponseItem;
use wai_protocol::protocol::InterAgentCommunication;
use wai_protocol::protocol::format_agent_message_text;
use wai_protocol::protocol::format_inter_agent_text;

/// Anthropic 协议版本头的取值（官方要求必填）。
const ANTHROPIC_VERSION: &str = "2023-06-01";

/// Anthropic Messages 请求参数。
///
/// 由 core 层组装（模型 slug、系统提示词、会话历史、已转换的工具定义），
/// 本模块负责翻译为最终的 JSON 请求体。
#[derive(Debug, Clone, Serialize)]
pub struct AnthropicMessagesRequest {
    /// 模型 slug，例如 `claude-fable-5`。
    pub model: String,
    /// 输出 token 上限（Anthropic 协议必填字段）。
    pub max_tokens: i64,
    /// 系统提示词（wai 的 base instructions）。
    pub system: String,
    /// 会话历史（wai 内部表示，按时间顺序）。
    pub input: Vec<ResponseItem>,
    /// 已转换为 Anthropic 形状的工具定义：`{name, description, input_schema}`。
    pub tools: Vec<Value>,
    /// 是否允许模型在一轮里并行发起多个工具调用。
    pub parallel_tool_calls: bool,
    /// 是否启用 adaptive thinking（仅 Claude 4.6+ / Fable 5 支持）。
    pub adaptive_thinking: bool,
    /// 可选思考强度（映射到 `output_config.effort`）；None 时不发 `output_config`。
    pub output_effort: Option<String>,
}

/// 把内部统一的 Bearer 鉴权改写为 Anthropic 风格鉴权头的包装器。
///
/// wai 的 provider 鉴权体系（`env_key` / `experimental_bearer_token` / 命令式
/// `auth`）最终都产出 `Authorization: Bearer <key>`；Anthropic 协议要求改用
/// `x-api-key`，且官方 API 在两个头同时存在时会 401，因此这里做"替换"而非"追加"。
struct AnthropicHeaderAuth {
    inner: SharedAuthProvider,
}

#[async_trait]
impl AuthProvider for AnthropicHeaderAuth {
    fn add_auth_headers(&self, headers: &mut HeaderMap) {
        let mut inner_headers = HeaderMap::new();
        self.inner.add_auth_headers(&mut inner_headers);
        for (name, value) in inner_headers.iter() {
            if name == http::header::AUTHORIZATION {
                // Authorization: Bearer <key> → x-api-key: <key>
                let token = value
                    .to_str()
                    .ok()
                    .map(|s| s.strip_prefix("Bearer ").unwrap_or(s).to_string());
                if let Some(token) = token
                    && let Ok(header_value) = HeaderValue::from_str(&token)
                {
                    headers.insert("x-api-key", header_value);
                }
            } else {
                // 其余鉴权头（如命令式 auth 注入的自定义头）原样保留
                headers.insert(name.clone(), value.clone());
            }
        }
        // 协议版本头必填；若用户已通过 provider http_headers 自定义则尊重用户配置
        if !headers.contains_key("anthropic-version") {
            headers.insert(
                "anthropic-version",
                HeaderValue::from_static(ANTHROPIC_VERSION),
            );
        }
    }
}

/// Anthropic Messages 协议的流式客户端。
///
/// 与 [`crate::endpoint::responses::ResponsesClient`] 同构：构造时注入传输层、
/// provider 端点配置与鉴权，`stream_request` 发起一次流式对话请求。
pub struct AnthropicMessagesClient<T: HttpTransport> {
    session: EndpointSession<T>,
}

impl<T: HttpTransport> AnthropicMessagesClient<T> {
    pub fn new(transport: T, provider: Provider, auth: SharedAuthProvider) -> Self {
        // 用鉴权包装器替换默认 Bearer 行为，其余管线完全复用
        let auth: SharedAuthProvider = Arc::new(AnthropicHeaderAuth { inner: auth });
        Self {
            session: EndpointSession::new(transport, provider, auth),
        }
    }

    pub fn with_telemetry(self, request: Option<Arc<dyn RequestTelemetry>>) -> Self {
        Self {
            session: self.session.with_request_telemetry(request),
        }
    }

    /// 发起一次流式 `/v1/messages` 请求，返回与 Responses 路径同构的事件流。
    pub async fn stream_request(
        &self,
        request: &AnthropicMessagesRequest,
        extra_headers: HeaderMap,
    ) -> Result<ResponseStream, ApiError> {
        let body = build_anthropic_messages_body(request);
        let stream_response = self
            .session
            .stream_with(Method::POST, "messages", extra_headers, Some(body), |req| {
                req.headers.insert(
                    http::header::ACCEPT,
                    HeaderValue::from_static("text/event-stream"),
                );
            })
            .await?;

        Ok(spawn_anthropic_response_stream(
            stream_response,
            self.session.provider().stream_idle_timeout,
        ))
    }
}

/// 组装完整的 Anthropic `/v1/messages` 请求体。
fn build_anthropic_messages_body(request: &AnthropicMessagesRequest) -> Value {
    let mut messages = convert_items_to_anthropic_messages(&request.input);
    attach_message_cache_breakpoints(&mut messages);
    let mut body = json!({
        "model": request.model,
        "max_tokens": request.max_tokens,
        "stream": true,
        "messages": messages,
    });
    if !request.system.is_empty() {
        // 用块数组携带 ephemeral 断点，避免每轮全额重算系统提示词。
        body["system"] = json!([{
            "type": "text",
            "text": request.system,
            "cache_control": ephemeral_cache_control(),
        }]);
    }
    if !request.tools.is_empty() {
        let mut tools = request.tools.clone();
        if let Some(last) = tools.last_mut().and_then(Value::as_object_mut) {
            last.insert("cache_control".to_string(), ephemeral_cache_control());
        }
        body["tools"] = json!(tools);
        let mut tool_choice = json!({"type": "auto"});
        if !request.parallel_tool_calls {
            // Anthropic 默认允许并行工具调用，通过该字段显式关闭
            tool_choice["disable_parallel_tool_use"] = json!(true);
        }
        body["tool_choice"] = tool_choice;
    }
    if request.adaptive_thinking {
        // adaptive 是 Claude 4.6+/Fable 5 唯一的思考开启方式；
        // 关闭思考时直接省略 thinking 字段（Fable 5 对显式 disabled 会报 400）
        body["thinking"] = json!({"type": "adaptive"});
    }
    if let Some(effort) = request.output_effort.as_deref().filter(|s| !s.is_empty()) {
        body["output_config"] = json!({"effort": effort});
    }
    body
}

fn ephemeral_cache_control() -> Value {
    json!({"type": "ephemeral"})
}

/// 在消息尾与前一用户轮各放一个缓存断点（连同 tools/system 总计 ≤ 4 个上限）。
fn attach_message_cache_breakpoints(messages: &mut [Value]) {
    let len = messages.len();
    if len == 0 {
        return;
    }
    if len >= 3 {
        attach_cache_control_to_message(&mut messages[len - 3]);
    }
    attach_cache_control_to_message(&mut messages[len - 1]);
}

/// 给单条消息最后一个可缓存内容块挂上断点（Anthropic 禁止在 thinking 块挂断点）。
fn attach_cache_control_to_message(message: &mut Value) {
    let Some(blocks) = message.get_mut("content").and_then(Value::as_array_mut) else {
        return;
    };
    for block in blocks.iter_mut().rev() {
        let Some(obj) = block.as_object_mut() else {
            continue;
        };
        let kind = obj.get("type").and_then(Value::as_str);
        if matches!(kind, Some("thinking" | "redacted_thinking") | None) {
            continue;
        }
        obj.insert("cache_control".to_string(), ephemeral_cache_control());
        break;
    }
}

/// 连续同角色内容块的合并累积器。
///
/// Anthropic 协议要求 messages 数组中 user/assistant 严格交替；wai 历史里
/// 相邻的同角色条目（如 assistant 文本 + assistant 工具调用）必须合并为
/// 一条消息的多个 content block。
#[derive(Default)]
struct MessageAccumulator {
    messages: Vec<Value>,
    current_role: Option<&'static str>,
    current_blocks: Vec<Value>,
}

impl MessageAccumulator {
    fn push(&mut self, role: &'static str, block: Value) {
        if self.current_role != Some(role) {
            self.flush();
            self.current_role = Some(role);
        }
        self.current_blocks.push(block);
    }

    fn flush(&mut self) {
        if let Some(role) = self.current_role.take()
            && !self.current_blocks.is_empty()
        {
            self.messages.push(json!({
                "role": role,
                "content": std::mem::take(&mut self.current_blocks),
            }));
        }
        self.current_blocks.clear();
    }

    fn finish(mut self) -> Vec<Value> {
        self.flush();
        self.messages
    }
}

/// 把 wai 会话历史翻译为 Anthropic messages 数组。
///
/// 映射关系：
/// - `Message{role}`           → 对应角色的 text / image block（system/developer 归入 user）
/// - `Reasoning`               → assistant `thinking` / `redacted_thinking` block（带签名回放）
/// - `FunctionCall`            → assistant `tool_use` block
/// - `FunctionCallOutput`      → user `tool_result` block
/// - 其余条目类型是 Responses 协议专属（本地 shell、web search 等），安全跳过
fn convert_items_to_anthropic_messages(items: &[ResponseItem]) -> Vec<Value> {
    let mut acc = MessageAccumulator::default();
    for item in items {
        match item {
            ResponseItem::Message { role, content, .. } => {
                if role == "assistant"
                    && let Some(comm) = InterAgentCommunication::from_message_content(content)
                {
                    let text = format_inter_agent_text(
                        comm.author.as_str(),
                        comm.recipient.as_str(),
                        &comm.other_recipients,
                        comm.body_text(),
                    );
                    if !text.is_empty() {
                        acc.push("user", json!({"type": "text", "text": text}));
                    }
                    continue;
                }
                // Anthropic 的 messages 里没有 system 角色；历史中偶发的
                // system/developer 消息按 user 处理，语义最接近
                let target_role = if role == "assistant" {
                    "assistant"
                } else {
                    "user"
                };
                for content_item in content {
                    match content_item {
                        ContentItem::InputText { text } | ContentItem::OutputText { text } => {
                            if text.is_empty() {
                                continue;
                            }
                            acc.push(target_role, json!({"type": "text", "text": text}));
                        }
                        ContentItem::InputImage { image_url, .. } => {
                            if let Some(block) = image_block_from_url(image_url) {
                                acc.push(target_role, block);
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
                // Anthropic 要求：带 tool_use 的 assistant 轮在下一次请求中必须
                // 原样回放 thinking 块（含 signature），否则会 400。
                // 约定（与 SSE 侧对偶）：
                //   普通 thinking   → content=思考文本, encrypted_content=signature
                //   redacted 思考   → content=空,       encrypted_content=data
                let text = content
                    .as_ref()
                    .map(|items| {
                        items
                            .iter()
                            .map(|c| match c {
                                ReasoningItemContent::ReasoningText { text }
                                | ReasoningItemContent::Text { text } => text.as_str(),
                            })
                            .collect::<Vec<_>>()
                            .join("")
                    })
                    .unwrap_or_default();
                match encrypted_content {
                    Some(signature) if !text.is_empty() => {
                        acc.push(
                            "assistant",
                            json!({
                                "type": "thinking",
                                "thinking": text,
                                "signature": signature,
                            }),
                        );
                    }
                    Some(data) if !data.is_empty() => {
                        acc.push(
                            "assistant",
                            json!({"type": "redacted_thinking", "data": data}),
                        );
                    }
                    // 无签名的 thinking 无法回放（API 会拒绝），跳过
                    _ => {}
                }
            }
            ResponseItem::FunctionCall {
                name,
                namespace,
                arguments,
                call_id,
                ..
            } => {
                // arguments 是 JSON 字符串；解析失败时退化为空对象，避免整轮请求失败
                let input: Value =
                    serde_json::from_str(arguments).unwrap_or_else(|_| json!({}));
                // 来自 Responses wire 旧会话的 namespace 调用按摊平名回放，与本协议下发的
                // 工具名（create_tools_json_for_anthropic_api 的摊平规则）一致
                let name = ToolName::new(namespace.clone(), name.clone()).flattened_name();
                acc.push(
                    "assistant",
                    json!({
                        "type": "tool_use",
                        "id": call_id,
                        "name": name,
                        "input": input,
                    }),
                );
            }
            ResponseItem::AgentMessage {
                author,
                recipient,
                content,
            } => {
                let text = format_agent_message_text(author, recipient, content);
                if !text.is_empty() {
                    acc.push("user", json!({"type": "text", "text": text}));
                }
            }
            ResponseItem::FunctionCallOutput { call_id, output } => {
                let mut block = json!({
                    "type": "tool_result",
                    "tool_use_id": call_id,
                    "content": tool_result_content(&output.body),
                });
                if output.success == Some(false) {
                    block["is_error"] = json!(true);
                }
                acc.push("user", block);
            }
            other => {
                debug!("anthropic messages: 跳过不支持的历史条目类型: {other:?}");
            }
        }
    }
    acc.finish()
}

/// 工具执行结果 → Anthropic `tool_result.content`。
///
/// 纯文本结果直接传字符串；结构化结果转换为 text / image block 数组。
fn tool_result_content(body: &FunctionCallOutputBody) -> Value {
    match body {
        FunctionCallOutputBody::Text(text) => json!(text),
        FunctionCallOutputBody::ContentItems(items) => {
            let blocks: Vec<Value> = items
                .iter()
                .filter_map(|item| match item {
                    FunctionCallOutputContentItem::InputText { text } => {
                        Some(json!({"type": "text", "text": text}))
                    }
                    FunctionCallOutputContentItem::InputImage { image_url, .. } => {
                        image_block_from_url(image_url)
                    }
                    _ => None,
                })
                .collect();
            json!(blocks)
        }
    }
}

/// 图片 URL → Anthropic image block（经共享规范化器，见 [`crate::endpoint::image_source`]）。
///
/// data URL → base64 source（media_type 已归一）；http(s) URL → Anthropic 原生 url source；
/// 本地路径 / 无法解析 → None（跳过该图，绝不当作 url 误发）。
fn image_block_from_url(image_url: &str) -> Option<Value> {
    match normalize_image_source(image_url)? {
        NormalizedImageSource::Base64 { media_type, data } => Some(json!({
            "type": "image",
            "source": {
                "type": "base64",
                "media_type": media_type,
                "data": data,
            },
        })),
        NormalizedImageSource::Remote { url } => Some(json!({
            "type": "image",
            "source": {"type": "url", "url": url},
        })),
    }
}

#[cfg(test)]
#[path = "anthropic_messages_tests.rs"]
mod tests;
