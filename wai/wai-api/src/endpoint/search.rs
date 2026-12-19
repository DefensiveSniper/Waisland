use crate::auth::SharedAuthProvider;
use crate::endpoint::session::EndpointSession;
use crate::error::ApiError;
use crate::provider::Provider;
use crate::search::SearchRequest;
use crate::search::SearchResponse;
use wai_client::HttpTransport;
use wai_client::RequestTelemetry;
use http::HeaderMap;
use http::Method;
use serde_json::to_value;
use std::sync::Arc;

pub struct SearchClient<T: HttpTransport> {
    session: EndpointSession<T>,
}

impl<T: HttpTransport> SearchClient<T> {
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

    fn path() -> &'static str {
        "alpha/search"
    }

    pub async fn search(
        &self,
        request: &SearchRequest,
        extra_headers: HeaderMap,
    ) -> Result<SearchResponse, ApiError> {
        let body = to_value(request)
            .map_err(|e| ApiError::Stream(format!("failed to encode search request: {e}")))?;
        let resp = self
            .session
            .execute(Method::POST, Self::path(), extra_headers, Some(body))
            .await?;
        serde_json::from_slice(&resp.body)
            .map_err(|e| ApiError::Stream(format!("failed to decode search response: {e}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::endpoint::test_support::CapturingTransport;
    use crate::endpoint::test_support::DummyAuth;
    use crate::endpoint::test_support::provider;
    use crate::search::AllowedCaller;
    use crate::search::ApproximateLocation;
    use crate::search::LocationType;
    use crate::search::OpenOperation;
    use crate::search::SearchCommands;
    use crate::search::SearchContextSize;
    use crate::search::SearchFilters;
    use crate::search::SearchImageSettings;
    use crate::search::SearchInput;
    use crate::search::SearchQuery;
    use crate::search::SearchSettings;
    use wai_client::RequestBody;
    use wai_protocol::models::ContentItem;
    use wai_protocol::models::ResponseItem;
    use pretty_assertions::assert_eq;
    use serde_json::json;

    #[tokio::test]
    async fn search_posts_typed_request_and_parses_encrypted_output() {
        let transport = CapturingTransport::new(
            serde_json::to_vec(&json!({"encrypted_output": "ciphertext"}))
                .expect("serialize response"),
        );
        let client = SearchClient::new(
            transport.clone(),
            provider("https://example.com/v1"),
            Arc::new(DummyAuth),
        );

        let response = client
            .search(
                &SearchRequest {
                    id: "search-session".to_string(),
                    model: "gpt-test".to_string(),
                    reasoning: None,
                    input: Some(SearchInput::Items(vec![ResponseItem::Message {
                        id: None,
                        role: "user".to_string(),
                        content: vec![
                            ContentItem::InputText {
                                text: "find this".to_string(),
                            },
                            ContentItem::InputImage {
                                image_url: "https://example.com/image.png".to_string(),
                                detail: None,
                            },
                        ],
                        phase: None,
                    }])),
                    commands: Some(SearchCommands {
                        search_query: Some(vec![SearchQuery {
                            q: "OpenAI news".to_string(),
                            recency: Some(7),
                            domains: Some(vec!["openai.com".to_string()]),
                        }]),
                        open: Some(vec![OpenOperation {
                            ref_id: "https://openai.com".to_string(),
                            lineno: Some(12),
                        }]),
                        ..Default::default()
                    }),
                    settings: Some(SearchSettings {
                        user_location: Some(ApproximateLocation {
                            r#type: LocationType::Approximate,
                            country: Some("US".to_string()),
                            region: None,
                            city: Some("San Francisco".to_string()),
                            timezone: None,
                        }),
                        search_context_size: Some(SearchContextSize::Low),
                        filters: Some(SearchFilters {
                            allowed_domains: Some(vec!["openai.com".to_string()]),
                            blocked_domains: Some(vec!["example.com".to_string()]),
                        }),
                        image_settings: Some(SearchImageSettings {
                            max_results: Some(4),
                            caption: Some(true),
                        }),
                        allowed_callers: Some(vec![AllowedCaller::Direct]),
                        external_web_access: Some(true),
                    }),
                    max_output_tokens: Some(2500),
                },
                HeaderMap::new(),
            )
            .await
            .expect("search request should succeed");

        assert_eq!(
            response,
            SearchResponse {
                encrypted_output: "ciphertext".to_string(),
            }
        );

        let request = transport.captured_request();
        let body = request
            .body
            .as_ref()
            .and_then(RequestBody::json)
            .expect("request body should be JSON");
        assert_eq!(
            body,
            &json!({
                "id": "search-session",
                "model": "gpt-test",
                "input": [{
                    "type": "message",
                    "role": "user",
                    "content": [
                        {"type": "input_text", "text": "find this"},
                        {
                            "type": "input_image",
                            "image_url": "https://example.com/image.png"
                        }
                    ]
                }],
                "commands": {
                    "search_query": [{
                        "q": "OpenAI news",
                        "recency": 7,
                        "domains": ["openai.com"]
                    }],
                    "open": [{"ref_id": "https://openai.com", "lineno": 12}]
                },
                "settings": {
                    "user_location": {
                        "type": "approximate",
                        "country": "US",
                        "city": "San Francisco"
                    },
                    "search_context_size": "low",
                    "filters": {
                        "allowed_domains": ["openai.com"],
                        "blocked_domains": ["example.com"]
                    },
                    "image_settings": {"max_results": 4, "caption": true},
                    "allowed_callers": ["direct"],
                    "external_web_access": true
                },
                "max_output_tokens": 2500
            })
        );
    }
}
