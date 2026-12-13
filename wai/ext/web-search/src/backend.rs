//! 客户端联网检索后端。
//!
//! 模型走 hosted `web_search` 不可用时（网关剥离、或模型本就不支持），由这里接管：
//! 按设置给出的顺序依次尝试各 provider，首个拿到结果者胜出。
//!
//! Provider 的启用、顺序、Key 与端点全部经 `WAI_WEB_SEARCH_*` 环境变量下发（岛从设置
//! 读出后注入 app-server 进程）。Key 不走命令行参数，避免 `ps` 泄露。

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use serde::Deserialize;
use wai_login::default_client::build_reqwest_client;

use crate::gemini::GOOGLE_PROVIDER_ID;
use crate::gemini::search_with_gemini_api_key;

const PROVIDERS_ENV: &str = "WAI_WEB_SEARCH_PROVIDERS";
const DEFAULT_PROVIDER_ORDER: &str = "google,brave,doubao";
const GOOGLE_KEY_ENV: &str = "WAI_WEB_SEARCH_GOOGLE_KEY";
const GOOGLE_ENDPOINT_ENV: &str = "WAI_WEB_SEARCH_GOOGLE_ENDPOINT";
const GOOGLE_MODEL_ENV: &str = "WAI_WEB_SEARCH_GOOGLE_MODEL";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// 归一化后的单条检索结果。各 provider 的原生字段在自己的适配器里映射到这里。
#[derive(Debug, Clone)]
pub(crate) struct SearchHit {
    pub(crate) title: String,
    pub(crate) url: String,
    pub(crate) snippet: String,
    pub(crate) published_at: Option<String>,
    pub(crate) score: Option<f64>,
    pub(crate) source: &'static str,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct SearchResponse {
    pub(crate) hits: Vec<SearchHit>,
    pub(crate) summary: Option<String>,
    pub(crate) queries: Vec<String>,
    pub(crate) provider: Option<&'static str>,
}

impl SearchResponse {
    pub(crate) fn from_hits(provider: &'static str, hits: Vec<SearchHit>) -> Self {
        let provider = (!hits.is_empty()).then_some(provider);
        Self {
            hits,
            summary: None,
            queries: Vec::new(),
            provider,
        }
    }
}

#[async_trait::async_trait]
pub(crate) trait SearchBackend: Send + Sync {
    fn id(&self) -> &'static str;

    /// 成功但零结果返回 `Ok(空)`；只有**确实没搜成**才返回 `Err`。
    /// 二者绝不可混同——上层据此区分「没找到」与「搜索不可用」，后者要触发禁止编造的指令。
    async fn search(&self, query: &str, count: usize) -> Result<SearchResponse, String>;
}

/// 按 `WAI_WEB_SEARCH_PROVIDERS` 的顺序装配已配置 Key 的后端。顺序即首选→回退。
pub(crate) fn configured_backends() -> Vec<Arc<dyn SearchBackend>> {
    configured_backends_from(env_value)
}

pub(crate) fn google_provider_configured() -> bool {
    google_provider_configured_from(env_value)
}

fn google_provider_configured_from<F>(get_env: F) -> bool
where
    F: Fn(&str) -> Option<String>,
{
    if get_env(GOOGLE_KEY_ENV).is_none() {
        return false;
    }
    let order = get_env(PROVIDERS_ENV).unwrap_or_else(|| DEFAULT_PROVIDER_ORDER.to_string());
    order
        .split(',')
        .any(|id| id.trim().eq_ignore_ascii_case(GeminiBackend::ID))
}

fn configured_backends_from<F>(get_env: F) -> Vec<Arc<dyn SearchBackend>>
where
    F: Fn(&str) -> Option<String>,
{
    let order = get_env(PROVIDERS_ENV).unwrap_or_else(|| DEFAULT_PROVIDER_ORDER.to_string());
    let mut backends: Vec<Arc<dyn SearchBackend>> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for id in order.split(',').map(str::trim).filter(|id| !id.is_empty()) {
        let normalized = id.to_ascii_lowercase();
        if !seen.insert(normalized.clone()) {
            continue;
        }
        match normalized.as_str() {
            GeminiBackend::ID => {
                if let Some(key) = get_env(GOOGLE_KEY_ENV) {
                    backends.push(Arc::new(GeminiBackend {
                        api_key: key,
                        endpoint: get_env(GOOGLE_ENDPOINT_ENV)
                            .unwrap_or_else(|| GeminiBackend::DEFAULT_ENDPOINT.to_string()),
                        model: get_env(GOOGLE_MODEL_ENV)
                            .unwrap_or_else(|| GeminiBackend::DEFAULT_MODEL.to_string()),
                    }));
                }
            }
            BraveBackend::ID => {
                if let Some(key) = get_env("WAI_WEB_SEARCH_BRAVE_KEY") {
                    backends.push(Arc::new(BraveBackend {
                        api_key: key,
                        endpoint: get_env("WAI_WEB_SEARCH_BRAVE_ENDPOINT")
                            .unwrap_or_else(|| BraveBackend::DEFAULT_ENDPOINT.to_string()),
                    }));
                }
            }
            DoubaoBackend::ID => {
                if let Some(key) = get_env("WAI_WEB_SEARCH_DOUBAO_KEY") {
                    backends.push(Arc::new(DoubaoBackend {
                        api_key: key,
                        endpoint: get_env("WAI_WEB_SEARCH_DOUBAO_ENDPOINT")
                            .unwrap_or_else(|| DoubaoBackend::DEFAULT_ENDPOINT.to_string()),
                    }));
                }
            }
            other => tracing::warn!("未知的 web search provider: {other}"),
        }
    }
    backends
}

fn env_value(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// 依次尝试各后端。返回 `Err` 时附带**逐个 provider 的失败原因**——笼统一句「搜索失败」
/// 会让排障无法区分 Key 错、限流还是网络问题。
pub(crate) async fn run_search(
    backends: &[Arc<dyn SearchBackend>],
    query: &str,
    count: usize,
) -> Result<SearchResponse, String> {
    let mut failures: Vec<String> = Vec::new();
    for backend in backends {
        match backend.search(query, count).await {
            Ok(mut response) if !response.hits.is_empty() => {
                if response.provider.is_none() {
                    response.provider = Some(backend.id());
                }
                return Ok(response);
            }
            // 空结果不算失败，但继续问下一个 provider——它可能有不同的索引覆盖。
            Ok(_) => failures.push(format!("{}: 无结果", backend.id())),
            Err(err) => {
                tracing::warn!(provider = backend.id(), "web_search provider 失败，尝试回退: {err}");
                failures.push(format!("{}: {err}", backend.id()));
            }
        }
    }
    if failures.iter().all(|failure| failure.ends_with("无结果")) {
        return Ok(SearchResponse::default());
    }
    Err(failures.join("；"))
}

// ── Google Search Grounding (Gemini API) ──────────────────────────────────────

pub(crate) struct GeminiBackend {
    pub(crate) api_key: String,
    pub(crate) endpoint: String,
    pub(crate) model: String,
}

impl GeminiBackend {
    pub(crate) const ID: &'static str = GOOGLE_PROVIDER_ID;
    pub(crate) const DEFAULT_ENDPOINT: &'static str = "https://generativelanguage.googleapis.com";
    pub(crate) const DEFAULT_MODEL: &'static str = "gemini-3.5-flash-lite";
}

#[async_trait::async_trait]
impl SearchBackend for GeminiBackend {
    fn id(&self) -> &'static str {
        Self::ID
    }

    async fn search(&self, query: &str, count: usize) -> Result<SearchResponse, String> {
        let outcome =
            search_with_gemini_api_key(&self.endpoint, &self.api_key, &self.model, query, count)
                .await?;
        Ok(SearchResponse {
            provider: (!outcome.hits.is_empty()).then_some(Self::ID),
            hits: outcome.hits,
            summary: outcome.summary,
            queries: outcome.queries,
        })
    }
}

// ── Brave Search ──────────────────────────────────────────────────────────────
// 默认打 /v1/web/search：**所有套餐都含**。专为 LLM 设计的 /llm/context（直出已抽取的
// 正文分块）需单独订阅，未订阅时回 400 OPTION_NOT_IN_PLAN，故不作默认；已订阅的用户
// 可在设置里把端点覆盖过去——响应解析两种形态都认，换端点不必改代码。
// 鉴权头是 X-Subscription-Token，不是 Bearer。

struct BraveBackend {
    api_key: String,
    endpoint: String,
}

impl BraveBackend {
    const ID: &'static str = "brave";
    const DEFAULT_ENDPOINT: &'static str = "https://api.search.brave.com/res/v1/web/search";
}

#[derive(Deserialize)]
struct BraveResponse {
    /// `/llm/context` 的形态。
    #[serde(default)]
    grounding: BraveGrounding,
    /// `/v1/web/search` 的形态。
    #[serde(default)]
    web: BraveWeb,
}

impl BraveResponse {
    fn into_hits(self) -> Vec<SearchHit> {
        if !self.grounding.generic.is_empty() {
            return self
                .grounding
                .generic
                .into_iter()
                .filter(|document| !document.url.is_empty())
                .map(|document| SearchHit {
                    title: document.title,
                    url: document.url,
                    snippet: document.snippets.join("\n"),
                    published_at: None,
                    score: None,
                    source: BraveBackend::ID,
                })
                .collect();
        }
        self.web
            .results
            .into_iter()
            .filter(|result| !result.url.is_empty())
            .map(|result| SearchHit {
                title: result.title,
                url: result.url,
                snippet: result.description,
                published_at: result.page_age.or(result.age),
                score: None,
                source: BraveBackend::ID,
            })
            .collect()
    }
}

#[derive(Deserialize, Default)]
struct BraveGrounding {
    #[serde(default)]
    generic: Vec<BraveDocument>,
}

#[derive(Deserialize)]
struct BraveDocument {
    #[serde(default)]
    title: String,
    #[serde(default)]
    url: String,
    #[serde(default)]
    snippets: Vec<String>,
}

#[derive(Deserialize, Default)]
struct BraveWeb {
    #[serde(default)]
    results: Vec<BraveWebResult>,
}

#[derive(Deserialize)]
struct BraveWebResult {
    #[serde(default)]
    title: String,
    #[serde(default)]
    url: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    page_age: Option<String>,
    #[serde(default)]
    age: Option<String>,
}

#[async_trait::async_trait]
impl SearchBackend for BraveBackend {
    fn id(&self) -> &'static str {
        Self::ID
    }

    async fn search(&self, query: &str, count: usize) -> Result<SearchResponse, String> {
        // `count` 两个端点上限不同（web/search ≤20，llm/context ≤50），按较严的取。
        let body = serde_json::json!({
            "q": query,
            "count": count.clamp(1, 20),
            "maximum_number_of_tokens": 8192,
            "context_threshold_mode": "balanced",
        });
        let response = build_reqwest_client()
            .post(&self.endpoint)
            .header("X-Subscription-Token", &self.api_key)
            .header("Accept", "application/json")
            .json(&body)
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|err| format!("请求失败 {}", err.without_url()))?;

        let status = response.status();
        if !status.is_success() {
            let detail = response.text().await.unwrap_or_default();
            return Err(format!("HTTP {status} {}", truncate(&detail, 200)));
        }
        let parsed: BraveResponse = response
            .json()
            .await
            .map_err(|err| format!("响应解析失败 {err}"))?;

        Ok(SearchResponse::from_hits(Self::ID, parsed.into_hits()))
    }
}

// ── 豆包搜索（火山引擎 SearchInfinity）Custom 版 ────────────────────────────────
// ⚠️ 该接口鉴权/业务失败**一律回 HTTP 200**，错误藏在响应体的 ResponseMetadata.Error，
// 失败时 Result 为 null。只看 HTTP 状态码会把失败当成空结果，进而诱发模型编造。

struct DoubaoBackend {
    api_key: String,
    endpoint: String,
}

impl DoubaoBackend {
    const ID: &'static str = "doubao";
    const DEFAULT_ENDPOINT: &'static str = "https://open.feedcoopapi.com/search_api/web_search";
}

#[derive(Deserialize)]
struct DoubaoResponse {
    #[serde(rename = "ResponseMetadata", default)]
    metadata: DoubaoMetadata,
    #[serde(rename = "Result")]
    result: Option<DoubaoResult>,
}

#[derive(Deserialize, Default)]
struct DoubaoMetadata {
    #[serde(rename = "Error")]
    error: Option<DoubaoError>,
}

#[derive(Deserialize)]
struct DoubaoError {
    #[serde(rename = "CodeN", default)]
    code: i64,
    #[serde(rename = "Message", default)]
    message: String,
}

#[derive(Deserialize)]
struct DoubaoResult {
    #[serde(rename = "WebResults", default)]
    web_results: Vec<DoubaoWebItem>,
}

#[derive(Deserialize)]
struct DoubaoWebItem {
    #[serde(rename = "Title", default)]
    title: String,
    #[serde(rename = "Url", default)]
    url: String,
    /// 官方标注 `Summary` 适合喂大模型；`Snippet` 明确不建议用于大模型场景，故不取。
    #[serde(rename = "Summary", default)]
    summary: String,
    #[serde(rename = "PublishTime")]
    publish_time: Option<String>,
    #[serde(rename = "RankScore")]
    rank_score: Option<f64>,
}

#[async_trait::async_trait]
impl SearchBackend for DoubaoBackend {
    fn id(&self) -> &'static str {
        Self::ID
    }

    async fn search(&self, query: &str, count: usize) -> Result<SearchResponse, String> {
        // Query 上限 100 字符，超长由服务端截断；这里先截断以免触发参数错误。
        let query: String = query.chars().take(100).collect();
        let body = serde_json::json!({
            "Query": query,
            "SearchType": "web",
            "Count": count.clamp(1, 50),
            "Filter": { "NeedContent": true, "NeedUrl": true },
        });
        let response = build_reqwest_client()
            .post(&self.endpoint)
            .bearer_auth(&self.api_key)
            .json(&body)
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|err| format!("请求失败 {}", err.without_url()))?;

        let status = response.status();
        let parsed: DoubaoResponse = response
            .json()
            .await
            .map_err(|err| format!("HTTP {status} 响应解析失败 {err}"))?;

        if let Some(error) = parsed.metadata.error {
            return Err(format!("{} ({})", error.message, error.code));
        }
        let Some(result) = parsed.result else {
            return Err("响应无 Result（服务端未返回结果）".to_string());
        };

        let hits = result
            .web_results
            .into_iter()
            .filter(|item| !item.url.is_empty())
            .map(|item| SearchHit {
                title: item.title,
                url: item.url,
                snippet: item.summary,
                published_at: item.publish_time,
                score: item.rank_score,
                source: Self::ID,
            })
            .collect();
        Ok(SearchResponse::from_hits(Self::ID, hits))
    }
}

fn truncate(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    text.chars().take(max).collect::<String>() + "…"
}

#[cfg(test)]
#[path = "backend_tests.rs"]
mod tests;
