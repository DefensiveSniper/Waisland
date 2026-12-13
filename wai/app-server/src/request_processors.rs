use crate::bespoke_event_handling::apply_bespoke_event_handling;
use crate::bespoke_event_handling::maybe_emit_exec_report_item_completed;
use crate::bespoke_event_handling::maybe_emit_hook_prompt_item_completed;
use crate::config_manager::ConfigManager;
use crate::error_code::INPUT_TOO_LARGE_ERROR_CODE;
use crate::error_code::invalid_params;
use crate::models::supported_models;
use crate::outgoing_message::ConnectionId;
use crate::outgoing_message::ConnectionRequestId;
use crate::outgoing_message::OutgoingMessageSender;
use crate::outgoing_message::RequestContext;
use crate::outgoing_message::ThreadScopedOutgoingMessageSender;
use crate::skills_watcher::SkillsWatcher;
use crate::thread_status::ThreadWatchManager;
use crate::thread_status::resolve_thread_status;
use chrono::Duration as ChronoDuration;
use chrono::SecondsFormat;
use wai_analytics::AnalyticsEventsClient;
use wai_analytics::AnalyticsJsonRpcError;
use wai_analytics::InputError;
use wai_analytics::TurnSteerRequestError;
use wai_app_server_protocol::Account;
use wai_app_server_protocol::AccountLoginCompletedNotification;
use wai_app_server_protocol::AccountUpdatedNotification;
use wai_app_server_protocol::AddCreditsNudgeEmailStatus;
use wai_app_server_protocol::AdditionalContextEntry;
use wai_app_server_protocol::AdditionalContextKind;
use wai_app_server_protocol::AppInfo;
use wai_app_server_protocol::AppListUpdatedNotification;
use wai_app_server_protocol::AppsListParams;
use wai_app_server_protocol::AppsListResponse;
use wai_app_server_protocol::AskForApproval;
use wai_app_server_protocol::AuthMode;
use wai_app_server_protocol::CancelLoginAccountParams;
use wai_app_server_protocol::CancelLoginAccountResponse;
use wai_app_server_protocol::CancelLoginAccountStatus;
use wai_app_server_protocol::ClientInfo;
use wai_app_server_protocol::ClientRequest;
use wai_app_server_protocol::ClientResponsePayload;
use wai_app_server_protocol::CodexErrorInfo;
use wai_app_server_protocol::CollaborationModeListParams;
use wai_app_server_protocol::CollaborationModeListResponse;
use wai_app_server_protocol::ConfigWarningNotification;
use wai_app_server_protocol::ConversationGitInfo;
use wai_app_server_protocol::ConversationSummary;
use wai_app_server_protocol::DynamicToolSpec as ApiDynamicToolSpec;
use wai_app_server_protocol::ExperimentalFeature as ApiExperimentalFeature;
use wai_app_server_protocol::ExperimentalFeatureListParams;
use wai_app_server_protocol::ExperimentalFeatureListResponse;
use wai_app_server_protocol::ExperimentalFeatureStage as ApiExperimentalFeatureStage;
use wai_app_server_protocol::GetAccountParams;
use wai_app_server_protocol::GetAccountRateLimitsResponse;
use wai_app_server_protocol::GetAccountResponse;
use wai_app_server_protocol::GetAccountTokenUsageResponse;
use wai_app_server_protocol::GetAuthStatusParams;
use wai_app_server_protocol::GetAuthStatusResponse;
use wai_app_server_protocol::GetConversationSummaryParams;
use wai_app_server_protocol::GetConversationSummaryResponse;
use wai_app_server_protocol::GitDiffToRemoteParams;
use wai_app_server_protocol::GitDiffToRemoteResponse;
use wai_app_server_protocol::GitInfo as ApiGitInfo;
use wai_app_server_protocol::HookMetadata;
use wai_app_server_protocol::HooksListParams;
use wai_app_server_protocol::HooksListResponse;
use wai_app_server_protocol::InitializeParams;
use wai_app_server_protocol::InitializeResponse;
use wai_app_server_protocol::JSONRPCErrorError;
use wai_app_server_protocol::ListMcpServerStatusParams;
use wai_app_server_protocol::ListMcpServerStatusResponse;
use wai_app_server_protocol::LoginAccountParams;
use wai_app_server_protocol::LoginAccountResponse;
use wai_app_server_protocol::LoginApiKeyParams;
use wai_app_server_protocol::LogoutAccountResponse;
use wai_app_server_protocol::McpResourceReadParams;
use wai_app_server_protocol::McpResourceReadResponse;
use wai_app_server_protocol::McpServerOauthLoginCompletedNotification;
use wai_app_server_protocol::McpServerOauthLoginParams;
use wai_app_server_protocol::McpServerOauthLoginResponse;
use wai_app_server_protocol::McpServerRefreshResponse;
use wai_app_server_protocol::McpServerStatus;
use wai_app_server_protocol::McpServerStatusDetail;
use wai_app_server_protocol::McpServerToolCallParams;
use wai_app_server_protocol::McpServerToolCallResponse;
use wai_app_server_protocol::MemoryResetResponse;
use wai_app_server_protocol::MockExperimentalMethodParams;
use wai_app_server_protocol::MockExperimentalMethodResponse;
use wai_app_server_protocol::ModelListParams;
use wai_app_server_protocol::ModelListResponse;
use wai_app_server_protocol::PermissionProfileListParams;
use wai_app_server_protocol::PermissionProfileListResponse;
use wai_app_server_protocol::PermissionProfileSummary;
use wai_app_server_protocol::RequestId;
use wai_app_server_protocol::ReviewDelivery as ApiReviewDelivery;
use wai_app_server_protocol::ReviewStartParams;
use wai_app_server_protocol::ReviewStartResponse;
use wai_app_server_protocol::ReviewTarget as ApiReviewTarget;
use wai_app_server_protocol::SandboxMode;
use wai_app_server_protocol::SendAddCreditsNudgeEmailParams;
use wai_app_server_protocol::SendAddCreditsNudgeEmailResponse;
use wai_app_server_protocol::ServerNotification;
use wai_app_server_protocol::ServerRequestResolvedNotification;
use wai_app_server_protocol::SkillsConfigWriteParams;
use wai_app_server_protocol::SkillsConfigWriteResponse;
use wai_app_server_protocol::SkillsExtraRootsSetParams;
use wai_app_server_protocol::SkillsExtraRootsSetResponse;
use wai_app_server_protocol::SkillsListParams;
use wai_app_server_protocol::SkillsListResponse;
use wai_app_server_protocol::SortDirection;
use wai_app_server_protocol::Thread;
use wai_app_server_protocol::ThreadApproveGuardianDeniedActionParams;
use wai_app_server_protocol::ThreadApproveGuardianDeniedActionResponse;
use wai_app_server_protocol::ThreadArchiveParams;
use wai_app_server_protocol::ThreadArchiveResponse;
use wai_app_server_protocol::ThreadArchivedNotification;
use wai_app_server_protocol::ThreadBackgroundTerminalStopParams;
use wai_app_server_protocol::ThreadBackgroundTerminalStopResponse;
use wai_app_server_protocol::ThreadBackgroundTerminalsCleanParams;
use wai_app_server_protocol::ThreadBackgroundTerminalsCleanResponse;
use wai_app_server_protocol::ThreadClosedNotification;
use wai_app_server_protocol::ThreadCompactStartParams;
use wai_app_server_protocol::ThreadCompactStartResponse;
use wai_app_server_protocol::ThreadDecrementElicitationParams;
use wai_app_server_protocol::ThreadDecrementElicitationResponse;
use wai_app_server_protocol::ThreadForkParams;
use wai_app_server_protocol::ThreadForkResponse;
use wai_app_server_protocol::ThreadGoal;
use wai_app_server_protocol::ThreadGoalClearParams;
use wai_app_server_protocol::ThreadGoalClearResponse;
use wai_app_server_protocol::ThreadGoalClearedNotification;
use wai_app_server_protocol::ThreadGoalGetParams;
use wai_app_server_protocol::ThreadGoalGetResponse;
use wai_app_server_protocol::ThreadGoalSetParams;
use wai_app_server_protocol::ThreadGoalSetResponse;
use wai_app_server_protocol::ThreadGoalStatus;
use wai_app_server_protocol::ThreadGoalUpdatedNotification;
use wai_app_server_protocol::ThreadHistoryBuilder;
use wai_app_server_protocol::ThreadIncrementElicitationParams;
use wai_app_server_protocol::ThreadIncrementElicitationResponse;
use wai_app_server_protocol::ThreadInjectItemsParams;
use wai_app_server_protocol::ThreadInjectItemsResponse;
use wai_app_server_protocol::ThreadItem;
use wai_app_server_protocol::ThreadListCwdFilter;
use wai_app_server_protocol::ThreadListParams;
use wai_app_server_protocol::ThreadListResponse;
use wai_app_server_protocol::ThreadLoadedListParams;
use wai_app_server_protocol::ThreadLoadedListResponse;
use wai_app_server_protocol::ThreadMemoryModeSetParams;
use wai_app_server_protocol::ThreadMemoryModeSetResponse;
use wai_app_server_protocol::ThreadMetadataGitInfoUpdateParams;
use wai_app_server_protocol::ThreadMetadataUpdateParams;
use wai_app_server_protocol::ThreadMetadataUpdateResponse;
use wai_app_server_protocol::ThreadNameUpdatedNotification;
use wai_app_server_protocol::ThreadReadParams;
use wai_app_server_protocol::ThreadReadResponse;
use wai_app_server_protocol::ThreadResumeInitialTurnsPageParams;
use wai_app_server_protocol::ThreadResumeParams;
use wai_app_server_protocol::ThreadResumeResponse;
use wai_app_server_protocol::ThreadRollbackParams;
use wai_app_server_protocol::ThreadSearchParams;
use wai_app_server_protocol::ThreadSearchResponse;
use wai_app_server_protocol::ThreadSearchResult;
use wai_app_server_protocol::ThreadSetNameParams;
use wai_app_server_protocol::ThreadSetNameResponse;
use wai_app_server_protocol::ThreadSettings;
use wai_app_server_protocol::ThreadSettingsUpdateParams;
use wai_app_server_protocol::ThreadSettingsUpdateResponse;
use wai_app_server_protocol::ThreadShellCommandParams;
use wai_app_server_protocol::ThreadShellCommandResponse;
use wai_app_server_protocol::ThreadSortKey;
use wai_app_server_protocol::ThreadSourceKind;
use wai_app_server_protocol::ThreadStartParams;
use wai_app_server_protocol::ThreadStartResponse;
use wai_app_server_protocol::ThreadStartedNotification;
use wai_app_server_protocol::ThreadStatus;
use wai_app_server_protocol::ThreadTurnsItemsListParams;
use wai_app_server_protocol::ThreadTurnsListParams;
use wai_app_server_protocol::ThreadTurnsListResponse;
use wai_app_server_protocol::ThreadUnarchiveParams;
use wai_app_server_protocol::ThreadUnarchiveResponse;
use wai_app_server_protocol::ThreadUnarchivedNotification;
use wai_app_server_protocol::ThreadUnsubscribeParams;
use wai_app_server_protocol::ThreadUnsubscribeResponse;
use wai_app_server_protocol::ThreadUnsubscribeStatus;
use wai_app_server_protocol::Turn;
use wai_app_server_protocol::TurnEnvironmentParams;
use wai_app_server_protocol::TurnError;
use wai_app_server_protocol::TurnInterruptParams;
use wai_app_server_protocol::TurnInterruptResponse;
use wai_app_server_protocol::TurnItemsView;
use wai_app_server_protocol::TurnStartParams;
use wai_app_server_protocol::TurnStartResponse;
use wai_app_server_protocol::TurnStatus;
use wai_app_server_protocol::TurnSteerParams;
use wai_app_server_protocol::TurnSteerResponse;
use wai_app_server_protocol::UserInput as V2UserInput;
use wai_arg0::Arg0DispatchPaths;
use wai_config::CloudConfigBundleLoadError;
use wai_config::CloudConfigBundleLoadErrorCode;
use wai_config::ConfigLayerStack;
use wai_config::loader::project_trust_key;
use wai_config::types::McpServerTransportConfig;
use wai_core::CodexThread;
use wai_core::CodexThreadSettingsOverrides;
use wai_core::ForkSnapshot;
use wai_core::NewThread;
#[cfg(test)]
use wai_core::SessionMeta;
use wai_core::StartThreadOptions;
use wai_core::SteerInputError;
use wai_core::ThreadConfigSnapshot;
use wai_core::ThreadManager;
use wai_core::config::Config;
use wai_core::config::ConfigOverrides;
use wai_core::config::edit::ConfigEdit;
use wai_core::config::edit::ConfigEditsBuilder;
use wai_core::connectors::AccessibleConnectorsStatus;
use wai_core::path_utils;
#[cfg(test)]
use wai_core::read_head_for_summary;
use wai_exec_server::EnvironmentManager;
use wai_exec_server::LOCAL_FS;
use wai_features::FEATURES;
use wai_features::Feature;
use wai_features::Stage;
use wai_git_utils::git_diff_to_remote;
use wai_git_utils::resolve_root_git_project_for_trust;
use wai_login::AuthManager;
use wai_login::CodexAuth;
use wai_login::login_with_api_key;
use wai_mcp::McpRuntimeContext;
use wai_mcp::McpServerStatusSnapshot;
use wai_mcp::McpSnapshotDetail;
use wai_mcp::collect_mcp_server_status_snapshot_with_detail;
use wai_mcp::discover_supported_scopes;
use wai_mcp::read_mcp_resource as read_mcp_resource_without_thread;
use wai_mcp::resolve_oauth_scopes;
use wai_memories_write::clear_memory_roots_contents;
use wai_model_provider::create_model_provider;
use wai_models_manager::collaboration_mode_presets::builtin_collaboration_mode_presets;
use wai_protocol::ThreadId;
use wai_protocol::config_types::CollaborationMode;
use wai_protocol::config_types::ForcedLoginMethod;
use wai_protocol::config_types::Personality;
use wai_protocol::config_types::ReasoningSummary;
use wai_protocol::config_types::TrustLevel;
use wai_protocol::dynamic_tools::DynamicToolSpec as CoreDynamicToolSpec;
use wai_protocol::error::CodexErr;
use wai_protocol::error::Result as CodexResult;
#[cfg(test)]
use wai_protocol::items::TurnItem;
use wai_protocol::models::BUILT_IN_PERMISSION_PROFILE_DANGER_FULL_ACCESS;
use wai_protocol::models::BUILT_IN_PERMISSION_PROFILE_READ_ONLY;
use wai_protocol::models::BUILT_IN_PERMISSION_PROFILE_WORKSPACE;
use wai_protocol::models::ResponseItem;
use wai_protocol::openai_models::ReasoningEffort;
#[cfg(test)]
use wai_protocol::permissions::FileSystemSandboxPolicy;
use wai_protocol::protocol::AgentStatus;
use wai_protocol::protocol::EventMsg;
#[cfg(test)]
use wai_protocol::protocol::GitInfo as CoreGitInfo;
use wai_protocol::protocol::InitialHistory;
use wai_protocol::protocol::McpAuthStatus as CoreMcpAuthStatus;
use wai_protocol::protocol::Op;
use wai_protocol::protocol::RateLimitSnapshot as CoreRateLimitSnapshot;
use wai_protocol::protocol::ResumedHistory;
use wai_protocol::protocol::ReviewDelivery as CoreReviewDelivery;
use wai_protocol::protocol::ReviewRequest;
use wai_protocol::protocol::ReviewTarget as CoreReviewTarget;
use wai_protocol::protocol::RolloutItem;
use wai_protocol::protocol::SessionConfiguredEvent;
#[cfg(test)]
use wai_protocol::protocol::SessionMetaLine;
use wai_protocol::protocol::TurnEnvironmentSelection;
use wai_protocol::protocol::USER_MESSAGE_BEGIN;
use wai_protocol::user_input::MAX_USER_INPUT_TEXT_CHARS;
use wai_protocol::user_input::UserInput as CoreInputItem;
use wai_rmcp_client::perform_oauth_login_return_url;
use wai_rollout::is_persisted_rollout_item;
use wai_rollout::state_db::StateDbHandle;
use wai_rollout::state_db::reconcile_rollout;
use wai_state::ThreadMetadata;
use wai_thread_store::ArchiveThreadParams as StoreArchiveThreadParams;
use wai_thread_store::GitInfoPatch as StoreGitInfoPatch;
use wai_thread_store::ListThreadsParams as StoreListThreadsParams;
use wai_thread_store::LocalThreadStore;
use wai_thread_store::ReadThreadByRolloutPathParams as StoreReadThreadByRolloutPathParams;
use wai_thread_store::ReadThreadParams as StoreReadThreadParams;
use wai_thread_store::SearchThreadsParams as StoreSearchThreadsParams;
use wai_thread_store::SortDirection as StoreSortDirection;
use wai_thread_store::StoredThread;
use wai_thread_store::ThreadMetadataPatch as StoreThreadMetadataPatch;
use wai_thread_store::ThreadSortKey as StoreThreadSortKey;
use wai_thread_store::ThreadStore;
use wai_thread_store::ThreadStoreError;
use wai_utils_absolute_path::AbsolutePathBuf;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::collections::HashSet;
use std::path::Path;
use std::path::PathBuf;
use std::result::Result;
use std::sync::Arc;
use std::time::Duration;
use std::time::Instant;
use tokio::sync::Mutex;
use tokio::sync::Semaphore;
use tokio::sync::SemaphorePermit;
use tokio::sync::broadcast;
use tokio::sync::oneshot;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use tokio_util::sync::DropGuard;
use tokio_util::task::TaskTracker;
use toml::Value as TomlValue;
use tracing::Instrument;
use tracing::error;
use tracing::info;
use tracing::warn;
use uuid::Uuid;

#[cfg(test)]
use wai_app_server_protocol::ServerRequest;

mod account_processor;
mod apps_processor;
mod catalog_processor;
// ChatGPT 云端侧移除后的本地 connectors 替身;各 processor 经 `use super::*`
// 继续以 `connectors::` 路径调用,签名与无 ChatGPT 登录时的旧行为一致。
mod connectors_local;
use self::connectors_local as connectors;
mod config_processor;
mod git_processor;
mod initialize_processor;
mod mcp_processor;
mod thread_processor;
mod token_usage_replay;
mod turn_processor;

pub(crate) use account_processor::AccountRequestProcessor;
pub(crate) use apps_processor::AppsRequestProcessor;
pub(crate) use catalog_processor::CatalogRequestProcessor;
pub(crate) use config_processor::ConfigRequestProcessor;
pub(crate) use git_processor::GitRequestProcessor;
pub(crate) use initialize_processor::InitializeRequestProcessor;
pub(crate) use mcp_processor::McpRequestProcessor;
pub(crate) use thread_goal_processor::ThreadGoalRequestProcessor;
pub(crate) use thread_processor::ThreadRequestProcessor;
pub(crate) use turn_processor::TurnRequestProcessor;

#[cfg(test)]
use std::io::Error as IoError;
use crate::error_code::internal_error;
use crate::error_code::invalid_request;
use crate::filters::compute_source_filters;
use crate::filters::source_kind_matches;
use crate::thread_state::ConnectionCapabilities;
use crate::thread_state::ThreadListenerCommand;
use crate::thread_state::ThreadState;
use crate::thread_state::ThreadStateManager;
use token_usage_replay::latest_token_usage_turn_id_from_rollout_items;
use token_usage_replay::send_thread_token_usage_update_to_connection;

fn resolve_request_cwd(cwd: Option<PathBuf>) -> Result<Option<AbsolutePathBuf>, JSONRPCErrorError> {
    cwd.map(|cwd| {
        AbsolutePathBuf::relative_to_current_dir(path_utils::normalize_for_native_workdir(cwd))
            .map_err(|err| invalid_request(format!("invalid cwd: {err}")))
    })
    .transpose()
}

fn resolve_runtime_workspace_roots(workspace_roots: Vec<AbsolutePathBuf>) -> Vec<AbsolutePathBuf> {
    let mut resolved_roots = Vec::new();
    for root in workspace_roots {
        if !resolved_roots.iter().any(|existing| existing == &root) {
            resolved_roots.push(root);
        }
    }
    resolved_roots
}

mod config_errors;
mod request_errors;
mod thread_goal_processor;
mod thread_lifecycle;
mod thread_resume_redaction;
mod thread_summary;

use self::config_errors::*;
use self::request_errors::*;
use self::thread_goal_processor::api_thread_goal_from_state;
use self::thread_lifecycle::*;
use self::thread_resume_redaction::*;
use self::thread_summary::*;

pub(crate) use self::thread_lifecycle::populate_thread_turns_from_history;
pub(crate) use self::thread_processor::thread_from_stored_thread;
#[cfg(test)]
pub(crate) use self::thread_summary::read_summary_from_rollout;
#[cfg(test)]
pub(crate) use self::thread_summary::summary_to_thread;
pub(crate) use self::thread_summary::thread_settings_from_config_snapshot;
pub(crate) use self::thread_summary::thread_settings_from_core_snapshot;

pub(crate) fn build_api_turns_from_rollout_items(items: &[RolloutItem]) -> Vec<Turn> {
    let mut builder = ThreadHistoryBuilder::new();
    for item in items {
        if is_persisted_rollout_item(item) {
            builder.handle_rollout_item(item);
        }
    }
    builder.finish()
}
