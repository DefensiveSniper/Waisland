// Aggregates all former standalone integration tests as modules.
use ctor::ctor;
use wai_apply_patch::WAI_CORE_APPLY_PATCH_ARG1;
use wai_exec_server::WAI_FS_HELPER_ARG1;
use wai_test_binary_support::TestBinaryDispatchGuard;
use wai_test_binary_support::TestBinaryDispatchMode;
use wai_test_binary_support::configure_test_binary_dispatch;

// This code runs before any other tests are run.
// It allows the test binary to behave like codex and dispatch to apply_patch
// based on the arg0.
// NOTE: this doesn't work on ARM
#[ctor]
pub static WAI_ALIASES_TEMP_DIR: Option<TestBinaryDispatchGuard> = {
    configure_test_binary_dispatch("wai-core-tests", |_exe_name, argv1| {
        if argv1 == Some(WAI_CORE_APPLY_PATCH_ARG1) {
            return TestBinaryDispatchMode::DispatchArg0Only;
        }
        if argv1 == Some(WAI_FS_HELPER_ARG1) {
            return TestBinaryDispatchMode::DispatchArg0Only;
        }
        TestBinaryDispatchMode::InstallAliases
    })
};

#[cfg(not(target_os = "windows"))]
mod abort_tasks;
mod additional_context;
mod agent_jobs;
mod agent_websocket;
mod agents_md;
mod apply_patch_cli;
#[cfg(not(target_os = "windows"))]
mod approvals;
mod client;
mod client_websockets;
mod code_mode;
mod collaboration_instructions;
mod compact;
mod compact_resume_fork;
mod exec;
mod exec_policy;
mod fork_thread;
mod git_info;
mod hierarchical_agents;
#[cfg(not(target_os = "windows"))]
mod hooks;
#[cfg(not(target_os = "windows"))]
mod hooks_mcp;
mod image_rollout;
mod items;
mod json_result;
mod mcp_turn_metadata;
mod model_overrides;
mod model_runtime_selectors;
mod model_switching;
mod model_visible_layout;
mod override_updates;
mod pending_input;
mod permissions_messages;
mod personality_migration;
mod prompt_caching;
mod prompt_debug_tests;
mod quota_exceeded;
#[cfg(not(target_os = "windows"))]
mod request_permissions;
#[cfg(not(target_os = "windows"))]
mod request_permissions_tool;
mod request_user_input;
mod resume;
mod review;
mod rmcp_client;
mod rollout_list_find;
mod safety_check_downgrade;
mod search_tool;
mod shell_command;
mod shell_serialization;
mod shell_snapshot;
mod skill_approval;
mod skills;
mod sqlite_state;
mod stream_error_allows_next_turn;
mod stream_no_completed;
mod subagent_notifications;
mod tool_harness;
mod tool_parallelism;
mod tools;
mod truncation;
mod turn_state;
mod unified_exec;
mod user_notification;
mod user_shell_cmd;
mod view_image;
mod web_search;
mod websocket_fallback;
