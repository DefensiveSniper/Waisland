use std::collections::HashMap;
use std::sync::Arc;

use crate::SkillsManager;
use crate::agent::AgentControl;
use crate::attestation::AttestationProvider;
use crate::client::ModelClient;
use crate::config::NetworkProxyAuditMetadata;
use crate::config::StartedNetworkProxy;
use crate::exec_policy::ExecPolicyManager;
use crate::guardian::GuardianRejection;
use crate::guardian::GuardianRejectionCircuitBreaker;
use crate::mcp::McpManager;
use crate::tools::code_mode::CodeModeService;
use crate::tools::network_approval::NetworkApprovalService;
use crate::tools::sandboxing::ApprovalStore;
use crate::unified_exec::UnifiedExecProcessManager;
use arc_swap::ArcSwap;
use arc_swap::ArcSwapOption;
use std::path::PathBuf;
use tokio::runtime::Handle;
use tokio::sync::Mutex;
use tokio::sync::RwLock;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use wai_analytics::AnalyticsEventsClient;
use wai_exec_server::EnvironmentManager;
use wai_extension_api::ExtensionData;
use wai_extension_api::ExtensionRegistry;
use wai_hooks::Hooks;
use wai_login::AuthManager;
use wai_mcp::McpConnectionManager;
use wai_models_manager::manager::SharedModelsManager;
use wai_rollout::state_db::StateDbHandle;
use wai_rollout_trace::ThreadTraceContext;
use wai_thread_store::LiveThread;
use wai_thread_store::ThreadStore;

pub(crate) struct SessionServices {
    pub(crate) mcp_connection_manager: Arc<RwLock<McpConnectionManager>>,
    /// 子智能体共用父会话的 MCP 连接(同进程):非持有者不启动、不刷新、不关闭这组连接。
    pub(crate) owns_mcp_connections: bool,
    pub(crate) mcp_startup_cancellation_token: Mutex<CancellationToken>,
    pub(crate) unified_exec_manager: UnifiedExecProcessManager,
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) shell_zsh_path: Option<PathBuf>,
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) main_execve_wrapper_exe: Option<PathBuf>,
    pub(crate) analytics_events_client: AnalyticsEventsClient,
    pub(crate) hooks: ArcSwap<Hooks>,
    pub(crate) rollout_thread_trace: ThreadTraceContext,
    pub(crate) user_shell: Arc<crate::shell::Shell>,
    pub(crate) shell_snapshot_tx: watch::Sender<Option<Arc<crate::shell_snapshot::ShellSnapshot>>>,
    pub(crate) show_raw_agent_reasoning: bool,
    pub(crate) exec_policy: Arc<ExecPolicyManager>,
    pub(crate) auth_manager: Arc<AuthManager>,
    pub(crate) models_manager: SharedModelsManager,
    pub(crate) tool_approvals: Mutex<ApprovalStore>,
    pub(crate) guardian_rejections: Mutex<HashMap<String, GuardianRejection>>,
    pub(crate) guardian_rejection_circuit_breaker: Mutex<GuardianRejectionCircuitBreaker>,
    pub(crate) runtime_handle: Handle,
    pub(crate) skills_manager: Arc<SkillsManager>,
    pub(crate) mcp_manager: Arc<McpManager>,
    pub(crate) extensions: Arc<ExtensionRegistry<crate::config::Config>>,
    pub(crate) session_extension_data: ExtensionData,
    pub(crate) thread_extension_data: ExtensionData,
    pub(crate) agent_control: AgentControl,
    pub(crate) network_proxy: ArcSwapOption<StartedNetworkProxy>,
    pub(crate) network_proxy_audit_metadata: NetworkProxyAuditMetadata,
    pub(crate) managed_network_requirements_configured: bool,
    pub(crate) network_approval: Arc<NetworkApprovalService>,
    pub(crate) state_db: Option<StateDbHandle>,
    pub(crate) live_thread: Option<LiveThread>,
    pub(crate) thread_store: Arc<dyn ThreadStore>,
    pub(crate) attestation_provider: Option<Arc<dyn AttestationProvider>>,
    /// Session-scoped model client shared across turns.
    pub(crate) model_client: ModelClient,
    pub(crate) code_mode_service: CodeModeService,
    /// 未决 request_user_input 计数;exec/wait 返回前等它清零,防模型拿回控制权时
    /// 用户还面对悬空审批卡。
    pub(crate) user_input_gate: std::sync::Arc<UserInputGate>,
    /// Shared process-level environment registry. Sessions carry an `Arc` handle so they can pass
    /// the same manager through child-thread spawn paths without reconstructing it.
    pub(crate) environment_manager: Arc<EnvironmentManager>,
}

/// 未决用户输入门:计数经 RAII guard 增减,panic/取消都不会漏减。
pub(crate) struct UserInputGate {
    pending: std::sync::Mutex<usize>,
    notify: tokio::sync::Notify,
}

impl UserInputGate {
    pub(crate) fn new() -> Self {
        Self {
            pending: std::sync::Mutex::new(0),
            notify: tokio::sync::Notify::new(),
        }
    }

    pub(crate) fn enter(&self) -> UserInputGateGuard<'_> {
        if let Ok(mut n) = self.pending.lock() {
            *n += 1;
        }
        UserInputGateGuard(self)
    }

    pub(crate) async fn wait_until_clear(&self) {
        loop {
            let notified = self.notify.notified();
            if self.pending.lock().map(|n| *n == 0).unwrap_or(true) {
                return;
            }
            notified.await;
        }
    }
}

pub(crate) struct UserInputGateGuard<'a>(&'a UserInputGate);

impl Drop for UserInputGateGuard<'_> {
    fn drop(&mut self) {
        if let Ok(mut n) = self.0.pending.lock() {
            *n = n.saturating_sub(1);
            if *n == 0 {
                self.0.notify.notify_waiters();
            }
        }
    }
}

#[cfg(test)]
mod user_input_gate_tests {
    use super::UserInputGate;

    #[tokio::test]
    async fn wait_until_clear_blocks_while_pending() {
        let gate = std::sync::Arc::new(UserInputGate::new());
        gate.wait_until_clear().await;

        let guard = gate.enter();
        let waiter = {
            let gate = std::sync::Arc::clone(&gate);
            tokio::spawn(async move { gate.wait_until_clear().await })
        };
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        assert!(!waiter.is_finished());
        drop(guard);
        tokio::time::timeout(std::time::Duration::from_secs(1), waiter)
            .await
            .expect("gate should open after guard drop")
            .expect("waiter task should join");
    }

    #[tokio::test]
    async fn nested_guards_require_all_drops() {
        let gate = UserInputGate::new();
        let g1 = gate.enter();
        let g2 = gate.enter();
        drop(g1);
        let pending = tokio::time::timeout(
            std::time::Duration::from_millis(30),
            gate.wait_until_clear(),
        )
        .await;
        assert!(pending.is_err(), "one guard still held");
        drop(g2);
        gate.wait_until_clear().await;
    }
}
