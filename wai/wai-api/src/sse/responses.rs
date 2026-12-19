use crate::common::ResponseEvent;
use crate::common::ResponseStream;
use crate::error::ApiError;
use crate::rate_limits::parse_all_rate_limits;
use crate::telemetry::SseTelemetry;
use wai_client::ByteStream;
use wai_client::StreamResponse;
use wai_protocol::models::ResponseItem;
use wai_protocol::protocol::ModelVerification;
use wai_protocol::protocol::TokenUsage;
use wai_protocol::protocol::TurnModerationMetadataEvent;
use eventsource_stream::Eventsource;
use futures::StreamExt;
use serde::Deserialize;
use serde_json::Value;
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::OnceLock;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio::time::timeout;
use tracing::debug;
use tracing::trace;

const X_REASONING_INCLUDED_HEADER: &str = "x-reasoning-included";
const OPENAI_MODEL_HEADER: &str = "openai-model";
const REQUEST_ID_HEADER: &str = "x-request-id";
const TRUSTED_ACCESS_FOR_CYBER_VERIFICATION: &str = "trusted_access_for_cyber";

pub fn spawn_response_stream(
    stream_response: StreamResponse,
    idle_timeout: Duration,
    telemetry: Option<Arc<dyn SseTelemetry>>,
    turn_state: Option<Arc<OnceLock<String>>>,
) -> ResponseStream {
    let rate_limit_snapshots = parse_all_rate_limits(&stream_response.headers);
    let models_etag = stream_response
        .headers
        .get("X-Models-Etag")
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);
    let server_model = stream_response
        .headers
        .get(OPENAI_MODEL_HEADER)
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);
    let reasoning_included = stream_response
        .headers
        .get(X_REASONING_INCLUDED_HEADER)
        .is_some();
    let upstream_request_id = stream_response
        .headers
        .get(REQUEST_ID_HEADER)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    if let Some(turn_state) = turn_state.as_ref()
        && let Some(header_value) = stream_response
            .headers
            .get("x-codex-turn-state")
            .and_then(|v| v.to_str().ok())
    {
        let _ = turn_state.set(header_value.to_string());
    }
    let (tx_event, rx_event) = mpsc::channel::<Result<ResponseEvent, ApiError>>(1600);
    tokio::spawn(async move {
        if let Some(model) = server_model {
            let _ = tx_event.send(Ok(ResponseEvent::ServerModel(model))).await;
        }
        for snapshot in rate_limit_snapshots {
            let _ = tx_event.send(Ok(ResponseEvent::RateLimits(snapshot))).await;
        }
        if let Some(etag) = models_etag {
            let _ = tx_event.send(Ok(ResponseEvent::ModelsEtag(etag))).await;
        }
        if reasoning_included {
            let _ = tx_event
                .send(Ok(ResponseEvent::ServerReasoningIncluded(true)))
                .await;
        }
        process_sse(stream_response.bytes, tx_event, idle_timeout, telemetry).await;
    });

    ResponseStream {
        rx_event,
        upstream_request_id,
    }
}

#[derive(Debug, Deserialize)]
#[allow(dead_code)]
struct Error {
    r#type: Option<String>,
    code: Option<String>,
    message: Option<String>,
    plan_type: Option<String>,
    resets_at: Option<i64>,
}

#[derive(Debug, Deserialize)]
struct ResponseCompleted {
    #[serde(default)]
    output: Vec<Value>,
    id: String,
    #[serde(default)]
    usage: Option<ResponseCompletedUsage>,
    #[serde(default)]
    end_turn: Option<bool>,
}

#[derive(Debug, Deserialize)]
struct ResponseCompletedUsage {
    input_tokens: i64,
    input_tokens_details: Option<ResponseCompletedInputTokensDetails>,
    output_tokens: i64,
    output_tokens_details: Option<ResponseCompletedOutputTokensDetails>,
    total_tokens: i64,
}

impl From<ResponseCompletedUsage> for TokenUsage {
    fn from(val: ResponseCompletedUsage) -> Self {
        TokenUsage {
            input_tokens: val.input_tokens,
            cached_input_tokens: val
                .input_tokens_details
                .map(|d| d.cached_tokens)
                .unwrap_or(0),
            output_tokens: val.output_tokens,
            reasoning_output_tokens: val
                .output_tokens_details
                .map(|d| d.reasoning_tokens)
                .unwrap_or(0),
            total_tokens: val.total_tokens,
        }
    }
}

#[derive(Debug, Deserialize)]
struct ResponseCompletedInputTokensDetails {
    cached_tokens: i64,
}

#[derive(Debug, Deserialize)]
struct ResponseCompletedOutputTokensDetails {
    reasoning_tokens: i64,
}

#[derive(Deserialize, Debug)]
pub struct ResponsesStreamEvent {
    #[serde(rename = "type")]
    pub(crate) kind: String,
    headers: Option<Value>,
    metadata: Option<Value>,
    response: Option<Value>,
    item: Option<Value>,
    output_index: Option<usize>,
    item_id: Option<String>,
    call_id: Option<String>,
    delta: Option<String>,
    summary_index: Option<i64>,
    content_index: Option<i64>,
    code: Option<String>,
    message: Option<String>,
}

impl ResponsesStreamEvent {
    pub fn kind(&self) -> &str {
        &self.kind
    }

    /// Returns the effective model reported by the server, if present.
    ///
    /// Precedence:
    /// 1. `response.headers` for standard Responses stream events.
    /// 2. top-level `headers` for websocket metadata events.
    pub fn response_model(&self) -> Option<String> {
        let response_headers_model = self
            .response
            .as_ref()
            .and_then(|response| response.get("headers"))
            .and_then(header_openai_model_value_from_json);

        match response_headers_model {
            Some(model) => Some(model),
            None => self
                .headers
                .as_ref()
                .and_then(header_openai_model_value_from_json),
        }
    }

    pub(crate) fn model_verifications(&self) -> Option<Vec<ModelVerification>> {
        if self.kind() != "response.metadata" {
            return None;
        }

        self.metadata
            .as_ref()
            .and_then(|metadata| metadata.get("openai_verification_recommendation"))
            .and_then(model_verifications_from_json_value)
    }

    pub(crate) fn turn_moderation_metadata(&self) -> Option<TurnModerationMetadataEvent> {
        if self.kind() != "response.metadata" {
            return None;
        }

        self.metadata
            .as_ref()
            .and_then(|metadata| metadata.get("openai_chatgpt_moderation_metadata"))
            .cloned()
            .map(|metadata| TurnModerationMetadataEvent { metadata })
    }
}

fn header_openai_model_value_from_json(value: &Value) -> Option<String> {
    let headers = value.as_object()?;
    headers.iter().find_map(|(name, value)| {
        if name.eq_ignore_ascii_case("openai-model") || name.eq_ignore_ascii_case("x-openai-model")
        {
            json_value_as_string(value)
        } else {
            None
        }
    })
}

fn model_verifications_from_json_value(value: &Value) -> Option<Vec<ModelVerification>> {
    let verifications = value
        .as_array()
        .map(|items| {
            let mut verifications = Vec::new();
            for verification in items
                .iter()
                .filter_map(Value::as_str)
                .filter_map(parse_model_verification)
            {
                if !verifications.contains(&verification) {
                    verifications.push(verification);
                }
            }
            verifications
        })
        .unwrap_or_default();

    if verifications.is_empty() {
        None
    } else {
        Some(verifications)
    }
}

fn parse_model_verification(value: &str) -> Option<ModelVerification> {
    match value {
        TRUSTED_ACCESS_FOR_CYBER_VERIFICATION => Some(ModelVerification::TrustedAccessForCyber),
        _ => None,
    }
}

fn json_value_as_string(value: &Value) -> Option<String> {
    match value {
        Value::String(value) => Some(value.clone()),
        Value::Array(items) => items.first().and_then(json_value_as_string),
        _ => None,
    }
}

/// HTTP 和 WebSocket 共用单次生成的输出记录，避免完成快照重复执行工具。
#[derive(Default)]
pub(crate) struct ResponsesOutput {
    seen: HashSet<(String, String)>,
    warmup: bool,
}

impl ResponsesOutput {
    pub(crate) fn new(warmup: bool) -> Self {
        Self {
            warmup,
            ..Default::default()
        }
    }

    fn finish_item(
        &mut self,
        item: Value,
        index: Option<usize>,
    ) -> Result<Option<ResponseEvent>, ApiError> {
        let kind = item["type"].as_str().unwrap_or_default();
        // 工具以 call_id 去重，网关可能只在完成快照中补齐条目 id。
        let key = item["call_id"]
            .as_str()
            .filter(|id| !id.is_empty())
            .or_else(|| item["id"].as_str().filter(|id| !id.is_empty()))
            .map(|id| format!("id:{id}"))
            .unwrap_or_else(|| format!("index:{}", index.unwrap_or(self.seen.len())));
        let identity = (kind.to_owned(), key);
        if self.seen.contains(&identity) {
            return Ok(None);
        }
        let parsed = parse_output_item(item)?;
        match &parsed {
            ResponseItem::Message { content, .. } if !content.iter().any(|part| matches!(
                part, wai_protocol::models::ContentItem::OutputText { text } if !text.trim().is_empty()
            )) => return Ok(None),
            ResponseItem::Other => return Ok(None),
            _ => {}
        }
        self.seen.insert(identity);
        Ok(Some(ResponseEvent::OutputItemDone(parsed)))
    }

    pub(crate) async fn dispatch(
        &mut self,
        event: ResponsesStreamEvent,
        tx: &mpsc::Sender<Result<ResponseEvent, ApiError>>,
    ) -> Result<bool, ApiError> {
        let send = |event| async move {
            tx.send(Ok(event))
                .await
                .map_err(|_| ApiError::Stream("response event consumer dropped".into()))
        };
        match event.kind.as_str() {
            "response.output_item.done" => {
                let item = event.item.ok_or_else(|| {
                    ApiError::Stream("response.output_item.done missing item".into())
                })?;
                if let Some(done) = self.finish_item(item, event.output_index)? {
                    send(done).await?;
                }
            }
            "response.completed" => {
                let response = event.response.ok_or_else(|| {
                    ApiError::Stream("response.completed missing response".into())
                })?;
                let resp: ResponseCompleted = serde_json::from_value(response).map_err(|err| {
                    ApiError::Stream(format!("failed to parse ResponseCompleted: {err}"))
                })?;
                for (index, item) in resp.output.into_iter().enumerate() {
                    if let Some(done) = self.finish_item(item, Some(index))? {
                        send(done).await?;
                    }
                }
                if !self.warmup && self.seen.is_empty() {
                    return Err(ApiError::Stream("模型这次没有返回任何内容".into()));
                }
                send(ResponseEvent::Completed {
                    response_id: resp.id,
                    token_usage: resp.usage.map(Into::into),
                    end_turn: resp.end_turn,
                })
                .await?;
                return Ok(true);
            }
            _ => {
                if let Some(parsed) = process_responses_event(event)? {
                    send(parsed).await?;
                }
            }
        }
        Ok(false)
    }
}

fn parse_output_item(mut item: Value) -> Result<ResponseItem, ApiError> {
    // 拒答沿用助手正文的展示和历史回放链路。
    if item["type"] == "message"
        && let Some(parts) = item["content"].as_array_mut()
    {
        for part in parts {
            if part["type"] == "refusal" {
                let text = part["refusal"].take();
                *part = serde_json::json!({"type":"output_text","text":text});
            }
        }
    }
    render_web_citations_in_output_item(&mut item);
    serde_json::from_value(item)
        .map_err(|err| ApiError::Stream(format!("invalid response output item: {err}")))
}

fn process_responses_event(event: ResponsesStreamEvent) -> Result<Option<ResponseEvent>, ApiError> {
    match event.kind.as_str() {
        "response.output_text.delta" | "response.refusal.delta" => {
            if let (Some(item_id), Some(delta)) = (event.item_id, event.delta) {
                return Ok(Some(ResponseEvent::OutputTextDelta { item_id, delta }));
            }
            return Err(ApiError::Stream(format!(
                "{} missing item_id or delta",
                event.kind
            )));
        }
        "response.custom_tool_call_input.delta" => {
            if let (Some(delta), Some(item_id)) =
                (event.delta, event.item_id.clone().or(event.call_id.clone()))
            {
                return Ok(Some(ResponseEvent::ToolCallInputDelta {
                    item_id,
                    call_id: event.call_id,
                    delta,
                }));
            }
            return Err(ApiError::Stream(
                "response.custom_tool_call_input.delta missing item_id or delta".into(),
            ));
        }
        "response.reasoning_summary_text.delta" => {
            if let (Some(item_id), Some(delta), Some(summary_index)) =
                (event.item_id, event.delta, event.summary_index)
            {
                return Ok(Some(ResponseEvent::ReasoningSummaryDelta {
                    item_id,
                    delta,
                    summary_index,
                }));
            }
            return Err(ApiError::Stream(
                "response.reasoning_summary_text.delta missing item_id, delta, or summary_index"
                    .into(),
            ));
        }
        "response.reasoning_text.delta" => {
            if let (Some(item_id), Some(delta), Some(content_index)) =
                (event.item_id, event.delta, event.content_index)
            {
                return Ok(Some(ResponseEvent::ReasoningContentDelta {
                    item_id,
                    delta,
                    content_index,
                }));
            }
            return Err(ApiError::Stream(
                "response.reasoning_text.delta missing item_id, delta, or content_index".into(),
            ));
        }
        "response.created" => {
            if event.response.is_some() {
                return Ok(Some(ResponseEvent::Created {}));
            }
        }
        "response.failed" => {
            if let Some(resp_val) = event.response {
                let mut response_error = ApiError::Stream("response.failed event received".into());
                if let Some(error) = resp_val.get("error")
                    && let Ok(error) = serde_json::from_value::<Error>(error.clone())
                {
                    response_error = api_error_from_sse_error(error);
                }
                return Err(response_error);
            }

            return Err(ApiError::Stream("response.failed event received".into()));
        }
        // 网关可能以顶层 {"type":"error"} 报错(如 context_too_large)后关流；不映射会被误判成可重试断流
        "error" => {
            let error = Error {
                r#type: None,
                code: event.code,
                message: event.message,
                plan_type: None,
                resets_at: None,
            };
            return Err(api_error_from_sse_error(error));
        }
        "response.incomplete" => {
            let reason = event.response.as_ref().and_then(|response| {
                response
                    .get("incomplete_details")
                    .and_then(|details| details.get("reason"))
                    .and_then(Value::as_str)
            });
            let reason = reason.unwrap_or("unknown");
            let message = format!("Incomplete response returned, reason: {reason}");
            return Err(ApiError::Stream(message));
        }
        "response.output_item.added" => {
            let item = event.item.ok_or_else(|| {
                ApiError::Stream("response.output_item.added missing item".into())
            })?;
            return Ok(Some(ResponseEvent::OutputItemAdded(parse_output_item(
                item,
            )?)));
        }
        "response.reasoning_summary_part.added" => {
            if let (Some(item_id), Some(summary_index)) = (event.item_id, event.summary_index) {
                return Ok(Some(ResponseEvent::ReasoningSummaryPartAdded {
                    item_id,
                    summary_index,
                }));
            }
            return Err(ApiError::Stream(
                "response.reasoning_summary_part.added missing item_id or summary_index".into(),
            ));
        }
        _ => {
            trace!("unhandled responses event: {}", event.kind);
        }
    }

    Ok(None)
}

const WEB_CITATION_START: &str = "\u{E200}cite";
const WEB_CITATION_END: &str = "\u{E201}";
const WEB_CITATION_REF_SEPARATOR: char = '\u{E202}';

#[derive(Debug)]
struct UrlCitation {
    start_index: Option<usize>,
    end_index: Option<usize>,
    url: String,
}

#[derive(Debug)]
struct CitationMarker {
    byte_start: usize,
    byte_end: usize,
    char_start: usize,
    char_end: usize,
    reference_count: usize,
}

/// 把 Responses `output_text.annotations` 中的真实 URL 写回正文，随后现有协议即可按普通 Markdown 传递。
fn render_web_citations_in_output_item(item: &mut Value) {
    let Some(content) = item.get_mut("content").and_then(Value::as_array_mut) else {
        return;
    };

    let mut next_number = 1;
    for entry in content {
        if entry.get("type").and_then(Value::as_str) != Some("output_text") {
            continue;
        }
        let Some(text) = entry.get("text").and_then(Value::as_str) else {
            continue;
        };
        let citations = entry
            .get("annotations")
            .and_then(Value::as_array)
            .map(|annotations| {
                annotations
                    .iter()
                    .filter_map(parse_url_citation)
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        if !text.contains(WEB_CITATION_START) {
            continue;
        }

        let rendered = render_web_citation_markers(text, &citations, &mut next_number);
        if let Some(object) = entry.as_object_mut() {
            object.insert("text".to_string(), Value::String(rendered));
        }
    }
}

/// 解析扁平或 `{url_citation:{…}}` 两种 Responses annotation 形状。
fn parse_url_citation(annotation: &Value) -> Option<UrlCitation> {
    if let Some(kind) = annotation.get("type").and_then(Value::as_str)
        && kind != "url_citation"
    {
        return None;
    }
    let payload = annotation.get("url_citation").unwrap_or(annotation);
    let url = payload.get("url").and_then(Value::as_str)?.trim();
    if url.is_empty() {
        return None;
    }
    Some(UrlCitation {
        start_index: payload
            .get("start_index")
            .or_else(|| annotation.get("start_index"))
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok()),
        end_index: payload
            .get("end_index")
            .or_else(|| annotation.get("end_index"))
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok()),
        url: url.to_string(),
    })
}

/// 将每个内部 cite marker 替换成 `[1]` 形式的真实 Markdown 链接；无 URL 的 marker 直接移除。
fn render_web_citation_markers(
    text: &str,
    citations: &[UrlCitation],
    next_number: &mut usize,
) -> String {
    let markers = citation_markers(text);
    if markers.is_empty() {
        return text.to_string();
    }

    let mut used = vec![false; citations.len()];
    let mut output = String::with_capacity(text.len() + citations.len() * 24);
    let mut cursor = 0;
    for marker in markers {
        output.push_str(&text[cursor..marker.byte_start]);
        let mut selected = citations
            .iter()
            .enumerate()
            .filter(|(index, citation)| {
                !used[*index] && citation_range_overlaps_marker(citation, &marker)
            })
            .map(|(index, _)| index)
            .collect::<Vec<_>>();

        if selected.is_empty() {
            selected.extend(
                used.iter()
                    .enumerate()
                    .filter(|(_, is_used)| !**is_used)
                    .map(|(index, _)| index)
                    .take(marker.reference_count),
            );
        }

        let mut rendered_urls: Vec<&str> = Vec::new();
        for index in selected {
            used[index] = true;
            let url = &citations[index].url;
            if rendered_urls.contains(&url.as_str()) {
                continue;
            }
            rendered_urls.push(url);
            output.push_str(&format!(
                "[[{}]](<{}>)",
                *next_number,
                markdown_link_destination(url)
            ));
            *next_number += 1;
        }
        cursor = marker.byte_end;
    }
    output.push_str(&text[cursor..]);
    output
}

/// 找出正文中完整 cite marker 的字节区间、字符区间和内部 ref 数量。
fn citation_markers(text: &str) -> Vec<CitationMarker> {
    let mut result = Vec::new();
    let mut cursor = 0;
    while let Some(relative_start) = text[cursor..].find(WEB_CITATION_START) {
        let byte_start = cursor + relative_start;
        let payload_start = byte_start + WEB_CITATION_START.len();
        let Some(relative_end) = text[payload_start..].find(WEB_CITATION_END) else {
            break;
        };
        let marker_end_start = payload_start + relative_end;
        let byte_end = marker_end_start + WEB_CITATION_END.len();
        let payload = &text[payload_start..marker_end_start];
        let reference_count = payload
            .chars()
            .filter(|ch| *ch == WEB_CITATION_REF_SEPARATOR)
            .count()
            .max(1);
        result.push(CitationMarker {
            byte_start,
            byte_end,
            char_start: text[..byte_start].chars().count(),
            char_end: text[..byte_end].chars().count(),
            reference_count,
        });
        cursor = byte_end;
    }
    result
}

/// 判断 annotation 的字符索引是否覆盖当前 marker；缺少索引时交给顺序匹配。
fn citation_range_overlaps_marker(citation: &UrlCitation, marker: &CitationMarker) -> bool {
    let (Some(start), Some(end)) = (citation.start_index, citation.end_index) else {
        return false;
    };
    start < marker.char_end && end > marker.char_start
}

/// 使用 CommonMark 尖括号链接目的地，并转义会提前结束目的地的字符。
fn markdown_link_destination(url: &str) -> String {
    url.replace('\\', "%5C")
        .replace('<', "%3C")
        .replace('>', "%3E")
        .replace(' ', "%20")
}

pub async fn process_sse(
    stream: ByteStream,
    tx_event: mpsc::Sender<Result<ResponseEvent, ApiError>>,
    idle_timeout: Duration,
    telemetry: Option<Arc<dyn SseTelemetry>>,
) {
    let mut stream = stream.eventsource();
    let mut output = ResponsesOutput::default();
    let mut last_server_model: Option<String> = None;

    loop {
        let start = Instant::now();
        let response = timeout(idle_timeout, stream.next()).await;
        if let Some(t) = telemetry.as_ref() {
            t.on_sse_poll(&response, start.elapsed());
        }
        let sse = match response {
            Ok(Some(Ok(sse))) => sse,
            Ok(Some(Err(e))) => {
                debug!("SSE Error: {e:#}");
                let _ = tx_event.send(Err(ApiError::Stream(e.to_string()))).await;
                return;
            }
            Ok(None) => {
                let error = ApiError::Stream("stream closed before response.completed".into());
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

        trace!("SSE event: {}", &sse.data);

        let event: ResponsesStreamEvent = match serde_json::from_str(&sse.data) {
            Ok(event) => event,
            Err(e) => {
                if sse.data.trim().is_empty() || sse.data.trim() == "[DONE]" {
                    continue;
                }
                let _ = tx_event
                    .send(Err(ApiError::Stream(format!(
                        "invalid Responses SSE event: {e}"
                    ))))
                    .await;
                return;
            }
        };
        let model_verifications = event.model_verifications();
        let turn_moderation_metadata = event.turn_moderation_metadata();

        if let Some(model) = event.response_model()
            && last_server_model.as_deref() != Some(model.as_str())
        {
            if tx_event
                .send(Ok(ResponseEvent::ServerModel(model.clone())))
                .await
                .is_err()
            {
                return;
            }
            last_server_model = Some(model);
        }
        if let Some(verifications) = model_verifications
            && tx_event
                .send(Ok(ResponseEvent::ModelVerifications(verifications)))
                .await
                .is_err()
        {
            return;
        }
        if let Some(metadata) = turn_moderation_metadata
            && tx_event
                .send(Ok(ResponseEvent::TurnModerationMetadata(metadata)))
                .await
                .is_err()
        {
            return;
        }

        match output.dispatch(event, &tx_event).await {
            Ok(true) => return,
            Ok(false) => {}
            Err(error) => {
                let _ = tx_event.send(Err(error)).await;
                return;
            }
        }
    }
}

fn try_parse_retry_after(err: &Error) -> Option<Duration> {
    if err.code.as_deref() != Some("rate_limit_exceeded") {
        return None;
    }

    let re = rate_limit_regex();
    if let Some(message) = &err.message
        && let Some(captures) = re.captures(message)
    {
        let seconds = captures.get(1);
        let unit = captures.get(2);

        if let (Some(value), Some(unit)) = (seconds, unit) {
            let value = value.as_str().parse::<f64>().ok()?;
            let unit = unit.as_str().to_ascii_lowercase();

            if unit == "s" || unit.starts_with("second") {
                return Some(Duration::from_secs_f64(value));
            } else if unit == "ms" {
                return Some(Duration::from_millis(value as u64));
            }
        }
    }
    None
}

fn api_error_from_sse_error(error: Error) -> ApiError {
    if is_context_window_error(&error) {
        ApiError::ContextWindowExceeded
    } else if is_quota_exceeded_error(&error) {
        ApiError::QuotaExceeded
    } else if is_usage_not_included(&error) {
        ApiError::UsageNotIncluded
    } else if is_cyber_policy_error(&error) {
        let message = cyber_policy_message(error.message);
        ApiError::CyberPolicy { message }
    } else if is_invalid_prompt_error(&error) {
        let message = error
            .message
            .unwrap_or_else(|| "Invalid request.".to_string());
        ApiError::InvalidRequest { message }
    } else if is_server_overloaded_error(&error) {
        ApiError::ServerOverloaded
    } else {
        let delay = try_parse_retry_after(&error);
        let message = error.message.unwrap_or_default();
        ApiError::Retryable { message, delay }
    }
}

fn is_context_window_error(error: &Error) -> bool {
    matches!(
        error.code.as_deref(),
        Some("context_length_exceeded") | Some("context_too_large")
    )
}

fn is_quota_exceeded_error(error: &Error) -> bool {
    error.code.as_deref() == Some("insufficient_quota")
}

fn is_usage_not_included(error: &Error) -> bool {
    error.code.as_deref() == Some("usage_not_included")
}

fn is_invalid_prompt_error(error: &Error) -> bool {
    error.code.as_deref() == Some("invalid_prompt")
}

fn is_cyber_policy_error(error: &Error) -> bool {
    error.code.as_deref() == Some("cyber_policy")
}

fn is_server_overloaded_error(error: &Error) -> bool {
    error.code.as_deref() == Some("server_is_overloaded")
        || error.code.as_deref() == Some("slow_down")
}

fn cyber_policy_fallback_message() -> String {
    "This request has been flagged for possible cybersecurity risk.".to_string()
}

fn cyber_policy_message(message: Option<String>) -> String {
    message
        .filter(|message| !message.trim().is_empty())
        .unwrap_or_else(cyber_policy_fallback_message)
}

fn rate_limit_regex() -> &'static regex_lite::Regex {
    static RE: std::sync::OnceLock<regex_lite::Regex> = std::sync::OnceLock::new();
    #[expect(clippy::unwrap_used)]
    RE.get_or_init(|| {
        regex_lite::Regex::new(r"(?i)try again in\s*(\d+(?:\.\d+)?)\s*(s|ms|seconds?)").unwrap()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use assert_matches::assert_matches;
    use bytes::Bytes;
    use wai_client::StreamResponse;
    use wai_client::TransportError;
    use wai_protocol::models::ContentItem;
    use wai_protocol::models::MessagePhase;
    use wai_protocol::models::ResponseItem;
    use futures::TryStreamExt;
    use futures::stream;
    use http::HeaderMap;
    use http::HeaderValue;
    use http::StatusCode;
    use pretty_assertions::assert_eq;
    use serde_json::json;
    use tokio::sync::mpsc;
    use tokio_test::io::Builder as IoBuilder;
    use tokio_util::io::ReaderStream;

    async fn collect_events(chunks: &[&[u8]]) -> Vec<Result<ResponseEvent, ApiError>> {
        let mut builder = IoBuilder::new();
        for chunk in chunks {
            builder.read(chunk);
        }

        let reader = builder.build();
        let stream =
            ReaderStream::new(reader).map_err(|err| TransportError::Network(err.to_string()));
        let (tx, mut rx) = mpsc::channel::<Result<ResponseEvent, ApiError>>(16);
        tokio::spawn(process_sse(
            Box::pin(stream),
            tx,
            idle_timeout(),
            /*telemetry*/ None,
        ));

        let mut events = Vec::new();
        while let Some(ev) = rx.recv().await {
            events.push(ev);
        }
        events
    }

    async fn run_sse(events: Vec<serde_json::Value>) -> Vec<ResponseEvent> {
        let mut body = String::new();
        for e in events {
            let kind = e
                .get("type")
                .and_then(|v| v.as_str())
                .expect("fixture event missing type");
            if e.as_object().map(|o| o.len() == 1).unwrap_or(false) {
                body.push_str(&format!("event: {kind}\n\n"));
            } else {
                body.push_str(&format!("event: {kind}\ndata: {e}\n\n"));
            }
        }

        let (tx, mut rx) = mpsc::channel::<Result<ResponseEvent, ApiError>>(8);
        let stream = ReaderStream::new(std::io::Cursor::new(body))
            .map_err(|err| TransportError::Network(err.to_string()));
        tokio::spawn(process_sse(
            Box::pin(stream),
            tx,
            idle_timeout(),
            /*telemetry*/ None,
        ));

        let mut out = Vec::new();
        while let Some(ev) = rx.recv().await {
            out.push(ev.expect("channel closed"));
        }
        out
    }

    fn idle_timeout() -> Duration {
        Duration::from_millis(1000)
    }

    #[tokio::test]
    async fn parses_items_and_completed() {
        let item1 = json!({
            "type": "response.output_item.done",
            "item": {
                "type": "message",
                "role": "assistant",
                "content": [{"type": "output_text", "text": "Hello"}],
                "phase": "commentary"
            }
        })
        .to_string();

        let item2 = json!({
            "type": "response.output_item.done",
            "item": {
                "type": "message",
                "role": "assistant",
                "content": [{"type": "output_text", "text": "World"}]
            }
        })
        .to_string();

        let completed = json!({
            "type": "response.completed",
            "response": { "id": "resp1" }
        })
        .to_string();

        let sse1 = format!("event: response.output_item.done\ndata: {item1}\n\n");
        let sse2 = format!("event: response.output_item.done\ndata: {item2}\n\n");
        let sse3 = format!("event: response.completed\ndata: {completed}\n\n");

        let events = collect_events(&[sse1.as_bytes(), sse2.as_bytes(), sse3.as_bytes()]).await;

        assert_eq!(events.len(), 3);

        assert_matches!(
            &events[0],
            Ok(ResponseEvent::OutputItemDone(ResponseItem::Message {
                role,
                phase: Some(MessagePhase::Commentary),
                ..
            })) if role == "assistant"
        );

        assert_matches!(
            &events[1],
            Ok(ResponseEvent::OutputItemDone(ResponseItem::Message { role, .. }))
                if role == "assistant"
        );

        match &events[2] {
            Ok(ResponseEvent::Completed {
                response_id,
                token_usage,
                end_turn,
            }) => {
                assert_eq!(response_id, "resp1");
                assert!(token_usage.is_none());
                assert!(end_turn.is_none());
            }
            other => panic!("unexpected third event: {other:?}"),
        }
    }

    #[test]
    /// 扁平 annotation 的字符范围应命中 cite marker，并生成单个编号链接。
    fn renders_single_flat_url_citation() {
        let text = "结论。\u{E200}cite\u{E202}turn7search0\u{E201}";
        let citations = vec![UrlCitation {
            start_index: Some(3),
            end_index: Some(text.chars().count()),
            url: "https://example.com/source".to_string(),
        }];
        let mut next_number = 1;

        assert_eq!(
            render_web_citation_markers(text, &citations, &mut next_number),
            "结论。[[1]](<https://example.com/source>)"
        );
        assert_eq!(next_number, 2);
    }

    #[test]
    /// 一个包含多个 ref 的 marker 应按来源顺序生成多个可点击编号。
    fn renders_multiple_urls_for_one_marker() {
        let text = "资料\u{E200}cite\u{E202}turn7search0\u{E202}turn7search1\u{E201}";
        let citations = vec![
            UrlCitation {
                start_index: None,
                end_index: None,
                url: "https://example.com/a".to_string(),
            },
            UrlCitation {
                start_index: None,
                end_index: None,
                url: "https://example.com/b".to_string(),
            },
        ];
        let mut next_number = 1;

        assert_eq!(
            render_web_citation_markers(text, &citations, &mut next_number),
            "资料[[1]](<https://example.com/a>)[[2]](<https://example.com/b>)"
        );
    }

    #[test]
    /// 嵌套 annotation 的 URL 与顶层字符范围应合并为同一条引用记录。
    fn parses_nested_url_citation_with_top_level_range() {
        let annotation = json!({
            "type": "url_citation",
            "start_index": 4,
            "end_index": 12,
            "url_citation": { "url": "https://example.com/nested" }
        });

        let citation = parse_url_citation(&annotation).expect("nested citation should parse");

        assert_eq!(citation.start_index, Some(4));
        assert_eq!(citation.end_index, Some(12));
        assert_eq!(citation.url, "https://example.com/nested");
    }

    #[test]
    /// 没有内部 cite marker 的普通 Markdown 不应被 annotation 改写。
    fn preserves_regular_markdown_without_internal_marker() {
        let mut item = json!({
            "type": "message",
            "role": "assistant",
            "content": [{
                "type": "output_text",
                "text": "[官网](https://example.com)",
                "annotations": [{
                    "type": "url_citation",
                    "url": "https://example.com/source"
                }]
            }]
        });

        render_web_citations_in_output_item(&mut item);

        assert_eq!(item["content"][0]["text"], "[官网](https://example.com)");
    }

    #[test]
    /// 完成事件反序列化后的协议文本应已经是标准 Markdown 链接。
    fn output_item_done_contains_rendered_citation_markdown() {
        let event: ResponsesStreamEvent = serde_json::from_value(json!({
            "type": "response.output_item.done",
            "item": {
                "type": "message",
                "role": "assistant",
                "content": [{
                    "type": "output_text",
                    "text": "结论。\u{E200}cite\u{E202}turn7search0\u{E201}",
                    "annotations": [{
                        "type": "url_citation",
                        "url": "https://example.com/source"
                    }]
                }]
            }
        }))
        .expect("fixture should deserialize");

        let processed = ResponsesOutput::default()
            .finish_item(event.item.expect("fixture item"), None)
            .expect("event should process");

        assert_matches!(
            processed,
            Some(ResponseEvent::OutputItemDone(ResponseItem::Message { content, .. }))
                if content == vec![ContentItem::OutputText {
                    text: "结论。[[1]](<https://example.com/source>)".to_string()
                }]
        );
    }

    #[tokio::test]
    async fn error_when_missing_completed() {
        let item1 = json!({
            "type": "response.output_item.done",
            "item": {
                "type": "message",
                "role": "assistant",
                "content": [{"type": "output_text", "text": "Hello"}]
            }
        })
        .to_string();

        let sse1 = format!("event: response.output_item.done\ndata: {item1}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 2);

        assert_matches!(events[0], Ok(ResponseEvent::OutputItemDone(_)));

        match &events[1] {
            Err(ApiError::Stream(msg)) => {
                assert_eq!(msg, "stream closed before response.completed")
            }
            other => panic!("unexpected second event: {other:?}"),
        }
    }

    #[tokio::test]
    async fn parses_tool_search_call_items() {
        let events = run_sse(vec![
            json!({
                "type": "response.output_item.done",
                "item": {
                    "type": "tool_search_call",
                    "call_id": "search-1",
                    "execution": "client",
                    "arguments": {
                        "query": "calendar create",
                        "limit": 1
                    }
                }
            }),
            json!({
                "type": "response.completed",
                "response": { "id": "resp1" }
            }),
        ])
        .await;

        assert_eq!(events.len(), 2);
        assert_matches!(
            &events[0],
            ResponseEvent::OutputItemDone(ResponseItem::ToolSearchCall {
                call_id,
                execution,
                arguments,
                ..
            }) if call_id.as_deref() == Some("search-1")
                && execution == "client"
                && arguments == &json!({"query": "calendar create", "limit": 1})
        );
    }

    fn message(text: &str) -> Value {
        json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":text}]})
    }

    #[tokio::test]
    async fn empty_generation_fails_but_websocket_warmup_can_finish() {
        for output in [json!([]), json!([message("  ")])] {
            let frame = json!({"type":"response.completed","response":{"id":"r","output":output}});
            let body = format!("data: {frame}\n\n");
            let events = collect_events(&[body.as_bytes()]).await;
            assert_matches!(events.last(), Some(Err(ApiError::Stream(message))) if message.contains("没有返回"));
        }
        let (tx, mut rx) = mpsc::channel(1);
        let mut output = ResponsesOutput::new(true);
        let frame =
            serde_json::from_value(json!({"type":"response.completed","response":{"id":"warm"}}))
                .expect("warmup event");
        assert!(
            output
                .dispatch(frame, &tx)
                .await
                .expect("warmup completion")
        );
        assert_matches!(rx.recv().await, Some(Ok(ResponseEvent::Completed { .. })));
    }

    #[tokio::test]
    async fn completed_recovers_missing_items_without_repeating_calls() {
        let call = json!({"type":"function_call","call_id":"call1","name":"demo","arguments":"{}"});
        let mut repeated = call.clone();
        repeated["id"] = json!("fc1");
        let events = run_sse(vec![
            json!({"type":"response.output_item.done","item":call}),
            json!({"type":"response.completed","response":{"id":"r","output":[repeated,message("ok")]}}),
        ]).await;
        assert_matches!(&events[..], [
            ResponseEvent::OutputItemDone(ResponseItem::FunctionCall { .. }),
            ResponseEvent::OutputItemDone(ResponseItem::Message { content, .. }),
            ResponseEvent::Completed { .. }
        ] if content == &vec![ContentItem::OutputText { text: "ok".into() }]);
    }

    #[tokio::test]
    async fn refusal_streams_and_finishes_as_assistant_text() {
        let mut item = json!({"type":"message","role":"assistant","id":"m","content":[]});
        let added = json!({"type":"response.output_item.added","item":item});
        item["content"] = json!([{"type":"refusal","refusal":"拒答"}]);
        let events = run_sse(vec![
            added,
            json!({"type":"response.refusal.delta","item_id":"m","delta":"拒答"}),
            json!({"type":"response.refusal.done","item_id":"m","refusal":"拒答"}),
            json!({"type":"response.output_item.done","item":item}),
            json!({"type":"response.completed","response":{"id":"r","output":[item]}}),
        ])
        .await;
        assert_matches!(&events[..], [
            ResponseEvent::OutputItemAdded(_),
            ResponseEvent::OutputTextDelta { item_id, delta },
            ResponseEvent::OutputItemDone(ResponseItem::Message { content, .. }),
            ResponseEvent::Completed { .. }
        ] if item_id == "m" && delta == "拒答" && content == &vec![ContentItem::OutputText { text: "拒答".into() }]);
    }

    #[tokio::test]
    async fn invalid_events_cannot_be_overridden_by_completed() {
        for bad in [
            "{".to_string(),
            json!({"type":"response.output_text.delta","delta":"x"}).to_string(),
            json!({"type":"response.custom_tool_call_input.delta","delta":"x"}).to_string(),
            json!({"type":"response.output_item.done","item":{"type":"function_call"}}).to_string(),
            json!({"type":"response.output_item.added","item":{"type":"message"}}).to_string(),
        ] {
            let end =
                json!({"type":"response.completed","response":{"id":"r","output":[message("ok")]}});
            let body = format!("data: {bad}\n\ndata: {end}\n\n");
            let events = collect_events(&[body.as_bytes()]).await;
            assert_matches!(&events[..], [Err(ApiError::Stream(_))]);
        }
    }

    #[tokio::test]
    async fn failed_is_terminal_even_when_transport_remains_open() {
        let event = json!({"type":"response.failed","response":{"error":{"code":"context_length_exceeded","message":"too long"}}});
        let stream =
            stream::iter([Ok(Bytes::from(format!("data: {event}\n\n")))]).chain(stream::pending());
        let (tx, mut rx) = mpsc::channel(1);
        process_sse(Box::pin(stream), tx, Duration::from_millis(100), None).await;
        assert_matches!(rx.recv().await, Some(Err(ApiError::ContextWindowExceeded)));
    }

    #[tokio::test]
    async fn parses_tool_call_input_deltas() {
        let events = run_sse(vec![
            json!({
                "type": "response.custom_tool_call_input.delta",
                "item_id": "ctc_1",
                "call_id": "call_1",
                "delta": "*** Begin",
            }),
            json!({
                "type": "response.function_call_arguments.delta",
                "item_id": "fc_1",
                "delta": "{\"input\":\"",
            }),
            json!({
                "type": "response.completed",
                "response": { "id": "resp1", "output":[{"type":"custom_tool_call","name":"demo","call_id":"call_1","input":"*** Begin"}] }
            }),
        ])
        .await;

        assert_matches!(
            &events[0],
            ResponseEvent::ToolCallInputDelta {
                item_id,
                call_id: Some(call_id),
                delta,
            } if item_id == "ctc_1" && call_id == "call_1" && delta == "*** Begin"
        );
        assert_matches!(
            &events[1],
            ResponseEvent::OutputItemDone(ResponseItem::CustomToolCall { .. })
        );
        assert_matches!(&events[2], ResponseEvent::Completed { .. });
    }

    #[tokio::test]
    async fn emits_completed_without_stream_end() {
        let completed = json!({
            "type": "response.completed",
            "response": { "id": "resp1", "output":[message("hello")] }
        })
        .to_string();

        let sse1 = format!("event: response.completed\ndata: {completed}\n\n");
        let stream = stream::iter(vec![Ok(Bytes::from(sse1))]).chain(stream::pending());
        let stream: ByteStream = Box::pin(stream);

        let (tx, mut rx) = mpsc::channel::<Result<ResponseEvent, ApiError>>(8);
        tokio::spawn(process_sse(
            stream,
            tx,
            idle_timeout(),
            /*telemetry*/ None,
        ));

        let events = tokio::time::timeout(Duration::from_millis(1000), async {
            let mut events = Vec::new();
            while let Some(ev) = rx.recv().await {
                events.push(ev);
            }
            events
        })
        .await
        .expect("timed out collecting events");

        assert_eq!(events.len(), 2);
        assert_matches!(&events[0], Ok(ResponseEvent::OutputItemDone(_)));
        match &events[1] {
            Ok(ResponseEvent::Completed {
                response_id,
                token_usage,
                end_turn,
            }) => {
                assert_eq!(response_id, "resp1");
                assert!(token_usage.is_none());
                assert!(end_turn.is_none());
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[tokio::test]
    async fn error_when_error_event() {
        let raw_error = r#"{"type":"response.failed","sequence_number":3,"response":{"id":"resp_689bcf18d7f08194bf3440ba62fe05d803fee0cdac429894","object":"response","created_at":1755041560,"status":"failed","background":false,"error":{"code":"rate_limit_exceeded","message":"Rate limit reached for gpt-5.1 in organization org-AAA on tokens per min (TPM): Limit 30000, Used 22999, Requested 12528. Please try again in 11.054s. Visit https://platform.openai.com/account/rate-limits to learn more."}, "usage":null,"user":null,"metadata":{}}}"#;

        let sse1 = format!("event: response.failed\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        match &events[0] {
            Err(ApiError::Retryable { message, delay }) => {
                assert_eq!(
                    message,
                    "Rate limit reached for gpt-5.1 in organization org-AAA on tokens per min (TPM): Limit 30000, Used 22999, Requested 12528. Please try again in 11.054s. Visit https://platform.openai.com/account/rate-limits to learn more."
                );
                assert_eq!(*delay, Some(Duration::from_secs_f64(11.054)));
            }
            other => panic!("unexpected second event: {other:?}"),
        }
    }

    #[tokio::test]
    async fn context_window_error_is_fatal() {
        let raw_error = r#"{"type":"response.failed","sequence_number":3,"response":{"id":"resp_5c66275b97b9baef1ed95550adb3b7ec13b17aafd1d2f11b","object":"response","created_at":1759510079,"status":"failed","background":false,"error":{"code":"context_length_exceeded","message":"Your input exceeds the context window of this model. Please adjust your input and try again."},"usage":null,"user":null,"metadata":{}}}"#;

        let sse1 = format!("event: response.failed\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        assert_matches!(events[0], Err(ApiError::ContextWindowExceeded));
    }

    #[tokio::test]
    async fn top_level_error_event_context_too_large_is_fatal() {
        let raw_error = r#"{"type":"error","code":"context_too_large","message":"Your input exceeds the context window of this model. Please adjust your input and try again.","sequence_number":0}"#;

        let sse1 = format!("event: error\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        assert_matches!(events[0], Err(ApiError::ContextWindowExceeded));
    }

    #[tokio::test]
    async fn quota_exceeded_error_is_fatal() {
        let raw_error = r#"{"type":"response.failed","sequence_number":3,"response":{"id":"resp_fatal_quota","object":"response","created_at":1759771626,"status":"failed","background":false,"error":{"code":"insufficient_quota","message":"You exceeded your current quota, please check your plan and billing details. For more information on this error, read the docs: https://platform.openai.com/docs/guides/error-codes/api-errors."},"incomplete_details":null}}"#;

        let sse1 = format!("event: response.failed\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        assert_matches!(events[0], Err(ApiError::QuotaExceeded));
    }

    #[tokio::test]
    async fn cyber_policy_error_is_fatal() {
        let raw_error = r#"{"type":"response.failed","sequence_number":3,"response":{"id":"resp_fatal_cyber","object":"response","created_at":1759771626,"status":"failed","background":false,"error":{"code":"cyber_policy","message":"This request was flagged for cyber policy."},"incomplete_details":null}}"#;

        let sse1 = format!("event: response.failed\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        match &events[0] {
            Err(ApiError::CyberPolicy { message }) => {
                assert_eq!(message, "This request was flagged for cyber policy.");
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[tokio::test]
    async fn invalid_prompt_without_type_is_invalid_request() {
        let raw_error = r#"{"type":"response.failed","sequence_number":3,"response":{"id":"resp_invalid_prompt_no_type","object":"response","created_at":1759771628,"status":"failed","background":false,"error":{"code":"invalid_prompt","message":"Invalid prompt: we've limited access to this content for safety reasons."},"incomplete_details":null}}"#;

        let sse1 = format!("event: response.failed\ndata: {raw_error}\n\n");

        let events = collect_events(&[sse1.as_bytes()]).await;

        assert_eq!(events.len(), 1);

        match &events[0] {
            Err(ApiError::InvalidRequest { message }) => {
                assert_eq!(
                    message,
                    "Invalid prompt: we've limited access to this content for safety reasons."
                );
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[tokio::test]
    async fn table_driven_event_kinds() {
        struct TestCase {
            name: &'static str,
            event: serde_json::Value,
            expect_first: fn(&ResponseEvent) -> bool,
            expected_len: usize,
        }

        fn is_created(ev: &ResponseEvent) -> bool {
            matches!(ev, ResponseEvent::Created)
        }
        fn is_output(ev: &ResponseEvent) -> bool {
            matches!(ev, ResponseEvent::OutputItemDone(_))
        }
        let completed = json!({
            "type": "response.completed",
            "response": {
                "id": "c",
                "usage": {
                    "input_tokens": 0,
                    "input_tokens_details": null,
                    "output_tokens": 0,
                    "output_tokens_details": null,
                    "total_tokens": 0
                },
                "output": []
            }
        });

        let cases = vec![
            TestCase {
                name: "created",
                event: json!({"type": "response.created", "response": {}}),
                expect_first: is_created,
                expected_len: 3,
            },
            TestCase {
                name: "output_item.done",
                event: json!({
                    "type": "response.output_item.done",
                    "item": {
                        "type": "message",
                        "role": "assistant",
                        "content": [
                            {"type": "output_text", "text": "hi"}
                        ]
                    }
                }),
                expect_first: is_output,
                expected_len: 2,
            },
            TestCase {
                name: "unknown",
                event: json!({"type": "response.new_tool_event"}),
                expect_first: is_output,
                expected_len: 2,
            },
        ];

        for case in cases {
            let mut evs = vec![case.event];
            if case.name != "output_item.done" {
                evs.push(json!({"type":"response.output_item.done","item":message("hi")}));
            }
            evs.push(completed.clone());

            let out = run_sse(evs).await;
            assert_eq!(out.len(), case.expected_len, "case {}", case.name);
            assert!(
                (case.expect_first)(&out[0]),
                "first event mismatch in case {}",
                case.name
            );
        }
    }

    #[tokio::test]
    async fn spawn_response_stream_emits_header_events() {
        let mut headers = HeaderMap::new();
        headers.insert(REQUEST_ID_HEADER, HeaderValue::from_static("req-1"));
        headers.insert(
            OPENAI_MODEL_HEADER,
            HeaderValue::from_static(CYBER_RESTRICTED_MODEL_FOR_TESTS),
        );
        let bytes = stream::iter(Vec::<Result<Bytes, TransportError>>::new());
        let stream_response = StreamResponse {
            status: StatusCode::OK,
            headers,
            bytes: Box::pin(bytes),
        };

        let mut stream = spawn_response_stream(
            stream_response,
            idle_timeout(),
            /*telemetry*/ None,
            /*turn_state*/ None,
        );
        assert_eq!(stream.upstream_request_id.as_deref(), Some("req-1"));
        let event = stream
            .rx_event
            .recv()
            .await
            .expect("expected server model event")
            .expect("expected ok event");
        match event {
            ResponseEvent::ServerModel(model) => {
                assert_eq!(model, CYBER_RESTRICTED_MODEL_FOR_TESTS);
            }
            other => panic!("expected server model event, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn spawn_response_stream_ignores_model_verification_header() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "openai-verification-recommendation",
            HeaderValue::from_static(TRUSTED_ACCESS_FOR_CYBER_VERIFICATION),
        );
        let completed = json!({
            "type": "response.completed",
            "response": { "id": "resp-1", "output":[message("ok")] }
        });
        let sse = format!("event: response.completed\ndata: {completed}\n\n");
        let bytes = stream::iter(vec![Ok(Bytes::from(sse))]);
        let stream_response = StreamResponse {
            status: StatusCode::OK,
            headers,
            bytes: Box::pin(bytes),
        };

        let mut stream = spawn_response_stream(
            stream_response,
            idle_timeout(),
            /*telemetry*/ None,
            /*turn_state*/ None,
        );
        let mut events = Vec::new();
        while let Some(event) = stream.rx_event.recv().await {
            events.push(event.expect("expected ok event"));
        }

        assert!(
            !events
                .iter()
                .any(|event| matches!(event, ResponseEvent::ModelVerifications(_)))
        );
    }

    #[tokio::test]
    async fn process_sse_ignores_response_model_field_in_payload() {
        let events = run_sse(vec![
            json!({
                "type": "response.created",
                "response": {
                    "id": "resp-1",
                    "model": CYBER_RESTRICTED_MODEL_FOR_TESTS
                }
            }),
            json!({
                "type": "response.completed",
                "response": {
                    "output":[message("ok")],
                    "id": "resp-1",
                    "model": CYBER_RESTRICTED_MODEL_FOR_TESTS
                }
            }),
        ])
        .await;

        assert_eq!(events.len(), 3);
        assert_matches!(&events[0], ResponseEvent::Created);
        assert_matches!(
            &events[2],
            ResponseEvent::Completed {
                response_id,
                token_usage: None,
                end_turn: None,
            } if response_id == "resp-1"
        );
    }

    #[tokio::test]
    async fn process_sse_emits_server_model_from_response_headers_payload() {
        let events = run_sse(vec![
            json!({
                "type": "response.created",
                "response": {
                    "id": "resp-1",
                    "headers": {
                        "OpenAI-Model": CYBER_RESTRICTED_MODEL_FOR_TESTS
                    }
                }
            }),
            json!({
                "type": "response.completed",
                "response": {
                    "output":[message("ok")],
                    "id": "resp-1"
                }
            }),
        ])
        .await;

        assert_eq!(events.len(), 4);
        assert_matches!(
            &events[0],
            ResponseEvent::ServerModel(model) if model == CYBER_RESTRICTED_MODEL_FOR_TESTS
        );
        assert_matches!(&events[1], ResponseEvent::Created);
        assert_matches!(
            &events[3],
            ResponseEvent::Completed {
                response_id,
                token_usage: None,
                end_turn: None,
            } if response_id == "resp-1"
        );
    }

    #[tokio::test]
    async fn process_sse_emits_model_verification_field() {
        let events = run_sse(vec![
            json!({
                "type": "response.metadata",
                "sequence_number": 1,
                "response_id": "resp-1",
                "metadata": {
                    "openai_verification_recommendation": [TRUSTED_ACCESS_FOR_CYBER_VERIFICATION]
                }
            }),
            json!({
                "type": "response.completed",
                "response": {
                    "output":[message("ok")],
                    "id": "resp-1"
                }
            }),
        ])
        .await;

        assert_matches!(
            &events[0],
            ResponseEvent::ModelVerifications(verifications)
                if verifications == &vec![ModelVerification::TrustedAccessForCyber]
        );
        assert_matches!(
            &events[2],
            ResponseEvent::Completed {
                response_id,
                token_usage: None,
                end_turn: None,
            } if response_id == "resp-1"
        );
    }

    #[tokio::test]
    async fn process_sse_emits_turn_moderation_metadata_field() {
        let events = run_sse(vec![
            json!({
                "type": "response.metadata",
                "metadata": {
                    "openai_chatgpt_moderation_metadata": {
                        "presentation": "inline"
                    }
                }
            }),
            json!({
                "type": "response.completed",
                "response": {
                    "output":[message("ok")],
                    "id": "resp-1"
                }
            }),
        ])
        .await;

        assert_matches!(
            &events[0],
            ResponseEvent::TurnModerationMetadata(result)
                if result.metadata == json!({"presentation": "inline"})
        );
        assert_matches!(
            &events[2],
            ResponseEvent::Completed {
                response_id,
                token_usage: None,
                end_turn: None,
            } if response_id == "resp-1"
        );
    }

    #[test]
    fn responses_stream_event_response_model_reads_top_level_headers() {
        let ev: ResponsesStreamEvent = serde_json::from_value(json!({
            "type": "response.metadata",
            "headers": {
                "openai-model": CYBER_RESTRICTED_MODEL_FOR_TESTS,
            }
        }))
        .expect("expected event to deserialize");

        assert_eq!(
            ev.response_model().as_deref(),
            Some(CYBER_RESTRICTED_MODEL_FOR_TESTS)
        );
    }

    #[test]
    fn responses_stream_event_response_model_prefers_response_headers() {
        let ev: ResponsesStreamEvent = serde_json::from_value(json!({
            "type": "response.created",
            "headers": {
                "openai-model": "top-level-model"
            },
            "response": {
                "id": "resp-1",
                "headers": {
                    "openai-model": CYBER_RESTRICTED_MODEL_FOR_TESTS
                }
            }
        }))
        .expect("expected event to deserialize");

        assert_eq!(
            ev.response_model().as_deref(),
            Some(CYBER_RESTRICTED_MODEL_FOR_TESTS)
        );
    }

    #[test]
    fn responses_stream_event_model_verification_reads_metadata_field() {
        let event = json!({
            "type": "response.metadata",
            "sequence_number": 1,
            "response_id": "resp-1",
            "metadata": {
                "openai_verification_recommendation": [TRUSTED_ACCESS_FOR_CYBER_VERIFICATION]
            }
        });
        let event: ResponsesStreamEvent =
            serde_json::from_value(event).expect("expected event to deserialize");

        assert_eq!(
            event.model_verifications(),
            Some(vec![ModelVerification::TrustedAccessForCyber])
        );
    }

    #[test]
    fn test_try_parse_retry_after() {
        let err = Error {
            r#type: None,
            message: Some("Rate limit reached for gpt-5.1 in organization org- on tokens per min (TPM): Limit 1, Used 1, Requested 19304. Please try again in 28ms. Visit https://platform.openai.com/account/rate-limits to learn more.".to_string()),
            code: Some("rate_limit_exceeded".to_string()),
            plan_type: None,
            resets_at: None,
        };

        let delay = try_parse_retry_after(&err);
        assert_eq!(delay, Some(Duration::from_millis(28)));
    }

    #[test]
    fn test_try_parse_retry_after_azure() {
        let err = Error {
            r#type: None,
            message: Some("Rate limit exceeded. Try again in 35 seconds.".to_string()),
            code: Some("rate_limit_exceeded".to_string()),
            plan_type: None,
            resets_at: None,
        };
        let delay = try_parse_retry_after(&err);
        assert_eq!(delay, Some(Duration::from_secs(35)));
    }

    const CYBER_RESTRICTED_MODEL_FOR_TESTS: &str = "gpt-5.3-codex";
}
