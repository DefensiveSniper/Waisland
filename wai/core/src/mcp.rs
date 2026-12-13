use std::collections::HashMap;

use crate::config::Config;
use wai_config::McpServerConfig;
use wai_login::CodexAuth;
use wai_mcp::EffectiveMcpServer;
use wai_mcp::configured_mcp_servers;
use wai_mcp::effective_mcp_servers;

#[derive(Clone, Default)]
pub struct McpManager;

impl McpManager {
    pub fn new() -> Self {
        Self
    }

    pub async fn configured_servers(&self, config: &Config) -> HashMap<String, McpServerConfig> {
        configured_mcp_servers(&config.to_mcp_config())
    }

    pub async fn effective_servers(
        &self,
        config: &Config,
        auth: Option<&CodexAuth>,
    ) -> HashMap<String, EffectiveMcpServer> {
        effective_mcp_servers(&config.to_mcp_config(), auth)
    }
}
