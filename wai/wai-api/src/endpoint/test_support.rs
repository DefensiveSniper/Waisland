use crate::auth::AuthProvider;
use crate::provider::Provider;
use crate::provider::RetryConfig;
use async_trait::async_trait;
use http::HeaderMap;
use http::StatusCode;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use wai_client::HttpTransport;
use wai_client::Request;
use wai_client::Response;
use wai_client::StreamResponse;
use wai_client::TransportError;

pub(super) struct DummyAuth;

impl AuthProvider for DummyAuth {
    fn add_auth_headers(&self, _headers: &mut HeaderMap) {}
}

#[derive(Clone)]
pub(super) struct CapturingTransport {
    pub(super) headers: HeaderMap,
    last_request: Arc<Mutex<Option<Request>>>,
    response_body: Arc<Vec<u8>>,
}

impl CapturingTransport {
    pub(super) fn new(response_body: Vec<u8>) -> Self {
        Self {
            headers: HeaderMap::new(),
            last_request: Arc::new(Mutex::new(None)),
            response_body: Arc::new(response_body),
        }
    }

    pub(super) fn captured_request(&self) -> Request {
        self.last_request
            .lock()
            .expect("lock request store")
            .clone()
            .expect("request should be captured")
    }
}

#[async_trait]
impl HttpTransport for CapturingTransport {
    async fn execute(&self, req: Request) -> Result<Response, TransportError> {
        *self.last_request.lock().expect("lock request store") = Some(req);
        Ok(Response {
            status: StatusCode::OK,
            headers: self.headers.clone(),
            body: self.response_body.as_ref().clone().into(),
        })
    }

    async fn stream(&self, _req: Request) -> Result<StreamResponse, TransportError> {
        Err(TransportError::Build("stream should not run".to_string()))
    }
}

pub(super) fn provider(base_url: &str) -> Provider {
    Provider {
        name: "test".to_string(),
        base_url: base_url.to_string(),
        query_params: None,
        headers: HeaderMap::new(),
        retry: RetryConfig {
            max_attempts: 1,
            base_delay: Duration::from_millis(1),
            retry_429: false,
            retry_5xx: true,
            retry_transport: true,
        },
        stream_idle_timeout: Duration::from_secs(1),
    }
}
