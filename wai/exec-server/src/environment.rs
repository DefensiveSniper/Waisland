use std::sync::Arc;

use crate::ExecServerRuntimePaths;
use crate::ExecutorFileSystem;
use crate::HttpClient;
use crate::client::http_client::ReqwestHttpClient;
use crate::local_file_system::LocalFileSystem;
use crate::local_process::LocalProcess;
use crate::process::ExecBackend;
use crate::protocol::EnvironmentInfo;
use crate::protocol::ShellInfo;
use wai_shell_command::shell_detect::DetectedShell;

/// Owns the execution/filesystem environment available to the runtime.
///
/// Waisland only ever executes on the user's own machine, so the manager holds
/// at most one environment. `default_environment().is_some()` remains the
/// signal for model-facing shell/filesystem tool availability.
#[derive(Debug)]
pub struct EnvironmentManager {
    local_environment: Option<Arc<Environment>>,
}

pub const LOCAL_ENVIRONMENT_ID: &str = "local";

impl EnvironmentManager {
    /// Builds a test-only manager without configured sandbox helper paths.
    pub fn default_for_tests() -> Self {
        Self {
            local_environment: Some(Arc::new(Environment::default_for_tests())),
        }
    }

    /// Builds a manager with no execution environment, which withholds the
    /// shell/filesystem tools from the model.
    pub fn without_environments() -> Self {
        Self {
            local_environment: None,
        }
    }

    /// Builds a manager over the local machine, using the runtime paths needed
    /// to spawn filesystem sandbox helpers.
    pub fn local(local_runtime_paths: ExecServerRuntimePaths) -> Self {
        Self {
            local_environment: Some(Arc::new(Environment::local(local_runtime_paths))),
        }
    }

    /// Returns the default environment instance.
    pub fn default_environment(&self) -> Option<Arc<Environment>> {
        self.local_environment.as_ref().map(Arc::clone)
    }

    /// Returns the id of the default environment.
    pub fn default_environment_id(&self) -> Option<&str> {
        self.local_environment
            .as_ref()
            .map(|_| LOCAL_ENVIRONMENT_ID)
    }

    /// Returns the ordered environment ids used for new thread startup.
    pub fn default_environment_ids(&self) -> Vec<String> {
        self.default_environment_id()
            .map(|environment_id| vec![environment_id.to_string()])
            .unwrap_or_default()
    }

    /// Returns the local environment instance when one is configured.
    pub fn try_local_environment(&self) -> Option<Arc<Environment>> {
        self.local_environment.as_ref().map(Arc::clone)
    }

    /// Returns a named environment instance.
    pub fn get_environment(&self, environment_id: &str) -> Option<Arc<Environment>> {
        (environment_id == LOCAL_ENVIRONMENT_ID)
            .then(|| self.local_environment.as_ref().map(Arc::clone))
            .flatten()
    }
}

/// Concrete execution/filesystem environment selected for a session.
///
/// This bundles the local execution backends together with the runtime paths
/// used by filesystem helpers.
#[derive(Clone)]
pub struct Environment {
    exec_backend: Arc<dyn ExecBackend>,
    filesystem: Arc<dyn ExecutorFileSystem>,
    http_client: Arc<dyn HttpClient>,
    local_runtime_paths: Option<ExecServerRuntimePaths>,
}

impl std::fmt::Debug for Environment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Environment").finish_non_exhaustive()
    }
}

impl Environment {
    /// Builds a test-only environment without configured sandbox helper paths.
    pub fn default_for_tests() -> Self {
        Self {
            exec_backend: Arc::new(LocalProcess::default()),
            filesystem: Arc::new(LocalFileSystem::unsandboxed()),
            http_client: Arc::new(ReqwestHttpClient),
            local_runtime_paths: None,
        }
    }

    pub fn local(local_runtime_paths: ExecServerRuntimePaths) -> Self {
        Self {
            exec_backend: Arc::new(LocalProcess::default()),
            filesystem: Arc::new(LocalFileSystem::with_runtime_paths(
                local_runtime_paths.clone(),
            )),
            http_client: Arc::new(ReqwestHttpClient),
            local_runtime_paths: Some(local_runtime_paths),
        }
    }

    pub fn local_runtime_paths(&self) -> Option<&ExecServerRuntimePaths> {
        self.local_runtime_paths.as_ref()
    }

    /// Returns environment information for the selected execution environment.
    pub fn info(&self) -> EnvironmentInfo {
        EnvironmentInfo::local()
    }

    pub fn get_exec_backend(&self) -> Arc<dyn ExecBackend> {
        Arc::clone(&self.exec_backend)
    }

    pub fn get_http_client(&self) -> Arc<dyn HttpClient> {
        Arc::clone(&self.http_client)
    }

    pub fn get_filesystem(&self) -> Arc<dyn ExecutorFileSystem> {
        Arc::clone(&self.filesystem)
    }
}

impl EnvironmentInfo {
    pub(crate) fn local() -> Self {
        Self {
            shell: wai_shell_command::shell_detect::default_user_shell().into(),
        }
    }
}

impl From<DetectedShell> for ShellInfo {
    fn from(shell: DetectedShell) -> Self {
        Self {
            name: shell.name().to_string(),
            path: shell.shell_path.to_string_lossy().into_owned(),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::EnvironmentManager;
    use super::LOCAL_ENVIRONMENT_ID;
    use crate::ExecServerRuntimePaths;
    use pretty_assertions::assert_eq;

    fn test_runtime_paths() -> ExecServerRuntimePaths {
        ExecServerRuntimePaths::new(
            std::env::current_exe().expect("current exe"),
            /*codex_linux_sandbox_exe*/ None,
        )
        .expect("runtime paths")
    }

    #[test]
    fn local_manager_exposes_the_local_environment() {
        let manager = EnvironmentManager::local(test_runtime_paths());

        let environment = manager.default_environment().expect("default environment");
        assert_eq!(manager.default_environment_id(), Some(LOCAL_ENVIRONMENT_ID));
        assert_eq!(
            manager.default_environment_ids(),
            vec![LOCAL_ENVIRONMENT_ID.to_string()]
        );
        assert!(Arc::ptr_eq(
            &environment,
            &manager
                .get_environment(LOCAL_ENVIRONMENT_ID)
                .expect("local environment")
        ));
        assert!(Arc::ptr_eq(
            &environment,
            &manager.try_local_environment().expect("local environment")
        ));
    }

}
