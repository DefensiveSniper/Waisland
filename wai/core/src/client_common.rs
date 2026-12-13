use futures::Stream;
use serde_json::Value;
use std::pin::Pin;
use std::task::Context;
use std::task::Poll;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
pub use wai_api::ResponseEvent;
use wai_config::types::Personality;
use wai_protocol::error::Result;
use wai_protocol::models::BaseInstructions;
use wai_protocol::models::ContentItem;
use wai_protocol::models::ResponseItem;
use wai_protocol::protocol::InterAgentCommunication;
use wai_protocol::protocol::format_agent_message_text;
use wai_tools::ToolSpec;

/// API request payload for a single model turn
#[derive(Debug, Clone)]
pub struct Prompt {
    /// Conversation context input items.
    pub input: Vec<ResponseItem>,

    /// Tools available to the model, including additional tools sourced from
    /// external MCP servers.
    pub(crate) tools: Vec<ToolSpec>,

    /// Whether parallel tool calls are permitted for this prompt.
    pub(crate) parallel_tool_calls: bool,

    pub base_instructions: BaseInstructions,

    /// Optionally specify the personality of the model.
    pub personality: Option<Personality>,

    /// Optional the output schema for the model's response.
    pub output_schema: Option<Value>,

    /// Whether the Responses API should strictly validate `output_schema`.
    pub output_schema_strict: bool,
}

impl Default for Prompt {
    fn default() -> Self {
        Self {
            input: Vec::new(),
            tools: Vec::new(),
            parallel_tool_calls: false,
            base_instructions: BaseInstructions::default(),
            personality: None,
            output_schema: None,
            output_schema_strict: true,
        }
    }
}

impl Prompt {
    // Convert inter-agent envelopes into plain `user` messages so every wire API delivers them cleanly.
    pub(crate) fn get_formatted_input(&self) -> Vec<ResponseItem> {
        self.input
            .iter()
            .cloned()
            .map(|item| match &item {
                ResponseItem::Message { role, content, .. } if role == "assistant" => {
                    InterAgentCommunication::from_message_content(content)
                        .map(|communication| communication.to_plain_user_message())
                        .unwrap_or(item)
                }
                ResponseItem::AgentMessage {
                    author,
                    recipient,
                    content,
                } => ResponseItem::Message {
                    id: None,
                    role: "user".to_string(),
                    content: vec![ContentItem::InputText {
                        text: format_agent_message_text(author, recipient, content),
                    }],
                    phase: None,
                },
                _ => item,
            })
            .collect()
    }
}

pub struct ResponseStream {
    pub(crate) rx_event: mpsc::Receiver<Result<ResponseEvent>>,
    /// Signals the mapper task that the consumer stopped polling before the
    /// provider stream reached its own terminal event.
    pub(crate) consumer_dropped: CancellationToken,
}

impl Stream for ResponseStream {
    type Item = Result<ResponseEvent>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.rx_event.poll_recv(cx)
    }
}

impl Drop for ResponseStream {
    fn drop(&mut self) {
        self.consumer_dropped.cancel();
    }
}

#[cfg(test)]
#[path = "client_common_tests.rs"]
mod tests;
