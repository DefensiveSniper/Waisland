//! Implements the MultiAgentV2 collaboration tool surface.

use crate::agent::AgentStatus;
use crate::agent::agent_resolver::resolve_agent_target;
use crate::function_tool::FunctionCallError;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::handlers::multi_agents_common::*;
use crate::tools::handlers::parse_arguments;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value as JsonValue;
use wai_protocol::AgentPath;
use wai_protocol::models::ResponseInputItem;
use wai_protocol::openai_models::ReasoningEffort;
use wai_protocol::protocol::CollabAgentInteractionBeginEvent;
use wai_protocol::protocol::CollabAgentInteractionEndEvent;
use wai_protocol::protocol::CollabAgentSpawnBeginEvent;
use wai_protocol::protocol::CollabAgentSpawnEndEvent;
use wai_protocol::protocol::CollabCloseBeginEvent;
use wai_protocol::protocol::CollabCloseEndEvent;
use wai_protocol::protocol::CollabWaitingBeginEvent;
use wai_protocol::protocol::CollabWaitingEndEvent;
use wai_protocol::protocol::InterAgentCommunication;
use wai_protocol::user_input::UserInput;
use wai_tools::ToolName;

pub(crate) use close_agent::Handler as CloseAgentHandler;
pub(crate) use followup_task::Handler as FollowupTaskHandler;
pub(crate) use list_agents::Handler as ListAgentsHandler;
pub(crate) use send_message::Handler as SendMessageHandler;
pub(crate) use spawn::Handler as SpawnAgentHandler;
pub(crate) use wait::Handler as WaitAgentHandler;

mod close_agent;
mod followup_task;
mod list_agents;
mod message_tool;
mod send_message;
mod spawn;
pub(crate) mod wait;

pub(super) fn communication_from_tool_message(
    author: AgentPath,
    recipient: AgentPath,
    message: String,
) -> InterAgentCommunication {
    // Tool message args are plain text across all providers; store in `content` directly.
    InterAgentCommunication::new(
        author,
        recipient,
        Vec::new(),
        message,
        /*trigger_turn*/ true,
    )
}
