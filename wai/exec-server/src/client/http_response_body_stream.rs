//! Byte-stream type exposed by the `HttpClient` capability for response bodies.

use std::pin::Pin;

use bytes::Bytes;
use futures::StreamExt;
use reqwest::Response;

use crate::client::ExecServerError;

/// Request-scoped stream of body chunks for an HTTP response.
///
/// The initial `http/request` call returns status and headers; this stream then
/// yields the body until EOF or a terminal transport error.
pub struct HttpResponseBodyStream {
    body: Pin<Box<dyn futures::Stream<Item = Result<Bytes, reqwest::Error>> + Send>>,
}

impl HttpResponseBodyStream {
    pub(super) fn local(response: Response) -> Self {
        Self {
            body: Box::pin(response.bytes_stream()),
        }
    }

    /// Receives the next response-body chunk, returning `Ok(None)` at EOF.
    pub async fn recv(&mut self) -> Result<Option<Vec<u8>>, ExecServerError> {
        match self.body.next().await {
            Some(Ok(bytes)) => Ok(Some(bytes.to_vec())),
            Some(Err(error)) => Err(ExecServerError::HttpRequest(error.to_string())),
            None => Ok(None),
        }
    }
}
