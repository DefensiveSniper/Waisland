use anyhow::Context;
use pretty_assertions::assert_eq;
use serde_json::Value;
use std::path::Path;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_thread_store::InMemoryThreadStore;
use wiremock::MockServer;

mod account;
mod analytics;
mod attestation;
mod client_metadata;
#[cfg(unix)]
mod compaction;
mod config_rpc;
#[cfg(unix)]
mod dynamic_tools;
mod experimental_api;
mod experimental_feature_list;
mod hooks_list;
mod initialize;
mod island_tools;
mod mcp_resource;
mod mcp_server_elicitation;
mod mcp_server_status;
mod mcp_tool;
mod memory_reset;
mod model_list;
mod output_schema;
mod permission_profile_list;
mod plan_item;
mod request_permissions;
mod request_user_input;
mod review;
mod safety_check_downgrade;
mod skills_list;
mod thread_archive;
mod thread_fork;
mod thread_inject_items;
mod thread_list;
mod thread_loaded_list;
mod thread_memory_mode_set;
mod thread_metadata_update;
mod thread_read;
mod thread_resume;
mod thread_rollback;
mod thread_settings_update;
mod thread_shell_command;
mod thread_start;
mod thread_status;
mod thread_unarchive;
mod thread_unsubscribe;
mod turn_interrupt;
mod turn_start;
mod turn_start_zsh_fork;
mod turn_steer;
mod web_search;

fn create_config_toml(codex_home: &Path, server_uri: &str) -> std::io::Result<()> {
    write_mock_config(codex_home, server_uri, "")
}

fn create_sqlite_config_toml(codex_home: &Path, server_uri: &str) -> std::io::Result<()> {
    write_mock_config(
        codex_home,
        server_uri,
        "suppress_unstable_features_warning = true\n\n[features]\nsqlite = true\n",
    )
}

fn create_config_toml_with_thread_store(codex_home: &Path, store_id: &str) -> std::io::Result<()> {
    let settings =
        format!("experimental_thread_store = {{ type = \"in_memory\", id = \"{store_id}\" }}\n");
    write_mock_config(codex_home, "http://127.0.0.1:1", &settings)
}

fn write_mock_config(codex_home: &Path, server_uri: &str, settings: &str) -> std::io::Result<()> {
    std::fs::write(
        codex_home.join("config.toml"),
        format!(
            r#"
model = "mock-model"
approval_policy = "never"
sandbox_mode = "read-only"

model_provider = "mock_provider"
{settings}
[model_providers.mock_provider]
name = "Mock provider for test"
base_url = "{server_uri}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
"#
        ),
    )
}

struct InMemoryThreadStoreId {
    store_id: String,
}

impl Drop for InMemoryThreadStoreId {
    fn drop(&mut self) {
        InMemoryThreadStore::remove_id(&self.store_id);
    }
}

fn assert_paths_match_on_disk(actual: &Path, expected: &Path) -> std::io::Result<()> {
    let actual = actual.canonicalize()?;
    let expected = expected.canonicalize()?;
    assert_eq!(actual, expected);
    Ok(())
}

async fn responses_bodies(server: &MockServer) -> anyhow::Result<Vec<Value>> {
    let requests = server
        .received_requests()
        .await
        .context("failed to fetch received requests")?;

    requests
        .into_iter()
        .filter(|req| req.url.path().ends_with("/responses"))
        .map(|req| {
            req.body_json::<Value>()
                .context("request body should be JSON")
        })
        .collect()
}

fn function_call_output_payload(body: &Value, call_id: &str) -> Option<FunctionCallOutputPayload> {
    function_call_output_raw_output(body, call_id)
        .and_then(|output| serde_json::from_value(output).ok())
}

fn function_call_output_raw_output(body: &Value, call_id: &str) -> Option<Value> {
    body.get("input")
        .and_then(Value::as_array)
        .and_then(|items| {
            items.iter().find(|item| {
                item.get("type").and_then(Value::as_str) == Some("function_call_output")
                    && item.get("call_id").and_then(Value::as_str) == Some(call_id)
            })
        })
        .and_then(|item| item.get("output"))
        .cloned()
}
