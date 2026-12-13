//! Gemini 自有 Google Search 检索适配：Responses 协议优先走独立 `web_search` 请求，
//! Google 官方及非 Responses 端点走原生 `v1beta` `googleSearch` 并统一归一引用。

use std::collections::HashMap;
use std::sync::LazyLock;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

use futures::future::join_all;
use http::HeaderMap;
use http::HeaderValue;
use http::StatusCode;
use serde::Deserialize;
use serde_json::Value;
use url::Url;
use wai_api::AuthProvider;
use wai_api::Provider;
use wai_login::default_client::build_reqwest_client;
use wai_login::default_client::build_reqwest_client_without_redirects;
use wai_model_provider::SharedModelProvider;
use wai_model_provider_info::WireApi;
use wai_tools::WEB_SEARCH_TOOL_NAME;

use crate::backend::SearchHit;

const SEARCH_HEADERS_TIMEOUT: Duration = Duration::from_secs(60);
const SEARCH_CHUNK_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const GOOGLE_SEARCH_TIMEOUT: Duration = Duration::from_secs(60);
const SEARCH_MAX_BODY_BYTES: usize = 2 * 1024 * 1024;
const REDIRECT_RESOLVE_TIMEOUT: Duration = Duration::from_secs(3);
const RESOLVED_MODEL_CACHE_TTL: Duration = Duration::from_secs(20 * 60);
const RESOLVED_MODEL_CACHE_CAPACITY: usize = 128;
const GROUNDING_REDIRECT_MARKER: &str = "grounding-api-redirect/";
const THINKING_EFFORT_SUFFIXES: [&str; 6] = [
    "-xhigh", "-minimal", "-medium", "-high", "-low", "-max",
];
const FALLBACK_SEARCH_MODELS: [&str; 2] = ["gemini-3.5-flash-lite", "gemini-3.1-flash-lite"];
const GEMINI_SEARCH_SYSTEM_PROMPT: &str = "\
Use Google Search to answer the user's query with accurate, up-to-date facts. \
Respond concisely in the language of the query and rely strictly on search findings.";
pub(crate) const GOOGLE_PROVIDER_ID: &str = "google";

#[derive(Debug)]
pub(crate) struct GeminiSearchOutcome {
    pub(crate) summary: Option<String>,
    pub(crate) queries: Vec<String>,
    pub(crate) hits: Vec<SearchHit>,
}

struct RawHttpOutcome {
    status: StatusCode,
    body: String,
}

pub(crate) fn is_gemini_model(model: &str) -> bool {
    model.to_ascii_lowercase().contains("gemini")
}

pub(crate) async fn search_with_gemini(
    provider: &SharedModelProvider,
    model: &str,
    query: &str,
    count: usize,
) -> Result<GeminiSearchOutcome, String> {
    let api_provider = provider
        .api_provider()
        .await
        .map_err(|err| format!("解析 provider 失败 {err}"))?;
    let auth = provider
        .api_auth()
        .await
        .map_err(|err| format!("解析鉴权失败 {err}"))?;

    let max_hits = count.clamp(1, 20);
    let parsed = if prefers_responses_search(provider.info().wire_api, &api_provider.base_url) {
        search_via_responses(&api_provider, auth.as_ref(), model, query, max_hits).await?
    } else {
        search_via_v1beta(&api_provider, auth.as_ref(), model, query, max_hits).await?
    };

    finalize_search_outcome(parsed).await
}

/// 不依赖对话 `SharedModelProvider` 的直连 Gemini Search grounding 入口（非流式，60s 超时）。
pub(crate) async fn search_with_gemini_api_key(
    endpoint: &str,
    api_key: &str,
    model: &str,
    query: &str,
    count: usize,
) -> Result<GeminiSearchOutcome, String> {
    let trimmed_key = api_key.trim();
    if trimmed_key.is_empty() {
        return Err("Google API Key 未配置".to_string());
    }
    let url = gemini_generate_content_url(endpoint, model, trimmed_key)?;
    let body = build_google_search_body(query);
    let client = build_reqwest_client();
    let max_hits = count.clamp(1, 20);

    let outcome = tokio::time::timeout(GOOGLE_SEARCH_TIMEOUT, async {
        let mut response = client
            .post(&url)
            .header(http::header::ACCEPT, "application/json")
            .json(&body)
            .timeout(GOOGLE_SEARCH_TIMEOUT)
            .send()
            .await
            .map_err(|err| {
                if err.is_timeout() {
                    format!("请求超时（>{}s）", GOOGLE_SEARCH_TIMEOUT.as_secs())
                } else {
                    format!(
                        "请求失败 {}",
                        redact_secret(&err.without_url().to_string(), trimmed_key)
                    )
                }
            })?;
        let status = response.status();
        let mut buf = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|err| {
            format!(
                "HTTP {status} 读取响应失败 {}",
                redact_secret(&err.without_url().to_string(), trimmed_key)
            )
        })? {
            if buf.len() + chunk.len() > SEARCH_MAX_BODY_BYTES {
                return Err("Google 搜索响应超出大小上限".to_string());
            }
            buf.extend_from_slice(&chunk);
        }
        Ok(RawHttpOutcome {
            status,
            body: String::from_utf8_lossy(&buf).into_owned(),
        })
    })
    .await
    .map_err(|_| format!("请求超时（>{}s）", GOOGLE_SEARCH_TIMEOUT.as_secs()))??;

    if !outcome.status.is_success() {
        return Err(format_google_http_error(
            outcome.status,
            &outcome.body,
            trimmed_key,
        ));
    }

    let parsed = parse_gemini_search_body_with_source(&outcome.body, max_hits, GOOGLE_PROVIDER_ID)?;
    finalize_search_outcome(parsed).await
}

fn format_google_http_error(status: StatusCode, body: &str, api_key: &str) -> String {
    match status {
        StatusCode::TOO_MANY_REQUESTS => {
            "Google 搜索今日 1500 次额度已用尽（单项目上限 1,500 次/天，HTTP 429）".to_string()
        }
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
            let detail = redact_secret(&extract_error_detail(body), api_key);
            if detail.is_empty() {
                format!("Google API Key 无效或无权限（HTTP {}）", status.as_u16())
            } else {
                format!(
                    "Google API Key 无效或无权限（HTTP {}：{}）",
                    status.as_u16(),
                    detail
                )
            }
        }
        _ => {
            let detail = redact_secret(&extract_error_detail(body), api_key);
            format!("HTTP {status} {detail}")
        }
    }
}

fn redact_secret(text: &str, secret: &str) -> String {
    let trimmed = secret.trim();
    if trimmed.is_empty() {
        return text.to_string();
    }
    text.replace(trimmed, "[REDACTED]")
}

// Google 官方域名与显式 v1beta/v1alpha 入口不提供 /responses，固定走原生 v1beta。
fn prefers_responses_search(wire_api: WireApi, base_url: &str) -> bool {
    if wire_api != WireApi::Responses {
        return false;
    }
    let Ok(parsed) = Url::parse(base_url.trim()) else {
        return false;
    };
    if let Some(host) = parsed.host_str() {
        let lower_host = host.to_ascii_lowercase();
        if lower_host == "googleapis.com" || lower_host.ends_with(".googleapis.com") {
            return false;
        }
    }
    let path = parsed.path().trim_end_matches('/');
    !path.ends_with("/v1beta")
        && !path.ends_with("/v1alpha")
        && !path.ends_with("/publishers/google")
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct SearchModelCacheKey {
    base_url: String,
    requested_model: String,
}

#[derive(Clone, Debug)]
struct CachedSearchModel {
    candidate_model: String,
    cached_at: Instant,
}

static RESOLVED_SEARCH_MODELS: LazyLock<Mutex<HashMap<SearchModelCacheKey, CachedSearchModel>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

// 保留 [剥后缀名, 原模型名] 保障官方直连默认用当前模型，末尾追加轻量搜索白名单模型兜底。
fn candidate_search_models(model: &str) -> Vec<String> {
    let trimmed = model.trim();
    let mut candidates = Vec::with_capacity(2 + FALLBACK_SEARCH_MODELS.len());
    if let Some(stripped) = strip_thinking_effort_suffix(trimmed) {
        push_unique_model(&mut candidates, stripped);
    }
    if !trimmed.is_empty() {
        push_unique_model(&mut candidates, trimmed);
    }
    for fallback in FALLBACK_SEARCH_MODELS {
        push_unique_model(&mut candidates, fallback);
    }
    candidates
}

fn push_unique_model(list: &mut Vec<String>, candidate: &str) {
    let candidate = candidate.trim();
    if !candidate.is_empty()
        && !list
            .iter()
            .any(|existing| existing.eq_ignore_ascii_case(candidate))
    {
        list.push(candidate.to_string());
    }
}

fn make_cache_key(base_url: &str, requested_model: &str) -> SearchModelCacheKey {
    SearchModelCacheKey {
        base_url: base_url.trim().trim_end_matches('/').to_ascii_lowercase(),
        requested_model: requested_model.trim().to_string(),
    }
}

fn get_cached_search_model_at(key: &SearchModelCacheKey, now: Instant) -> Option<String> {
    let mut cache = RESOLVED_SEARCH_MODELS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let entry = cache.get(key)?;
    if now.saturating_duration_since(entry.cached_at) <= RESOLVED_MODEL_CACHE_TTL {
        Some(entry.candidate_model.clone())
    } else {
        cache.remove(key);
        None
    }
}

fn put_cached_search_model_at(key: SearchModelCacheKey, candidate_model: &str, now: Instant) {
    let mut cache = RESOLVED_SEARCH_MODELS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    cache.retain(|_, v| now.saturating_duration_since(v.cached_at) <= RESOLVED_MODEL_CACHE_TTL);
    if cache.len() >= RESOLVED_MODEL_CACHE_CAPACITY
        && !cache.contains_key(&key)
        && let Some(oldest_key) = cache
            .iter()
            .min_by_key(|(_, v)| v.cached_at)
            .map(|(k, _)| k.clone())
    {
        cache.remove(&oldest_key);
    }
    cache.insert(
        key,
        CachedSearchModel {
            candidate_model: candidate_model.to_string(),
            cached_at: now,
        },
    );
}

fn invalidate_cached_search_model(key: &SearchModelCacheKey) {
    let mut cache = RESOLVED_SEARCH_MODELS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    cache.remove(key);
}

// 命中缓存时把上次跑通的候选置顶；若该候选后续失效则清除缓存并顺延走完其余候选链。
fn planned_search_models(cache_key: &SearchModelCacheKey, model: &str) -> (Vec<String>, bool) {
    let base_candidates = candidate_search_models(model);
    let Some(cached) = get_cached_search_model_at(cache_key, Instant::now()) else {
        return (base_candidates, false);
    };
    let mut plan = Vec::with_capacity(base_candidates.len() + 1);
    push_unique_model(&mut plan, &cached);
    for candidate in base_candidates {
        push_unique_model(&mut plan, &candidate);
    }
    (plan, true)
}

fn strip_thinking_effort_suffix(model: &str) -> Option<&str> {
    let lower = model.to_ascii_lowercase();
    for suffix in THINKING_EFFORT_SUFFIXES {
        if lower.ends_with(suffix) {
            let base = &model[..model.len() - suffix.len()];
            if !base.is_empty() && is_gemini_model(base) {
                return Some(base);
            }
        }
    }
    None
}

// 401/403/429 等鉴权或限流错误快速失败，仅对模型未知、不兼容或单模型上游错误继续尝试后续候选。
fn should_try_next_candidate_status(status: StatusCode) -> bool {
    matches!(
        status,
        StatusCode::BAD_REQUEST
            | StatusCode::NOT_FOUND
            | StatusCode::UNPROCESSABLE_ENTITY
            | StatusCode::INTERNAL_SERVER_ERROR
            | StatusCode::BAD_GATEWAY
            | StatusCode::SERVICE_UNAVAILABLE
    )
}

async fn finalize_search_outcome(parsed: GeminiSearchOutcome) -> Result<GeminiSearchOutcome, String> {
    if parsed.hits.is_empty() {
        return Ok(parsed);
    }
    let redirect_client = build_reqwest_client_without_redirects();
    let resolved_urls = join_all(
        parsed
            .hits
            .iter()
            .map(|hit| resolve_grounding_redirect_url(&redirect_client, &hit.url)),
    )
    .await;

    let hits = parsed
        .hits
        .into_iter()
        .zip(resolved_urls)
        .map(|(mut hit, resolved_url)| {
            if hit.title.is_empty() {
                hit.title = host_or_url(&resolved_url);
            }
            hit.url = resolved_url;
            hit
        })
        .collect();

    Ok(GeminiSearchOutcome {
        summary: parsed.summary,
        queries: parsed.queries,
        hits,
    })
}

async fn send_and_read_stream(
    client: &reqwest::Client,
    url: &str,
    headers: HeaderMap,
    body: &Value,
) -> Result<RawHttpOutcome, String> {
    let mut response = tokio::time::timeout(
        SEARCH_HEADERS_TIMEOUT,
        client.post(url).headers(headers).json(body).send(),
    )
    .await
    .map_err(|_| format!("等待上游响应头超时（>{}s）", SEARCH_HEADERS_TIMEOUT.as_secs()))?
    .map_err(|err| format!("请求失败 {err}"))?;

    let status = response.status();
    let mut buf = Vec::new();
    loop {
        let next_chunk = tokio::time::timeout(SEARCH_CHUNK_IDLE_TIMEOUT, response.chunk())
            .await
            .map_err(|_| {
                format!(
                    "HTTP {status} 读取流式分块空闲超时（>{}s）",
                    SEARCH_CHUNK_IDLE_TIMEOUT.as_secs()
                )
            })?
            .map_err(|err| format!("HTTP {status} 读取响应失败 {err}"))?;
        let Some(chunk) = next_chunk else {
            break;
        };
        if buf.len() + chunk.len() > SEARCH_MAX_BODY_BYTES {
            return Err("上游搜索响应超出大小上限".to_string());
        }
        buf.extend_from_slice(&chunk);
    }

    let text = String::from_utf8_lossy(&buf).into_owned();
    Ok(RawHttpOutcome { status, body: text })
}

async fn search_via_responses(
    api_provider: &Provider,
    auth: &dyn AuthProvider,
    model: &str,
    query: &str,
    max_hits: usize,
) -> Result<GeminiSearchOutcome, String> {
    let url = api_provider.url_for_path("responses");
    let headers = responses_request_headers(&api_provider.headers, auth);
    let client = build_reqwest_client();
    let cache_key = make_cache_key(&api_provider.base_url, model);
    let (candidates, first_is_cached) = planned_search_models(&cache_key, model);

    let mut last_error = String::new();
    for (idx, candidate_model) in candidates.iter().enumerate() {
        let is_cached_attempt = idx == 0 && first_is_cached;
        let body = build_responses_search_body(candidate_model, query);
        let outcome = match send_and_read_stream(&client, &url, headers.clone(), &body).await {
            Ok(outcome) => outcome,
            Err(err) => {
                if is_cached_attempt {
                    invalidate_cached_search_model(&cache_key);
                }
                return Err(err);
            }
        };
        if outcome.status.is_success() {
            match parse_responses_search_body(&outcome.body, max_hits) {
                Ok(parsed) => {
                    put_cached_search_model_at(cache_key, candidate_model, Instant::now());
                    return Ok(parsed);
                }
                Err(err) => {
                    if is_cached_attempt {
                        invalidate_cached_search_model(&cache_key);
                    }
                    last_error = err;
                    if idx + 1 < candidates.len() {
                        continue;
                    }
                    return Err(last_error);
                }
            }
        }
        if is_cached_attempt {
            invalidate_cached_search_model(&cache_key);
        }
        last_error = format!(
            "HTTP {} {}",
            outcome.status,
            extract_error_detail(&outcome.body)
        );
        if idx + 1 < candidates.len() && should_try_next_candidate_status(outcome.status) {
            continue;
        }
        return Err(last_error);
    }
    Err(last_error)
}

async fn search_via_v1beta(
    api_provider: &Provider,
    auth: &dyn AuthProvider,
    model: &str,
    query: &str,
    max_hits: usize,
) -> Result<GeminiSearchOutcome, String> {
    let headers = gemini_request_headers(&api_provider.headers, auth);
    let body = build_v1beta_search_body(query);
    let client = build_reqwest_client();
    let cache_key = make_cache_key(&api_provider.base_url, model);
    let (candidates, first_is_cached) = planned_search_models(&cache_key, model);

    let mut last_error = String::new();
    let mut targets: Vec<(String, String)> = Vec::with_capacity(candidates.len());
    for (idx, candidate_model) in candidates.into_iter().enumerate() {
        match gemini_stream_url(
            &api_provider.base_url,
            &candidate_model,
            api_provider.query_params.as_ref(),
        ) {
            Ok(url) => {
                if !targets.iter().any(|(_, existing_url)| existing_url == &url) {
                    targets.push((candidate_model, url));
                }
            }
            Err(err) => {
                if idx == 0 && first_is_cached {
                    invalidate_cached_search_model(&cache_key);
                }
                last_error = err;
            }
        }
    }
    if targets.is_empty() {
        return Err(last_error);
    }

    for (idx, (candidate_model, url)) in targets.iter().enumerate() {
        let is_cached_attempt = idx == 0 && first_is_cached;
        let outcome = match send_and_read_stream(&client, url, headers.clone(), &body).await {
            Ok(outcome) => outcome,
            Err(err) => {
                if is_cached_attempt {
                    invalidate_cached_search_model(&cache_key);
                }
                return Err(err);
            }
        };
        if outcome.status.is_success() {
            match parse_gemini_search_body(&outcome.body, max_hits) {
                Ok(parsed) => {
                    put_cached_search_model_at(cache_key, candidate_model, Instant::now());
                    return Ok(parsed);
                }
                Err(err) => {
                    if is_cached_attempt {
                        invalidate_cached_search_model(&cache_key);
                    }
                    last_error = err;
                    if idx + 1 < targets.len() {
                        continue;
                    }
                    return Err(last_error);
                }
            }
        }
        if is_cached_attempt {
            invalidate_cached_search_model(&cache_key);
        }
        last_error = format!(
            "HTTP {} {}",
            outcome.status,
            extract_error_detail(&outcome.body)
        );
        if idx + 1 < targets.len() && should_try_next_candidate_status(outcome.status) {
            continue;
        }
        return Err(last_error);
    }
    Err(last_error)
}

fn responses_request_headers(provider_headers: &HeaderMap, auth: &dyn AuthProvider) -> HeaderMap {
    let mut headers = provider_headers.clone();
    auth.add_auth_headers(&mut headers);
    headers.insert(
        http::header::ACCEPT,
        HeaderValue::from_static("text/event-stream"),
    );
    headers
}

// 仅挂 web_search 而不混带自定义函数工具，才能触发 Responses 网关的专用原生检索信封。
fn build_responses_search_body(model: &str, query: &str) -> Value {
    serde_json::json!({
        "model": model,
        "instructions": GEMINI_SEARCH_SYSTEM_PROMPT,
        "input": [{
            "type": "message",
            "role": "user",
            "content": [{
                "type": "input_text",
                "text": query
            }]
        }],
        "tools": [{ "type": "web_search" }],
        "reasoning": { "effort": "low" },
        "stream": true
    })
}

fn normalize_v1beta_base_path(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    let without_openai = trimmed.strip_suffix("/openai").unwrap_or(trimmed);
    if let Some(prefix) = without_openai.strip_suffix("/v1") {
        format!("{prefix}/v1beta")
    } else if without_openai.ends_with("/v1beta")
        || without_openai.ends_with("/v1alpha")
        || without_openai.ends_with("/publishers/google")
    {
        without_openai.to_string()
    } else {
        format!("{without_openai}/v1beta")
    }
}

/// 构造 Gemini 非流式 `v1beta/models/{model}:generateContent?key=<key>` 请求地址。
pub(crate) fn gemini_generate_content_url(
    endpoint: &str,
    model: &str,
    api_key: &str,
) -> Result<String, String> {
    let clean_model = normalize_gemini_model_id(model)?;
    let mut url =
        Url::parse(endpoint.trim()).map_err(|err| format!("无效的 endpoint `{endpoint}`: {err}"))?;
    let versioned_base = normalize_v1beta_base_path(url.path());
    url.set_path(&format!(
        "{versioned_base}/models/{clean_model}:generateContent"
    ));
    url.query_pairs_mut().append_pair("key", api_key.trim());
    Ok(url.to_string())
}

/// 将对话端点的 `base_url` 归一到 Gemini 原生 `v1beta` 流式生成入口。
fn gemini_stream_url(
    base_url: &str,
    model: &str,
    query_params: Option<&HashMap<String, String>>,
) -> Result<String, String> {
    let clean_model = normalize_gemini_model_id(model)?;
    let mut url =
        Url::parse(base_url.trim()).map_err(|err| format!("无效的 base_url `{base_url}`: {err}"))?;

    let versioned_base = normalize_v1beta_base_path(url.path());

    url.set_path(&format!(
        "{versioned_base}/models/{clean_model}:streamGenerateContent"
    ));
    {
        let mut pairs = url.query_pairs_mut();
        pairs.append_pair("alt", "sse");
        if let Some(params) = query_params {
            let mut sorted: Vec<_> = params.iter().collect();
            sorted.sort_by_key(|(key, _)| *key);
            for (key, value) in sorted {
                pairs.append_pair(key, value);
            }
        }
    }
    Ok(url.to_string())
}

fn normalize_gemini_model_id(model: &str) -> Result<String, String> {
    let trimmed = model.trim();
    let stripped = trimmed
        .strip_prefix("models/")
        .or_else(|| trimmed.strip_prefix("google/"))
        .unwrap_or(trimmed);
    if stripped.is_empty() || stripped.contains(['/', '?', '#']) {
        return Err(format!("无效的 Gemini 模型名 `{model}`"));
    }
    Ok(stripped.to_string())
}

// Google 官方与透明反代对 API Key 要求走 x-goog-api-key，带 Bearer 非 OAuth 令牌会 401。
fn gemini_request_headers(provider_headers: &HeaderMap, auth: &dyn AuthProvider) -> HeaderMap {
    let mut headers = provider_headers.clone();
    let mut auth_headers = HeaderMap::new();
    auth.add_auth_headers(&mut auth_headers);
    for (name, value) in &auth_headers {
        if name == http::header::AUTHORIZATION {
            let token = value
                .to_str()
                .ok()
                .map(|raw| raw.strip_prefix("Bearer ").unwrap_or(raw).trim());
            if let Some(token) = token
                && !token.is_empty()
            {
                if token.starts_with("ya29.") {
                    headers.insert(http::header::AUTHORIZATION, value.clone());
                } else if let Ok(header_value) = HeaderValue::from_str(token) {
                    headers.remove(http::header::AUTHORIZATION);
                    headers.insert("x-goog-api-key", header_value);
                }
            }
        } else {
            headers.insert(name.clone(), value.clone());
        }
    }
    headers.insert(
        http::header::ACCEPT,
        HeaderValue::from_static("text/event-stream"),
    );
    headers
}

pub(crate) fn build_google_search_body(query: &str) -> Value {
    serde_json::json!({
        "contents": [{
            "role": "user",
            "parts": [{ "text": query }]
        }],
        "tools": [{ "google_search": {} }]
    })
}

fn build_v1beta_search_body(query: &str) -> Value {
    serde_json::json!({
        "systemInstruction": {
            "parts": [{ "text": GEMINI_SEARCH_SYSTEM_PROMPT }]
        },
        "contents": [{
            "role": "user",
            "parts": [{ "text": query }]
        }],
        "tools": [{ "googleSearch": {} }]
    })
}

#[derive(Default)]
struct ResponsesSearchSource {
    url: String,
    title: String,
}

#[derive(Clone)]
struct ResponsesUrlCitation {
    url: String,
    title: String,
    start_index: Option<usize>,
    end_index: Option<usize>,
}

#[derive(Default)]
struct ResponsesMessageAccum {
    id: String,
    delta_text: String,
    final_text: Option<String>,
    citations: Vec<ResponsesUrlCitation>,
}

impl ResponsesMessageAccum {
    fn text(&self) -> &str {
        self.final_text.as_deref().unwrap_or(&self.delta_text)
    }

    fn merge_citation(&mut self, incoming: ResponsesUrlCitation) {
        if let Some(existing) = self.citations.iter_mut().find(|c| {
            c.url == incoming.url
                && c.start_index == incoming.start_index
                && c.end_index == incoming.end_index
        }) {
            if existing.title.is_empty() && !incoming.title.is_empty() {
                existing.title = incoming.title;
            }
            return;
        }
        self.citations.push(incoming);
    }
}

#[derive(Default)]
struct ResponsesSearchAccumulator {
    saw_web_search_call: bool,
    queries: Vec<String>,
    sources: Vec<ResponsesSearchSource>,
    messages: Vec<ResponsesMessageAccum>,
}

impl ResponsesSearchAccumulator {
    fn push_query(&mut self, query: &str) {
        let trimmed = query.trim();
        if !trimmed.is_empty() && !self.queries.iter().any(|existing| existing == trimmed) {
            self.queries.push(trimmed.to_string());
        }
    }

    fn upsert_source(&mut self, url: &str, title: &str) {
        let url = url.trim();
        if url.is_empty() {
            return;
        }
        let title = title.trim();
        if let Some(existing) = self.sources.iter_mut().find(|s| s.url == url) {
            if existing.title.is_empty() && !title.is_empty() {
                existing.title = title.to_string();
            }
            return;
        }
        self.sources.push(ResponsesSearchSource {
            url: url.to_string(),
            title: title.to_string(),
        });
    }

    fn message_mut(&mut self, item_id: &str) -> &mut ResponsesMessageAccum {
        let key = item_id.trim();
        if let Some(pos) = self.messages.iter().position(|m| m.id == key) {
            return &mut self.messages[pos];
        }
        self.messages.push(ResponsesMessageAccum {
            id: key.to_string(),
            ..Default::default()
        });
        let last = self.messages.len() - 1;
        &mut self.messages[last]
    }

    fn ingest_output_item(&mut self, item: &Value) {
        let Some(kind) = item.get("type").and_then(Value::as_str) else {
            return;
        };
        match kind {
            "web_search_call" => {
                let status = item.get("status").and_then(Value::as_str);
                if status == Some("failed") {
                    return;
                }
                self.saw_web_search_call = true;
                if let Some(action) = item.get("action") {
                    if let Some(q) = action.get("query").and_then(Value::as_str) {
                        self.push_query(q);
                    }
                    if let Some(qs) = action.get("queries").and_then(Value::as_array) {
                        for q in qs.iter().filter_map(Value::as_str) {
                            self.push_query(q);
                        }
                    }
                    if let Some(sources) = action.get("sources").and_then(Value::as_array) {
                        for src in sources {
                            let url = src.get("url").and_then(Value::as_str).unwrap_or_default();
                            let title =
                                src.get("title").and_then(Value::as_str).unwrap_or_default();
                            self.upsert_source(url, title);
                        }
                    }
                }
            }
            "message" => {
                let item_id = item.get("id").and_then(Value::as_str).unwrap_or_default();
                let Some(content) = item.get("content").and_then(Value::as_array) else {
                    return;
                };
                let mut combined_text = String::new();
                let mut collected_citations = Vec::new();
                let mut part_char_base = 0usize;

                for part in content {
                    let part_type = part.get("type").and_then(Value::as_str).unwrap_or_default();
                    if !part_type.is_empty() && part_type != "output_text" && part_type != "text" {
                        continue;
                    }
                    let part_text = part.get("text").and_then(Value::as_str).unwrap_or_default();
                    let part_chars = part_text.chars().count();
                    if let Some(annotations) = part.get("annotations").and_then(Value::as_array) {
                        for ann in annotations {
                            if let Some(mut citation) = parse_responses_url_citation(ann) {
                                citation.start_index =
                                    citation.start_index.map(|idx| idx + part_char_base);
                                citation.end_index =
                                    citation.end_index.map(|idx| idx + part_char_base);
                                collected_citations.push(citation);
                            }
                        }
                    }
                    combined_text.push_str(part_text);
                    part_char_base += part_chars;
                }

                for citation in &collected_citations {
                    self.upsert_source(&citation.url, &citation.title);
                }
                let msg = self.message_mut(item_id);
                if !combined_text.is_empty() {
                    msg.final_text = Some(combined_text);
                }
                for citation in collected_citations {
                    msg.merge_citation(citation);
                }
            }
            _ => {}
        }
    }

    fn ingest_response_object(&mut self, response: &Value) -> Result<(), String> {
        if let Some(err) = response.get("error")
            && !err.is_null()
        {
            return Err(extract_error_object_message(err));
        }
        if let Some(output) = response.get("output").and_then(Value::as_array) {
            for item in output {
                self.ingest_output_item(item);
            }
        }
        Ok(())
    }
}

// 缺失 web_search_call 且无 url_citation 说明上游剥离了搜索工具，必须报错触发回退。
fn parse_responses_search_body(raw: &str, max_hits: usize) -> Result<GeminiSearchOutcome, String> {
    let events = decode_json_events(raw)?;
    if events.is_empty() {
        return Err("响应为空".to_string());
    }

    let mut acc = ResponsesSearchAccumulator::default();
    for event in events {
        if let Some(err) = event.get("error")
            && !err.is_null()
        {
            return Err(extract_error_object_message(err));
        }
        let kind = event.get("type").and_then(Value::as_str).unwrap_or_default();
        match kind {
            "error" => return Err(extract_error_object_message(&event)),
            "response.failed" => {
                if let Some(resp) = event.get("response") {
                    return Err(extract_error_object_message(
                        resp.get("error").unwrap_or(resp),
                    ));
                }
                return Err("上游返回 response.failed".to_string());
            }
            "response.output_item.added" | "response.output_item.done" => {
                if let Some(item) = event.get("item") {
                    acc.ingest_output_item(item);
                }
            }
            "response.output_text.delta" => {
                let item_id = event
                    .get("item_id")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                    acc.message_mut(item_id).delta_text.push_str(delta);
                }
            }
            "response.output_text.done" => {
                let item_id = event
                    .get("item_id")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                if let Some(text) = event.get("text").and_then(Value::as_str)
                    && !text.is_empty()
                {
                    acc.message_mut(item_id).final_text = Some(text.to_string());
                }
            }
            "response.output_text.annotation.added" => {
                let item_id = event
                    .get("item_id")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                if let Some(ann) = event.get("annotation")
                    && let Some(citation) = parse_responses_url_citation(ann)
                {
                    acc.upsert_source(&citation.url, &citation.title);
                    acc.message_mut(item_id).merge_citation(citation);
                }
            }
            "response.completed" | "response.incomplete" => {
                if let Some(resp) = event.get("response") {
                    acc.ingest_response_object(resp)?;
                }
            }
            "" => {
                acc.ingest_response_object(&event)?;
            }
            _ => {}
        }
    }

    let any_citations = acc.messages.iter().any(|m| !m.citations.is_empty());
    if !acc.saw_web_search_call && !any_citations {
        return Err("上游未返回 web_search_call 或引用元数据（可能不支持或已剥离 web_search）".to_string());
    }

    let kept_sources: Vec<ResponsesSearchSource> =
        acc.sources.into_iter().take(max_hits).collect();
    if kept_sources.is_empty() {
        return Ok(GeminiSearchOutcome {
            summary: None,
            queries: acc.queries,
            hits: Vec::new(),
        });
    }

    let mut url_to_ref: HashMap<String, usize> = HashMap::new();
    for (idx, source) in kept_sources.iter().enumerate() {
        url_to_ref.insert(source.url.clone(), idx + 1);
    }

    let mut snippets_by_url: HashMap<String, Vec<String>> = HashMap::new();
    let mut rendered_messages: Vec<String> = Vec::new();
    let mut plain_messages: Vec<String> = Vec::new();

    for msg in &acc.messages {
        let raw_text = msg.text();
        if raw_text.trim().is_empty() {
            continue;
        }
        collect_responses_char_snippets(raw_text, &msg.citations, &mut snippets_by_url);
        let clean_plain = strip_pua_citation_markers(raw_text);
        if !clean_plain.trim().is_empty() {
            plain_messages.push(clean_plain.trim().to_string());
        }
        if let Some(annotated) =
            build_responses_annotated_message(raw_text, &msg.citations, &url_to_ref)
        {
            rendered_messages.push(annotated);
        }
    }

    let fallback_text = truncate_chars(plain_messages.join("\n\n").trim(), 600);
    let mut used_fallback = false;
    let hits = kept_sources
        .into_iter()
        .map(|source| {
            let snippet = snippets_by_url
                .remove(&source.url)
                .filter(|segments| !segments.is_empty())
                .map(|segments| segments.join("\n"))
                .unwrap_or_else(|| {
                    if !used_fallback && !fallback_text.is_empty() {
                        used_fallback = true;
                        fallback_text.clone()
                    } else {
                        String::new()
                    }
                });
            SearchHit {
                title: source.title,
                url: source.url,
                snippet,
                published_at: None,
                score: None,
                source: WEB_SEARCH_TOOL_NAME,
            }
        })
        .collect();

    let summary = if rendered_messages.is_empty() {
        None
    } else {
        Some(rendered_messages.join("\n\n"))
    };

    Ok(GeminiSearchOutcome {
        summary,
        queries: acc.queries,
        hits,
    })
}

fn parse_responses_url_citation(annotation: &Value) -> Option<ResponsesUrlCitation> {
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
    let title = payload
        .get("title")
        .or_else(|| annotation.get("title"))
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_string();
    let start_index = payload
        .get("start_index")
        .or_else(|| annotation.get("start_index"))
        .and_then(Value::as_u64)
        .and_then(|v| usize::try_from(v).ok());
    let end_index = payload
        .get("end_index")
        .or_else(|| annotation.get("end_index"))
        .and_then(Value::as_u64)
        .and_then(|v| usize::try_from(v).ok());

    Some(ResponsesUrlCitation {
        url: url.to_string(),
        title,
        start_index,
        end_index,
    })
}

fn char_to_byte_table(text: &str) -> Vec<usize> {
    text.char_indices()
        .map(|(byte_idx, _)| byte_idx)
        .chain(std::iter::once(text.len()))
        .collect()
}

fn collect_responses_char_snippets(
    text: &str,
    citations: &[ResponsesUrlCitation],
    snippets_by_url: &mut HashMap<String, Vec<String>>,
) {
    let char_bytes = char_to_byte_table(text);
    for citation in citations {
        let (Some(start), Some(end)) = (citation.start_index, citation.end_index) else {
            continue;
        };
        if start >= end || end >= char_bytes.len() {
            continue;
        }
        let slice = strip_pua_citation_markers(&text[char_bytes[start]..char_bytes[end]]);
        let trimmed = slice.trim();
        if trimmed.is_empty() {
            continue;
        }
        let entry = snippets_by_url.entry(citation.url.clone()).or_default();
        if !entry.iter().any(|existing| existing == trimmed) {
            entry.push(trimmed.to_string());
        }
    }
}

// Responses url_citation 的偏移量为 Unicode 字符索引，需先换算字节边界再倒序插入角标。
fn build_responses_annotated_message(
    text: &str,
    citations: &[ResponsesUrlCitation],
    url_to_ref: &HashMap<String, usize>,
) -> Option<String> {
    let char_bytes = char_to_byte_table(text);
    let mut refs_by_end_byte: HashMap<usize, Vec<usize>> = HashMap::new();
    for citation in citations {
        let Some(end_char) = citation.end_index else {
            continue;
        };
        let Some(&end_byte) = char_bytes.get(end_char) else {
            continue;
        };
        let Some(&ref_num) = url_to_ref.get(&citation.url) else {
            continue;
        };
        let entry = refs_by_end_byte.entry(end_byte).or_default();
        if !entry.contains(&ref_num) {
            entry.push(ref_num);
        }
    }

    let mut insertions: Vec<(usize, String)> = refs_by_end_byte
        .into_iter()
        .map(|(byte_pos, mut refs)| {
            refs.sort_unstable();
            let marker: String = refs.into_iter().map(|r| format!("[{r}]")).collect();
            (byte_pos, marker)
        })
        .collect();

    let mut annotated = text.to_string();
    insertions.sort_by_key(|item| std::cmp::Reverse(item.0));
    for (byte_pos, marker) in insertions {
        if annotated.is_char_boundary(byte_pos) {
            annotated.insert_str(byte_pos, &marker);
        }
    }

    let cleaned = strip_pua_citation_markers(&annotated);
    let trimmed = cleaned.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

fn strip_pua_citation_markers(text: &str) -> String {
    const START: char = '\u{e200}';
    const END: char = '\u{e201}';
    if !text.contains(START) {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut in_marker = false;
    for ch in text.chars() {
        if ch == START {
            in_marker = true;
        } else if ch == END && in_marker {
            in_marker = false;
        } else if !in_marker {
            out.push(ch);
        }
    }
    out
}

fn decode_json_events(raw: &str) -> Result<Vec<Value>, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }

    let mut sse_events = Vec::new();
    let mut saw_sse_data = false;
    for line in trimmed.lines() {
        let line = line.trim();
        let Some(data) = line.strip_prefix("data:") else {
            continue;
        };
        saw_sse_data = true;
        let data = data.trim();
        if data.is_empty() || data == "[DONE]" {
            continue;
        }
        let value: Value =
            serde_json::from_str(data).map_err(|err| format!("SSE 事件解析失败 {err}"))?;
        sse_events.push(value);
    }
    if saw_sse_data {
        return Ok(sse_events);
    }

    if trimmed.starts_with('[') {
        let values: Vec<Value> =
            serde_json::from_str(trimmed).map_err(|err| format!("JSON 数组解析失败 {err}"))?;
        return Ok(values);
    }

    let value: Value =
        serde_json::from_str(trimmed).map_err(|err| format!("JSON 响应解析失败 {err}"))?;
    Ok(vec![value])
}

fn extract_error_object_message(err: &Value) -> String {
    if let Some(msg) = err.get("message").and_then(Value::as_str)
        && !msg.trim().is_empty()
    {
        return truncate_chars(msg.trim(), 200);
    }
    if let Some(nested) = err
        .get("error")
        .and_then(|inner| inner.get("message"))
        .and_then(Value::as_str)
        && !nested.trim().is_empty()
    {
        return truncate_chars(nested.trim(), 200);
    }
    truncate_chars(&err.to_string(), 200)
}

#[derive(Deserialize, Default)]
struct GenerateContentEnvelope {
    #[serde(default)]
    response: Option<Box<GenerateContentPayload>>,
    #[serde(flatten)]
    payload: GenerateContentPayload,
}

#[derive(Deserialize, Default)]
struct GenerateContentPayload {
    #[serde(default)]
    candidates: Vec<GeminiCandidate>,
    #[serde(default)]
    error: Option<GeminiErrorBody>,
}

#[derive(Deserialize, Default)]
struct GeminiErrorBody {
    #[serde(default)]
    code: Option<Value>,
    #[serde(default)]
    message: Option<String>,
}

#[derive(Deserialize, Default)]
struct GeminiCandidate {
    #[serde(default)]
    content: Option<GeminiContent>,
    #[serde(default, rename = "groundingMetadata", alias = "grounding_metadata")]
    grounding_metadata: Option<GroundingMetadata>,
}

#[derive(Deserialize, Default)]
struct GeminiContent {
    #[serde(default)]
    parts: Vec<GeminiPart>,
}

#[derive(Deserialize, Default)]
struct GeminiPart {
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    thought: Option<bool>,
}

#[derive(Deserialize, Default)]
struct GroundingMetadata {
    #[serde(default, rename = "webSearchQueries", alias = "web_search_queries")]
    web_search_queries: Vec<String>,
    #[serde(default, rename = "groundingChunks", alias = "grounding_chunks")]
    grounding_chunks: Vec<GroundingChunk>,
    #[serde(default, rename = "groundingSupports", alias = "grounding_supports")]
    grounding_supports: Vec<GroundingSupport>,
}

#[derive(Deserialize, Default, Clone)]
struct GroundingChunk {
    #[serde(default)]
    web: Option<GroundingWebChunk>,
}

#[derive(Deserialize, Default, Clone)]
struct GroundingWebChunk {
    #[serde(default)]
    uri: String,
    #[serde(default)]
    title: String,
}

#[derive(Deserialize, Default, Clone)]
struct GroundingSupport {
    #[serde(default)]
    segment: Option<GroundingSegment>,
    #[serde(
        default,
        rename = "groundingChunkIndices",
        alias = "grounding_chunk_indices"
    )]
    grounding_chunk_indices: Vec<usize>,
    #[serde(default, rename = "confidenceScores", alias = "confidence_scores")]
    confidence_scores: Vec<f64>,
}

#[derive(Deserialize, Default, Clone)]
struct GroundingSegment {
    #[serde(default, rename = "startIndex", alias = "start_index")]
    start_index: Option<usize>,
    #[serde(default, rename = "endIndex", alias = "end_index")]
    end_index: Option<usize>,
    #[serde(default)]
    text: Option<String>,
}

// 缺失 groundingMetadata 意味着上游剥离了 googleSearch，必须报错以触发回退或拒答指令。
fn parse_gemini_search_body(raw: &str, max_hits: usize) -> Result<GeminiSearchOutcome, String> {
    parse_gemini_search_body_with_source(raw, max_hits, WEB_SEARCH_TOOL_NAME)
}

pub(crate) fn parse_gemini_search_body_with_source(
    raw: &str,
    max_hits: usize,
    source: &'static str,
) -> Result<GeminiSearchOutcome, String> {
    let payloads = decode_response_payloads(raw)?;
    if payloads.is_empty() {
        return Err("响应为空".to_string());
    }

    let mut response_text = String::new();
    let mut saw_grounding_metadata = false;
    let mut queries: Vec<String> = Vec::new();
    let mut chunks: Vec<GroundingChunk> = Vec::new();
    let mut supports: Vec<GroundingSupport> = Vec::new();

    for payload in payloads {
        if let Some(err) = payload.error {
            let code = err
                .code
                .map(|c| c.to_string())
                .unwrap_or_else(|| "error".to_string());
            let message = err.message.unwrap_or_else(|| "上游返回错误".to_string());
            return Err(format!("{message} ({code})"));
        }
        let Some(candidate) = payload.candidates.into_iter().next() else {
            continue;
        };
        if let Some(content) = candidate.content {
            for part in content.parts {
                if part.thought == Some(true) {
                    continue;
                }
                if let Some(text) = part.text {
                    response_text.push_str(&text);
                }
            }
        }
        if let Some(metadata) = candidate.grounding_metadata {
            saw_grounding_metadata = true;
            for q in metadata.web_search_queries {
                let q = q.trim();
                if !q.is_empty() && !queries.iter().any(|existing| existing == q) {
                    queries.push(q.to_string());
                }
            }
            if !metadata.grounding_chunks.is_empty() {
                chunks = metadata.grounding_chunks;
            }
            if !metadata.grounding_supports.is_empty() {
                supports = metadata.grounding_supports;
            }
        }
    }

    if !saw_grounding_metadata {
        return Err("上游未返回 groundingMetadata（可能不支持或已剥离 googleSearch）".to_string());
    }

    let mut chunk_to_ref: HashMap<usize, usize> = HashMap::new();
    let mut uri_to_kept_idx: HashMap<String, usize> = HashMap::new();
    let mut kept_chunks: Vec<(Vec<usize>, GroundingWebChunk)> = Vec::new();
    for (orig_idx, chunk) in chunks.into_iter().enumerate() {
        let Some(web) = chunk.web else {
            continue;
        };
        let uri = web.uri.trim();
        if uri.is_empty() {
            continue;
        }
        let title = web.title.trim();
        if let Some(&kept_idx) = uri_to_kept_idx.get(uri) {
            chunk_to_ref.insert(orig_idx, kept_idx + 1);
            kept_chunks[kept_idx].0.push(orig_idx);
            if kept_chunks[kept_idx].1.title.is_empty() && !title.is_empty() {
                kept_chunks[kept_idx].1.title = title.to_string();
            }
            continue;
        }
        if kept_chunks.len() >= max_hits {
            continue;
        }
        let kept_idx = kept_chunks.len();
        uri_to_kept_idx.insert(uri.to_string(), kept_idx);
        chunk_to_ref.insert(orig_idx, kept_idx + 1);
        kept_chunks.push((
            vec![orig_idx],
            GroundingWebChunk {
                uri: uri.to_string(),
                title: title.to_string(),
            },
        ));
    }

    if kept_chunks.is_empty() {
        return Ok(GeminiSearchOutcome {
            summary: None,
            queries,
            hits: Vec::new(),
        });
    }

    let (mut snippets_by_orig, scores_by_orig) =
        collect_chunk_attributions(&response_text, &supports);
    let fallback_text = truncate_chars(response_text.trim(), 600);
    let mut used_fallback = false;

    let hits = kept_chunks
        .into_iter()
        .map(|(orig_indices, web)| {
            let mut merged_segments: Vec<String> = Vec::new();
            let mut best_score: Option<f64> = None;
            for orig_idx in orig_indices {
                if let Some(segments) = snippets_by_orig.remove(&orig_idx) {
                    for segment in segments {
                        if !merged_segments.iter().any(|existing| existing == &segment) {
                            merged_segments.push(segment);
                        }
                    }
                }
                if let Some(&score) = scores_by_orig.get(&orig_idx) {
                    best_score = Some(best_score.map_or(score, |prev| prev.max(score)));
                }
            }
            let snippet = if !merged_segments.is_empty() {
                merged_segments.join("\n")
            } else if !used_fallback && !fallback_text.is_empty() {
                used_fallback = true;
                fallback_text.clone()
            } else {
                String::new()
            };
            SearchHit {
                title: web.title,
                url: web.uri,
                snippet,
                published_at: None,
                score: best_score,
                source,
            }
        })
        .collect();

    let summary = build_annotated_summary(&response_text, &supports, &chunk_to_ref);
    Ok(GeminiSearchOutcome {
        summary,
        queries,
        hits,
    })
}

fn decode_response_payloads(raw: &str) -> Result<Vec<GenerateContentPayload>, String> {
    let events = decode_json_events(raw)?;
    events
        .into_iter()
        .map(|value| {
            serde_json::from_value::<GenerateContentEnvelope>(value)
                .map(GenerateContentEnvelope::into_payload)
                .map_err(|err| format!("Gemini 响应结构解析失败 {err}"))
        })
        .collect()
}

impl GenerateContentEnvelope {
    fn into_payload(self) -> GenerateContentPayload {
        match self.response {
            Some(inner) => *inner,
            None => self.payload,
        }
    }
}

fn collect_chunk_attributions(
    response_text: &str,
    supports: &[GroundingSupport],
) -> (HashMap<usize, Vec<String>>, HashMap<usize, f64>) {
    let mut snippets: HashMap<usize, Vec<String>> = HashMap::new();
    let mut scores: HashMap<usize, f64> = HashMap::new();

    for support in supports {
        let segment_text = support
            .segment
            .as_ref()
            .and_then(|segment| extract_segment_text(response_text, segment));
        for (pos, &chunk_idx) in support.grounding_chunk_indices.iter().enumerate() {
            if let Some(text) = segment_text.as_deref() {
                let entry = snippets.entry(chunk_idx).or_default();
                if !entry.iter().any(|existing| existing == text) {
                    entry.push(text.to_string());
                }
            }
            if let Some(&confidence) = support.confidence_scores.get(pos) {
                scores
                    .entry(chunk_idx)
                    .and_modify(|prev| *prev = prev.max(confidence))
                    .or_insert(confidence);
            }
        }
    }

    (snippets, scores)
}

fn extract_segment_text(response_text: &str, segment: &GroundingSegment) -> Option<String> {
    if let Some(text) = segment.text.as_deref() {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    let start = segment.start_index.unwrap_or(0);
    let end = segment.end_index?;
    if start < end
        && end <= response_text.len()
        && response_text.is_char_boundary(start)
        && response_text.is_char_boundary(end)
    {
        let slice = response_text[start..end].trim();
        if !slice.is_empty() {
            return Some(slice.to_string());
        }
    }
    None
}

// Gemini segment.endIndex 为 UTF-8 字节偏移，倒序插标并校验字符边界以避免乱码或越界。
fn build_annotated_summary(
    response_text: &str,
    supports: &[GroundingSupport],
    chunk_to_ref: &HashMap<usize, usize>,
) -> Option<String> {
    let trimmed = response_text.trim();
    if trimmed.is_empty() {
        return None;
    }

    let mut insertions: Vec<(usize, String)> = Vec::new();
    for support in supports {
        let Some(end) = support.segment.as_ref().and_then(|seg| seg.end_index) else {
            continue;
        };
        if end > response_text.len() || !response_text.is_char_boundary(end) {
            continue;
        };
        let mut refs: Vec<usize> = support
            .grounding_chunk_indices
            .iter()
            .filter_map(|idx| chunk_to_ref.get(idx).copied())
            .collect();
        refs.dedup();
        if refs.is_empty() {
            continue;
        }
        let marker: String = refs.into_iter().map(|r| format!("[{r}]")).collect();
        insertions.push((end, marker));
    }

    if insertions.is_empty() {
        return Some(trimmed.to_string());
    }

    insertions.sort_by_key(|b| std::cmp::Reverse(b.0));
    let mut annotated = response_text.to_string();
    let mut last_pos = annotated.len();
    for (pos, marker) in insertions {
        let target = pos.min(last_pos);
        if annotated.is_char_boundary(target) {
            annotated.insert_str(target, &marker);
            last_pos = target;
        }
    }
    Some(annotated.trim().to_string())
}

async fn resolve_grounding_redirect_url(client: &reqwest::Client, url: &str) -> String {
    if !url.contains(GROUNDING_REDIRECT_MARKER) {
        return url.to_string();
    }
    if let Ok(resp) = client
        .head(url)
        .timeout(REDIRECT_RESOLVE_TIMEOUT)
        .send()
        .await
    {
        if let Some(target) = redirect_location(&resp, url) {
            return target;
        }
        if resp.status() != StatusCode::METHOD_NOT_ALLOWED {
            return url.to_string();
        }
    }
    if let Ok(resp) = client
        .get(url)
        .timeout(REDIRECT_RESOLVE_TIMEOUT)
        .send()
        .await
        && let Some(target) = redirect_location(&resp, url)
    {
        return target;
    }
    url.to_string()
}

fn redirect_location(response: &reqwest::Response, base: &str) -> Option<String> {
    if !response.status().is_redirection() {
        return None;
    }
    let raw = response
        .headers()
        .get(http::header::LOCATION)?
        .to_str()
        .ok()?
        .trim();
    if raw.is_empty() {
        return None;
    }
    Url::parse(raw)
        .or_else(|_| Url::parse(base).and_then(|base_url| base_url.join(raw)))
        .ok()
        .map(|resolved| resolved.to_string())
}

fn host_or_url(url: &str) -> String {
    Url::parse(url)
        .ok()
        .and_then(|parsed| parsed.host_str().map(str::to_string))
        .unwrap_or_else(|| url.to_string())
}

fn extract_error_detail(raw: &str) -> String {
    if let Ok(value) = serde_json::from_str::<Value>(raw)
        && let Some(err) = value.get("error")
    {
        return extract_error_object_message(err);
    }
    truncate_chars(raw.trim(), 200)
}

fn truncate_chars(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    text.chars().take(max).collect::<String>() + "…"
}

#[cfg(test)]
#[path = "gemini_tests.rs"]
mod tests;
