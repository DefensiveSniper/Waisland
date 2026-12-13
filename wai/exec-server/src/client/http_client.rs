//! HTTP client capability behind the environment-owned [`crate::HttpClient`]
//! trait: [`ReqwestHttpClient`] runs the request and
//! [`HttpResponseBodyStream`] presents the response body as a byte stream.

#[path = "reqwest_http_client.rs"]
mod reqwest_http_client;
#[path = "http_response_body_stream.rs"]
pub(crate) mod response_body_stream;

pub use reqwest_http_client::ReqwestHttpClient;
pub use response_body_stream::HttpResponseBodyStream;
