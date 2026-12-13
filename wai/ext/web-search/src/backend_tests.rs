//! 后端解析与调度的回归测试。
//!
//! 重点锁死「失败绝不能退化成空结果」——豆包接口鉴权/业务失败一律回 HTTP 200，
//! 若把它当空结果，模型就会以为"搜过了但没找到"进而编造答案（本项目的事故根因）。

use super::*;
use pretty_assertions::assert_eq;

/// 豆包失败响应（HTTP 200 + Result:null + ResponseMetadata.Error）必须解析为错误。
#[test]
fn doubao_error_in_http_200_body_is_parsed_as_failure() {
    let body = serde_json::json!({
        "ResponseMetadata": {
            "RequestId": "x",
            "Error": { "CodeN": 700901, "Code": "invalid_api_key", "Message": "invalid api key" }
        },
        "Result": null
    });
    let parsed: DoubaoResponse = serde_json::from_value(body).expect("可解析");
    let error = parsed.metadata.error.expect("必须识别出错误");
    assert_eq!(error.code, 700901);
    assert_eq!(error.message, "invalid api key");
    assert!(parsed.result.is_none());
}

/// 正常响应取 Summary 而非 Snippet（官方明确 Snippet 不适合喂大模型）。
#[test]
fn doubao_success_maps_summary_not_snippet() {
    let body = serde_json::json!({
        "ResponseMetadata": { "RequestId": "x" },
        "Result": {
            "ResultCount": 1,
            "WebResults": [{
                "Title": "标题", "Url": "https://example.com",
                "Snippet": "不该被采用的短摘要",
                "Summary": "应当被采用的相关摘要",
                "PublishTime": "2026-05-18T04:57:10+08:00",
                "RankScore": 0.42
            }]
        }
    });
    let parsed: DoubaoResponse = serde_json::from_value(body).expect("可解析");
    let item = &parsed.result.expect("有结果").web_results[0];
    assert_eq!(item.summary, "应当被采用的相关摘要");
    assert_eq!(item.rank_score, Some(0.42));
}

#[test]
fn brave_maps_grounding_documents() {
    let body = serde_json::json!({
        "grounding": {
            "generic": [
                { "title": "T", "url": "https://a.com", "snippets": ["s1", "s2"] },
                { "title": "无 URL 应被丢弃", "url": "", "snippets": [] }
            ]
        }
    });
    let parsed: BraveResponse = serde_json::from_value(body).expect("可解析");
    let hits = parsed.into_hits();
    assert_eq!(hits.len(), 1, "无 URL 的条目应被丢弃");
    assert_eq!(hits[0].snippet, "s1\ns2");
}

/// `/v1/web/search` 是所有套餐都含的端点（`/llm/context` 需单独订阅，未订阅回
/// 400 OPTION_NOT_IN_PLAN）。两种响应形态必须都能解析，否则换端点就得改代码。
#[test]
fn brave_maps_plain_web_search_results() {
    let body = serde_json::json!({
        "web": { "results": [
            { "title": "T", "url": "https://a.com", "description": "d", "page_age": "2026-07-01" },
            { "title": "无 URL", "url": "", "description": "" }
        ]}
    });
    let hits = serde_json::from_value::<BraveResponse>(body)
        .expect("可解析")
        .into_hits();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].snippet, "d");
    assert_eq!(hits[0].published_at.as_deref(), Some("2026-07-01"));
}

struct StubBackend {
    id: &'static str,
    outcome: Result<SearchResponse, String>,
}

#[async_trait::async_trait]
impl SearchBackend for StubBackend {
    fn id(&self) -> &'static str {
        self.id
    }
    async fn search(&self, _query: &str, _count: usize) -> Result<SearchResponse, String> {
        self.outcome.clone()
    }
}

fn hit(url: &str) -> SearchHit {
    SearchHit {
        title: "t".into(),
        url: url.into(),
        snippet: "s".into(),
        published_at: None,
        score: None,
        source: "stub",
    }
}

#[test]
fn default_provider_order_places_google_first_then_brave_and_doubao() {
    let backends = configured_backends_from(|key| match key {
        "WAI_WEB_SEARCH_GOOGLE_KEY" => Some("google-k".to_string()),
        "WAI_WEB_SEARCH_BRAVE_KEY" => Some("brave-k".to_string()),
        "WAI_WEB_SEARCH_DOUBAO_KEY" => Some("doubao-k".to_string()),
        _ => None,
    });
    let ids: Vec<&str> = backends.iter().map(|b| b.id()).collect();
    assert_eq!(ids, vec!["google", "brave", "doubao"]);
}

#[test]
fn custom_provider_order_is_honored_and_deduplicated() {
    let backends = configured_backends_from(|key| match key {
        "WAI_WEB_SEARCH_PROVIDERS" => Some("brave, google, doubao, google".to_string()),
        "WAI_WEB_SEARCH_GOOGLE_KEY" => Some("google-k".to_string()),
        "WAI_WEB_SEARCH_BRAVE_KEY" => Some("brave-k".to_string()),
        "WAI_WEB_SEARCH_DOUBAO_KEY" => Some("doubao-k".to_string()),
        _ => None,
    });
    let ids: Vec<&str> = backends.iter().map(|b| b.id()).collect();
    assert_eq!(ids, vec!["brave", "google", "doubao"]);
}

#[test]
fn only_google_key_configured_assembles_google_backend_only() {
    let backends = configured_backends_from(|key| match key {
        "WAI_WEB_SEARCH_GOOGLE_KEY" => Some("google-k".to_string()),
        _ => None,
    });
    let ids: Vec<&str> = backends.iter().map(|b| b.id()).collect();
    assert_eq!(ids, vec!["google"]);
}

#[tokio::test]
async fn dispatch_falls_back_to_next_provider_on_failure() {
    let backends: Vec<Arc<dyn SearchBackend>> = vec![
        Arc::new(StubBackend {
            id: "first",
            outcome: Err("boom".into()),
        }),
        Arc::new(StubBackend {
            id: "second",
            outcome: Ok(SearchResponse::from_hits("second", vec![hit("https://ok.com")])),
        }),
    ];
    let resp = run_search(&backends, "q", 5).await.expect("应回退成功");
    assert_eq!(resp.provider, Some("second"));
    assert_eq!(resp.hits.len(), 1);
    assert_eq!(resp.hits[0].url, "https://ok.com");
}

/// 全部失败时必须返回错误，且错误里要逐个列出各 provider 的原因。
#[tokio::test]
async fn dispatch_reports_every_provider_failure() {
    let backends: Vec<Arc<dyn SearchBackend>> = vec![
        Arc::new(StubBackend {
            id: "first",
            outcome: Err("key 无效".into()),
        }),
        Arc::new(StubBackend {
            id: "second",
            outcome: Err("限流".into()),
        }),
    ];
    let err = run_search(&backends, "q", 5).await.expect_err("应失败");
    assert!(err.contains("first: key 无效"), "{err}");
    assert!(err.contains("second: 限流"), "{err}");
}

/// 全部「成功但零结果」是 Ok(空)，与「搜索失败」严格区分。
#[tokio::test]
async fn dispatch_treats_all_empty_as_success_with_no_hits() {
    let backends: Vec<Arc<dyn SearchBackend>> = vec![Arc::new(StubBackend {
        id: "only",
        outcome: Ok(SearchResponse::default()),
    })];
    let resp = run_search(&backends, "q", 5).await.expect("零结果不是失败");
    assert!(resp.hits.is_empty());
}

#[tokio::test]
async fn google_429_rate_limit_falls_back_to_next_provider() {
    use wiremock::Mock;
    use wiremock::MockServer;
    use wiremock::ResponseTemplate;
    use wiremock::matchers::method;
    use wiremock::matchers::path;

    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
        .respond_with(ResponseTemplate::new(429).set_body_string("quota exceeded"))
        .expect(1)
        .mount(&server)
        .await;

    let backends: Vec<Arc<dyn SearchBackend>> = vec![
        Arc::new(GeminiBackend {
            api_key: "secret-google-key".to_string(),
            endpoint: server.uri(),
            model: GeminiBackend::DEFAULT_MODEL.to_string(),
        }),
        Arc::new(StubBackend {
            id: "brave",
            outcome: Ok(SearchResponse::from_hits(
                "brave",
                vec![SearchHit {
                    title: "Brave Hit".into(),
                    url: "https://brave.example".into(),
                    snippet: "fallback".into(),
                    published_at: None,
                    score: None,
                    source: "brave",
                }],
            )),
        }),
    ];

    let resp = run_search(&backends, "rust", 5)
        .await
        .expect("Google 429 时应自动回退到下一个 provider");
    assert_eq!(resp.provider, Some("brave"));
    assert_eq!(resp.hits[0].url, "https://brave.example");
}
