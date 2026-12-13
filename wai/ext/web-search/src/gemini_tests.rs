use std::collections::HashMap;

use http::HeaderMap;
use http::HeaderValue;
use pretty_assertions::assert_eq;
use serde_json::json;
use wai_api::AuthProvider;
use wai_login::AuthManager;
use wai_login::CodexAuth;
use wai_model_provider::create_model_provider;
use wai_model_provider_info::ModelProviderInfo;
use wai_model_provider_info::WireApi;
use wiremock::Mock;
use wiremock::MockServer;
use wiremock::ResponseTemplate;
use wiremock::matchers::body_partial_json;
use wiremock::matchers::header;
use wiremock::matchers::method;
use wiremock::matchers::path;
use wiremock::matchers::query_param;

use super::*;

struct StaticBearerAuth(&'static str);

impl AuthProvider for StaticBearerAuth {
    fn add_auth_headers(&self, headers: &mut HeaderMap) {
        if let Ok(value) = HeaderValue::from_str(&format!("Bearer {}", self.0)) {
            headers.insert(http::header::AUTHORIZATION, value);
        }
    }
}

#[test]
fn protocol_routing_prefers_responses_except_on_google_native_endpoints() {
    assert!(prefers_responses_search(
        WireApi::Responses,
        "http://127.0.0.1:8317/v1"
    ));
    assert!(prefers_responses_search(
        WireApi::Responses,
        "https://gateway.example.com/v1"
    ));
    assert!(!prefers_responses_search(
        WireApi::Responses,
        "https://generativelanguage.googleapis.com/v1beta/openai"
    ));
    assert!(!prefers_responses_search(
        WireApi::Responses,
        "https://aiplatform.googleapis.com/v1beta"
    ));
    assert!(!prefers_responses_search(
        WireApi::Responses,
        "https://proxy.example.com/v1beta"
    ));
    assert!(!prefers_responses_search(
        WireApi::Chat,
        "http://127.0.0.1:8317/v1"
    ));
}

#[test]
fn candidate_models_strip_thinking_suffix_first_and_append_deduped_light_fallbacks() {
    assert_eq!(
        candidate_search_models("gemini-4-neon-xhigh"),
        vec![
            "gemini-4-neon".to_string(),
            "gemini-4-neon-xhigh".to_string(),
            "gemini-3.5-flash-lite".to_string(),
            "gemini-3.1-flash-lite".to_string(),
        ]
    );
    assert_eq!(
        candidate_search_models("google/gemini-2.5-pro-high"),
        vec![
            "google/gemini-2.5-pro".to_string(),
            "google/gemini-2.5-pro-high".to_string(),
            "gemini-3.5-flash-lite".to_string(),
            "gemini-3.1-flash-lite".to_string(),
        ]
    );
    assert_eq!(
        candidate_search_models("gemini-3.5-flash-lite"),
        vec![
            "gemini-3.5-flash-lite".to_string(),
            "gemini-3.1-flash-lite".to_string(),
        ]
    );
    assert_eq!(
        candidate_search_models("gemini-2.5-flash-lite"),
        vec![
            "gemini-2.5-flash-lite".to_string(),
            "gemini-3.5-flash-lite".to_string(),
            "gemini-3.1-flash-lite".to_string(),
        ]
    );
}

#[test]
fn resolved_model_cache_honors_ttl_and_invalidation() {
    let key = make_cache_key("http://127.0.0.1:8317/v1/", "gemini-4-neon-xhigh");
    let t0 = Instant::now();
    put_cached_search_model_at(key.clone(), "gemini-3.5-flash-lite", t0);

    assert_eq!(
        get_cached_search_model_at(&key, t0 + Duration::from_secs(60)).as_deref(),
        Some("gemini-3.5-flash-lite")
    );
    assert_eq!(
        get_cached_search_model_at(&key, t0 + RESOLVED_MODEL_CACHE_TTL + Duration::from_secs(1)),
        None
    );

    put_cached_search_model_at(key.clone(), "gemini-3.5-flash-lite", t0);
    invalidate_cached_search_model(&key);
    assert_eq!(get_cached_search_model_at(&key, t0), None);
}

#[test]
fn stream_url_normalizes_official_openai_compat_and_gateway_bases() {
    assert_eq!(
        gemini_stream_url(
            "https://generativelanguage.googleapis.com/v1beta/openai/",
            "models/gemini-3-flash-preview",
            None,
        ),
        Ok(
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash-preview:streamGenerateContent?alt=sse"
                .to_string()
        )
    );
    assert_eq!(
        gemini_stream_url(
            "https://gateway.example.com/v1",
            "google/gemini-2.5-pro",
            Some(&HashMap::from([(
                "quotaUser".to_string(),
                "dev".to_string()
            )])),
        ),
        Ok(
            "https://gateway.example.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse&quotaUser=dev"
                .to_string()
        )
    );
    assert_eq!(
        gemini_stream_url("https://proxy.example.com", "gemini-3.1-pro-preview", None),
        Ok(
            "https://proxy.example.com/v1beta/models/gemini-3.1-pro-preview:streamGenerateContent?alt=sse"
                .to_string()
        )
    );
}

#[test]
fn request_headers_rewrite_api_key_to_x_goog_api_key_and_preserve_oauth() {
    let mut base = HeaderMap::new();
    base.insert("x-custom", HeaderValue::from_static("ok"));

    let api_key_headers = gemini_request_headers(&base, &StaticBearerAuth("AIzaSyDummyKey"));
    assert_eq!(
        api_key_headers
            .get("x-goog-api-key")
            .and_then(|v| v.to_str().ok()),
        Some("AIzaSyDummyKey")
    );
    assert!(api_key_headers.get(http::header::AUTHORIZATION).is_none());
    assert_eq!(
        api_key_headers
            .get("x-custom")
            .and_then(|v| v.to_str().ok()),
        Some("ok")
    );

    let oauth_headers = gemini_request_headers(&HeaderMap::new(), &StaticBearerAuth("ya29.token"));
    assert_eq!(
        oauth_headers
            .get(http::header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok()),
        Some("Bearer ya29.token")
    );
    assert!(oauth_headers.get("x-goog-api-key").is_none());
}

#[test]
fn responses_sse_deduplicates_messages_and_maps_char_citations() {
    let sentence_1 = "Gemini 4 Neon 已正式发布。";
    let sentence_2 = "原生联网检索延迟大幅下降。";
    let full_text = format!("{sentence_1}{sentence_2}");
    let s1_chars = sentence_1.chars().count();
    let total_chars = full_text.chars().count();

    let ws_done = json!({
        "type": "response.output_item.done",
        "item": {
            "id": "ws_1",
            "type": "web_search_call",
            "status": "completed",
            "action": {
                "type": "search",
                "query": "gemini 4 neon",
                "queries": ["gemini 4 neon", "gemini 4 search latency"],
                "sources": [
                    { "type": "url", "url": "https://blog.google/neon" },
                    { "type": "url", "url": "https://ai.google.dev/search" }
                ]
            }
        }
    });
    let delta_1 = json!({
        "type": "response.output_text.delta",
        "item_id": "msg_1",
        "delta": sentence_1
    });
    let delta_2 = json!({
        "type": "response.output_text.delta",
        "item_id": "msg_1",
        "delta": sentence_2
    });
    let msg_done = json!({
        "type": "response.output_item.done",
        "item": {
            "id": "msg_1",
            "type": "message",
            "role": "assistant",
            "content": [{
                "type": "output_text",
                "text": full_text,
                "annotations": [
                    {
                        "type": "url_citation",
                        "url": "https://blog.google/neon",
                        "title": "Google Blog",
                        "start_index": 0,
                        "end_index": s1_chars
                    },
                    {
                        "type": "url_citation",
                        "url": "https://ai.google.dev/search",
                        "title": "Google AI Docs",
                        "start_index": s1_chars,
                        "end_index": total_chars
                    }
                ]
            }]
        }
    });
    let completed = json!({
        "type": "response.completed",
        "response": {
            "id": "resp_1",
            "output": [ws_done["item"], msg_done["item"]]
        }
    });

    let sse = format!(
        "data: {ws_done}\n\ndata: {delta_1}\n\ndata: {delta_2}\n\ndata: {msg_done}\n\ndata: {completed}\n\ndata: [DONE]\n"
    );
    let outcome = parse_responses_search_body(&sse, 8).expect("应成功解析 Responses SSE");
    assert_eq!(
        outcome.queries,
        vec![
            "gemini 4 neon".to_string(),
            "gemini 4 search latency".to_string()
        ]
    );
    assert_eq!(outcome.hits.len(), 2);
    assert_eq!(outcome.hits[0].title, "Google Blog");
    assert_eq!(outcome.hits[0].url, "https://blog.google/neon");
    assert_eq!(outcome.hits[0].snippet, sentence_1);
    assert_eq!(outcome.hits[0].source, WEB_SEARCH_TOOL_NAME);

    assert_eq!(outcome.hits[1].title, "Google AI Docs");
    assert_eq!(outcome.hits[1].url, "https://ai.google.dev/search");
    assert_eq!(outcome.hits[1].snippet, sentence_2);
    assert_eq!(
        outcome.summary.as_deref(),
        Some("Gemini 4 Neon 已正式发布。[1]原生联网检索延迟大幅下降。[2]")
    );
}

#[test]
fn responses_missing_web_search_call_and_citations_is_rejected() {
    let ungrounded = json!({
        "id": "resp_plain",
        "output": [{
            "id": "msg_1",
            "type": "message",
            "role": "assistant",
            "content": [{
                "type": "output_text",
                "text": "网关剥离了 web_search，仅返回普通对话文本。",
                "annotations": []
            }]
        }]
    });
    let err = parse_responses_search_body(&ungrounded.to_string(), 8)
        .expect_err("无 web_search_call 与引用的响应必须判失败");
    assert!(err.contains("web_search_call"), "{err}");
}

#[test]
fn sse_grounding_metadata_maps_utf8_segments_and_inline_refs() {
    let text = "Gemini 3 支持联网检索。发布于今年秋季。";
    let first_end = "Gemini 3 支持联网检索。".len();
    let second_end = text.len();

    let chunk1 = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [
                    { "text": "内部推理不应进入正文", "thought": true },
                    { "text": "Gemini 3 支持联网检索。" }
                ]
            }
        }]
    });
    let chunk2 = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [{ "text": "发布于今年秋季。" }]
            },
            "groundingMetadata": {
                "webSearchQueries": ["gemini 3 grounding", "gemini 3 release"],
                "groundingChunks": [
                    { "web": { "uri": "https://ai.google.dev/docs", "title": "Google AI Docs" } },
                    { "web": { "uri": "", "title": "空链接应跳过" } },
                    { "web": { "uri": "https://blog.google/gemini", "title": "Google Blog" } }
                ],
                "groundingSupports": [
                    {
                        "segment": { "startIndex": 0, "endIndex": first_end },
                        "groundingChunkIndices": [0],
                        "confidenceScores": [0.94]
                    },
                    {
                        "segment": { "startIndex": first_end, "endIndex": second_end },
                        "groundingChunkIndices": [2],
                        "confidenceScores": [0.88]
                    }
                ]
            }
        }]
    });
    let sse = format!("data: {chunk1}\n\ndata: {chunk2}\n\ndata: [DONE]\n");

    let outcome = parse_gemini_search_body(&sse, 8).expect("应成功解析 SSE grounding");
    assert_eq!(
        outcome.queries,
        vec![
            "gemini 3 grounding".to_string(),
            "gemini 3 release".to_string()
        ]
    );
    assert_eq!(outcome.hits.len(), 2);
    assert_eq!(outcome.hits[0].title, "Google AI Docs");
    assert_eq!(outcome.hits[0].url, "https://ai.google.dev/docs");
    assert_eq!(outcome.hits[0].snippet, "Gemini 3 支持联网检索。");
    assert_eq!(outcome.hits[0].score, Some(0.94));
    assert_eq!(outcome.hits[0].source, WEB_SEARCH_TOOL_NAME);

    assert_eq!(outcome.hits[1].title, "Google Blog");
    assert_eq!(outcome.hits[1].url, "https://blog.google/gemini");
    assert_eq!(outcome.hits[1].snippet, "发布于今年秋季。");
    assert_eq!(
        outcome.summary.as_deref(),
        Some("Gemini 3 支持联网检索。[1]发布于今年秋季。[2]")
    );
}

#[test]
fn missing_grounding_metadata_is_rejected_to_prevent_ungrounded_hallucination() {
    let ungrounded = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [{ "text": "我凭训练记忆回答，但网关其实剥掉了 googleSearch。" }]
            }
        }]
    });
    let err = parse_gemini_search_body(&ungrounded.to_string(), 8)
        .expect_err("无 groundingMetadata 必须判失败");
    assert!(err.contains("groundingMetadata"), "{err}");
}

#[test]
fn empty_grounding_chunks_with_search_queries_maps_to_empty_hits() {
    let empty_search = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [{ "text": "未检索到相关网页。" }]
            },
            "groundingMetadata": {
                "webSearchQueries": ["nonexistent gibberish 999999"],
                "groundingChunks": []
            }
        }]
    });
    let outcome = parse_gemini_search_body(&empty_search.to_string(), 8)
        .expect("执行过检索但无来源应视为空结果而非错误");
    assert!(outcome.hits.is_empty());
    assert_eq!(outcome.queries, vec!["nonexistent gibberish 999999"]);
}

#[tokio::test]
async fn responses_wire_strips_xhigh_suffix_and_sends_dedicated_web_search_envelope() {
    let server = MockServer::start().await;
    let sse_event = json!({
        "type": "response.completed",
        "response": {
            "id": "resp_ag",
            "output": [
                {
                    "id": "ws_1",
                    "type": "web_search_call",
                    "status": "completed",
                    "action": {
                        "type": "search",
                        "query": "rust 2026",
                        "queries": ["rust 2026"],
                        "sources": [{ "type": "url", "url": "https://www.rust-lang.org/news" }]
                    }
                },
                {
                    "id": "msg_1",
                    "type": "message",
                    "role": "assistant",
                    "content": [{
                        "type": "output_text",
                        "text": "Rust 新特性已上线。",
                        "annotations": [{
                            "type": "url_citation",
                            "url": "https://www.rust-lang.org/news",
                            "title": "Rust News",
                            "start_index": 0,
                            "end_index": 12
                        }]
                    }]
                }
            ]
        }
    });

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(header("authorization", "Bearer local-cpa-token"))
        .and(body_partial_json(json!({
            "model": "gemini-4-neon",
            "tools": [{ "type": "web_search" }],
            "reasoning": { "effort": "low" },
            "stream": true
        })))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(format!("data: {sse_event}\n\ndata: [DONE]\n")),
        )
        .expect(1)
        .mount(&server)
        .await;

    let provider_info = ModelProviderInfo {
        name: "CPA".to_string(),
        base_url: Some(format!("{}/v1", server.uri())),
        experimental_bearer_token: Some("local-cpa-token".to_string()),
        wire_api: WireApi::Responses,
        ..Default::default()
    };
    let provider = create_model_provider(provider_info, None);

    let outcome = search_with_gemini(&provider, "gemini-4-neon-xhigh", "rust 2026", 5)
        .await
        .expect("Responses 专用 web_search 请求应成功");
    assert_eq!(outcome.hits.len(), 1);
    assert_eq!(outcome.hits[0].title, "Rust News");
    assert_eq!(outcome.hits[0].url, "https://www.rust-lang.org/news");
    assert_eq!(outcome.hits[0].snippet, "Rust 新特性已上线。");
    assert_eq!(outcome.hits[0].source, WEB_SEARCH_TOOL_NAME);
}

#[tokio::test]
async fn responses_wire_retries_raw_suffixed_model_when_base_model_returns_404() {
    let server = MockServer::start().await;
    let sse_event = json!({
        "type": "response.completed",
        "response": {
            "id": "resp_static",
            "output": [{
                "id": "ws_1",
                "type": "web_search_call",
                "status": "completed",
                "action": {
                    "type": "search",
                    "query": "kotlin",
                    "sources": [{ "type": "url", "url": "https://kotlinlang.org" }]
                }
            }]
        }
    });

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon" })))
        .respond_with(
            ResponseTemplate::new(404)
                .set_body_json(json!({ "error": { "message": "model not found" } })),
        )
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon-xhigh" })))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_string(format!("data: {sse_event}\n\ndata: [DONE]\n")),
        )
        .expect(1)
        .mount(&server)
        .await;

    let provider_info = ModelProviderInfo {
        name: "StaticAliasGateway".to_string(),
        base_url: Some(format!("{}/v1", server.uri())),
        wire_api: WireApi::Responses,
        ..Default::default()
    };
    let provider = create_model_provider(provider_info, None);

    let outcome = search_with_gemini(&provider, "gemini-4-neon-xhigh", "kotlin", 5)
        .await
        .expect("静态别名网关回退原模型名后应成功");
    assert_eq!(outcome.hits.len(), 1);
    assert_eq!(outcome.hits[0].url, "https://kotlinlang.org");
    assert_eq!(outcome.hits[0].title, "kotlinlang.org");
}

#[tokio::test]
async fn end_to_end_gemini_search_unwraps_grounding_redirect_url() {
    let server = MockServer::start().await;
    let redirect_url = format!("{}/grounding-api-redirect/opaque-token", server.uri());

    Mock::given(method("HEAD"))
        .and(path("/grounding-api-redirect/opaque-token"))
        .respond_with(
            ResponseTemplate::new(302)
                .insert_header("location", "https://developer.apple.com/documentation"),
        )
        .expect(1)
        .mount(&server)
        .await;

    let sse_chunk = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [{ "text": "Apple 文档给出了最新说明。" }]
            },
            "groundingMetadata": {
                "webSearchQueries": ["apple developer docs"],
                "groundingChunks": [{
                    "web": {
                        "uri": redirect_url,
                        "title": ""
                    }
                }]
            }
        }]
    });

    Mock::given(method("POST"))
        .and(path(
            "/v1beta/models/gemini-3-flash-preview:streamGenerateContent",
        ))
        .and(query_param("alt", "sse"))
        .and(header("x-goog-api-key", "gemini-secret"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(format!("data: {sse_chunk}\n\ndata: [DONE]\n")),
        )
        .expect(1)
        .mount(&server)
        .await;

    let provider_info = ModelProviderInfo {
        name: "Local".to_string(),
        base_url: Some(format!("{}/v1beta/openai", server.uri())),
        experimental_bearer_token: Some("gemini-secret".to_string()),
        wire_api: WireApi::Chat,
        ..Default::default()
    };
    let provider = create_model_provider(
        provider_info,
        Some(AuthManager::from_auth_for_testing(CodexAuth::from_api_key(
            "unused-fallback",
        ))),
    );

    let outcome = search_with_gemini(&provider, "gemini-3-flash-preview", "apple docs", 5)
        .await
        .expect("端到端 Gemini 搜索应成功");
    assert_eq!(outcome.hits.len(), 1);
    assert_eq!(outcome.hits[0].url, "https://developer.apple.com/documentation");
    assert_eq!(outcome.hits[0].title, "developer.apple.com");
    assert_eq!(outcome.hits[0].snippet, "Apple 文档给出了最新说明。");
}

#[tokio::test]
async fn cpa_antigravity_falls_back_past_400_and_sse_error_to_flash_lite_with_cache_and_invalidation()
{
    let server = MockServer::start().await;
    let base_url = format!("{}/v1", server.uri());

    let malformed_sse = format!(
        "event: error\ndata: {}\n\n",
        json!({
            "type": "error",
            "error": {
                "type": "server_error",
                "code": "internal_server_error",
                "message": "upstream returned zero output with finishReason MALFORMED_FUNCTION_CALL"
            }
        })
    );
    let flash_lite_ok = json!({
        "type": "response.completed",
        "response": {
            "id": "resp_flash_lite",
            "output": [
                {
                    "id": "ws_fl",
                    "type": "web_search_call",
                    "status": "completed",
                    "action": {
                        "type": "search",
                        "query": "2026 AI 动态",
                        "queries": ["2026 AI 动态", "Google Gemini latest"],
                        "sources": [{ "type": "url", "url": "https://ai.google.dev/gemini" }]
                    }
                },
                {
                    "id": "msg_fl",
                    "type": "message",
                    "role": "assistant",
                    "content": [{
                        "type": "output_text",
                        "text": "Gemini 搜索已跑通。",
                        "annotations": [{
                            "type": "url_citation",
                            "url": "https://ai.google.dev/gemini",
                            "title": "Google AI",
                            "start_index": 0,
                            "end_index": 13
                        }]
                    }]
                }
            ]
        }
    });

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon" })))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": { "message": "unknown provider for model gemini-4-neon" }
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon-xhigh" })))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(malformed_sse.clone()),
        )
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-3.5-flash-lite" })))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(format!("data: {flash_lite_ok}\n\ndata: [DONE]\n")),
        )
        .expect(2)
        .mount(&server)
        .await;

    let provider = create_model_provider(
        ModelProviderInfo {
            name: "LocalCPA".to_string(),
            base_url: Some(base_url.clone()),
            wire_api: WireApi::Responses,
            ..Default::default()
        },
        None,
    );

    let first = search_with_gemini(&provider, "gemini-4-neon-xhigh", "2026 AI 动态", 5)
        .await
        .expect("首次调用应跨过 400 与 SSE MALFORMED_FUNCTION_CALL 回退到 gemini-3.5-flash-lite");
    assert_eq!(first.hits.len(), 1);
    assert_eq!(first.hits[0].url, "https://ai.google.dev/gemini");
    assert_eq!(first.hits[0].title, "Google AI");
    assert_eq!(first.hits[0].source, WEB_SEARCH_TOOL_NAME);

    let second = search_with_gemini(&provider, "gemini-4-neon-xhigh", "第二次查询", 5)
        .await
        .expect("二次调用应直接命中缓存的 gemini-3.5-flash-lite");
    assert_eq!(second.hits.len(), 1);
    server.verify().await;

    server.reset().await;
    let fallback_31_ok = json!({
        "type": "response.completed",
        "response": {
            "id": "resp_31",
            "output": [{
                "id": "ws_31",
                "type": "web_search_call",
                "status": "completed",
                "action": {
                    "type": "search",
                    "query": "第三次查询",
                    "sources": [{ "type": "url", "url": "https://blog.google/fallback" }]
                }
            }]
        }
    });

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-3.5-flash-lite" })))
        .respond_with(ResponseTemplate::new(404).set_body_json(json!({
            "error": { "message": "gemini-3.5-flash-lite retired" }
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon" })))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": { "message": "unknown provider for model gemini-4-neon" }
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-4-neon-xhigh" })))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(malformed_sse),
        )
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_partial_json(json!({ "model": "gemini-3.1-flash-lite" })))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "text/event-stream")
                .set_body_string(format!("data: {fallback_31_ok}\n\ndata: [DONE]\n")),
        )
        .expect(1)
        .mount(&server)
        .await;

    let third = search_with_gemini(&provider, "gemini-4-neon-xhigh", "第三次查询", 5)
        .await
        .expect("缓存模型失效后应清除旧缓存并继续回退到 gemini-3.1-flash-lite");
    assert_eq!(third.hits[0].url, "https://blog.google/fallback");
    assert_eq!(
        get_cached_search_model_at(
            &make_cache_key(&base_url, "gemini-4-neon-xhigh"),
            Instant::now()
        )
        .as_deref(),
        Some("gemini-3.1-flash-lite")
    );
}

#[tokio::test]
async fn auth_and_rate_limit_statuses_fail_fast_without_iterating_candidates() {
    for status_code in [401_u16, 403_u16, 429_u16] {
        let server = MockServer::start().await;

        Mock::given(method("POST"))
            .and(path("/v1/responses"))
            .and(body_partial_json(json!({ "model": "gemini-4-neon" })))
            .respond_with(ResponseTemplate::new(status_code).set_body_json(json!({
                "error": { "message": format!("fast fail {status_code}") }
            })))
            .expect(1)
            .mount(&server)
            .await;

        Mock::given(method("POST"))
            .and(path("/v1/responses"))
            .and(body_partial_json(json!({ "model": "gemini-3.5-flash-lite" })))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;

        let provider = create_model_provider(
            ModelProviderInfo {
                name: "FastFailGateway".to_string(),
                base_url: Some(format!("{}/v1", server.uri())),
                wire_api: WireApi::Responses,
                ..Default::default()
            },
            None,
        );

        let err = search_with_gemini(&provider, "gemini-4-neon-xhigh", "test", 5)
            .await
            .expect_err("鉴权与限流错误必须立即返回");
        assert!(err.contains(&status_code.to_string()), "{err}");
        server.verify().await;
    }
}

#[test]
fn google_search_body_matches_gemini_v1beta_contract() {
    let body = build_google_search_body("latest rust release");
    assert_eq!(
        body,
        json!({
            "contents": [{
                "role": "user",
                "parts": [{ "text": "latest rust release" }]
            }],
            "tools": [{ "google_search": {} }]
        })
    );
}

#[test]
fn google_generate_content_url_normalizes_endpoints_and_appends_key() {
    assert_eq!(
        gemini_generate_content_url(
            "https://generativelanguage.googleapis.com",
            "gemini-3.5-flash-lite",
            "AIzaTestKey",
        ),
        Ok(
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent?key=AIzaTestKey"
                .to_string()
        )
    );
    assert_eq!(
        gemini_generate_content_url(
            "https://proxy.example.com/v1beta/",
            "models/gemini-3.5-flash-lite",
            "k123",
        ),
        Ok(
            "https://proxy.example.com/v1beta/models/gemini-3.5-flash-lite:generateContent?key=k123"
                .to_string()
        )
    );
}

#[tokio::test]
async fn google_direct_search_parses_summary_dedups_sources_and_resolves_redirects() {
    let server = MockServer::start().await;
    let redirect_url = format!("{}/grounding-api-redirect/token1", server.uri());

    Mock::given(method("HEAD"))
        .and(path("/grounding-api-redirect/token1"))
        .respond_with(
            ResponseTemplate::new(302).insert_header("location", "https://blog.rust-lang.org/1.90"),
        )
        .expect(1)
        .mount(&server)
        .await;

    let response_json = json!({
        "candidates": [{
            "content": {
                "role": "model",
                "parts": [
                    { "text": "Rust 1.90 已发布。" },
                    { "text": "包含全新编译优化。" }
                ]
            },
            "groundingMetadata": {
                "webSearchQueries": ["rust 1.90 release", "rust changelog"],
                "groundingChunks": [
                    { "web": { "uri": redirect_url, "title": "Rust Blog" } },
                    { "web": { "uri": redirect_url, "title": "Rust Blog Duplicate" } },
                    { "web": { "uri": "https://releases.rs", "title": "Releases.rs" } }
                ],
                "groundingSupports": [
                    {
                        "segment": { "text": "Rust 1.90 已发布。" },
                        "groundingChunkIndices": [0, 1],
                        "confidenceScores": [0.91, 0.95]
                    },
                    {
                        "segment": { "text": "包含全新编译优化。" },
                        "groundingChunkIndices": [2],
                        "confidenceScores": [0.87]
                    }
                ]
            }
        }]
    });

    Mock::given(method("POST"))
        .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
        .and(query_param("key", "secret-key-xyz"))
        .and(body_partial_json(json!({
            "contents": [{ "role": "user", "parts": [{ "text": "rust 1.90" }] }],
            "tools": [{ "google_search": {} }]
        })))
        .respond_with(ResponseTemplate::new(200).set_body_json(response_json))
        .expect(1)
        .mount(&server)
        .await;

    let outcome = search_with_gemini_api_key(
        &server.uri(),
        "secret-key-xyz",
        "gemini-3.5-flash-lite",
        "rust 1.90",
        8,
    )
    .await
    .expect("直连 Gemini Search grounding 应成功");

    assert_eq!(
        outcome.queries,
        vec!["rust 1.90 release".to_string(), "rust changelog".to_string()]
    );
    assert_eq!(outcome.hits.len(), 2, "重复 URI 应去重");
    assert_eq!(outcome.hits[0].title, "Rust Blog");
    assert_eq!(outcome.hits[0].url, "https://blog.rust-lang.org/1.90");
    assert_eq!(outcome.hits[0].snippet, "Rust 1.90 已发布。");
    assert_eq!(outcome.hits[0].score, Some(0.95));
    assert_eq!(outcome.hits[0].source, GOOGLE_PROVIDER_ID);
    assert_eq!(outcome.hits[1].title, "Releases.rs");
    assert_eq!(outcome.hits[1].url, "https://releases.rs");
    assert_eq!(outcome.hits[1].source, GOOGLE_PROVIDER_ID);
    assert!(
        outcome
            .summary
            .as_deref()
            .is_some_and(|s| s.contains("Rust 1.90 已发布。"))
    );
    server.verify().await;
}

#[tokio::test]
async fn google_direct_search_formats_429_and_401_403_errors_without_leaking_key() {
    let secret = "AIzaSuperSecretKey9999";

    let server_429 = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
        .respond_with(ResponseTemplate::new(429).set_body_json(json!({
            "error": { "message": format!("Resource exhausted for key {secret}") }
        })))
        .mount(&server_429)
        .await;
    let err_429 = search_with_gemini_api_key(
        &server_429.uri(),
        secret,
        "gemini-3.5-flash-lite",
        "q",
        5,
    )
    .await
    .expect_err("429 应报错");
    assert!(err_429.contains("Google 搜索今日 1500 次额度已用尽"), "{err_429}");
    assert!(!err_429.contains(secret), "错误文案不得泄露 API Key: {err_429}");

    for status in [401_u16, 403_u16] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
            .respond_with(ResponseTemplate::new(status).set_body_json(json!({
                "error": { "message": format!("API key {secret} not valid") }
            })))
            .mount(&server)
            .await;
        let err = search_with_gemini_api_key(
            &server.uri(),
            secret,
            "gemini-3.5-flash-lite",
            "q",
            5,
        )
        .await
        .expect_err("401/403 应报错");
        assert!(err.contains("Google API Key"), "{err}");
        assert!(err.contains(&status.to_string()), "{err}");
        assert!(!err.contains(secret), "错误文案不得泄露 API Key: {err}");
    }
}
