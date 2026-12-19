use clap::Parser;
use wai_app_server::AppServerRuntimeOptions;
use wai_app_server::run_main_with_runtime_options;
use wai_arg0::Arg0DispatchPaths;
use wai_arg0::arg0_dispatch_or_else;
use wai_config::LoaderOverrides;
use wai_protocol::protocol::SessionSource;
use wai_utils_cli::CliConfigOverrides;
use std::path::PathBuf;

#[derive(Debug, Parser)]
#[command(version)]
struct AppServerArgs {
    #[command(flatten)]
    config_overrides: CliConfigOverrides,

    /// Session source used to derive product restrictions and metadata.
    #[arg(
        long = "session-source",
        value_name = "SOURCE",
        default_value = "vscode",
        value_parser = SessionSource::from_startup_arg
    )]
    session_source: SessionSource,

    /// Fail if config.toml contains unknown configuration fields.
    #[arg(long = "strict-config", default_value_t = false)]
    strict_config: bool,
}

fn main() -> anyhow::Result<()> {
    arg0_dispatch_or_else(|arg0_paths: Arg0DispatchPaths| async move {
        let AppServerArgs {
            config_overrides,
            session_source,
            strict_config,
        } = AppServerArgs::parse();
        // 仅调试构建允许集成测试通过环境变量隔离系统托管配置。
        let loader_overrides = if disable_managed_config_from_debug_env() {
            LoaderOverrides::without_managed_config_for_tests()
        } else {
            managed_config_path_from_debug_env()
                .map(LoaderOverrides::with_managed_config_path_for_tests)
                .unwrap_or_default()
        };
        let runtime_options = AppServerRuntimeOptions::default();

        run_main_with_runtime_options(
            arg0_paths,
            config_overrides,
            loader_overrides,
            strict_config,
            session_source,
            runtime_options,
        )
        .await?;
        Ok(())
    })
}

fn disable_managed_config_from_debug_env() -> bool {
    #[cfg(debug_assertions)]
    {
        if let Ok(value) = std::env::var("WAI_APP_SERVER_DISABLE_MANAGED_CONFIG") {
            return matches!(value.as_str(), "1" | "true" | "TRUE" | "yes" | "YES");
        }
    }

    false
}

fn managed_config_path_from_debug_env() -> Option<PathBuf> {
    #[cfg(debug_assertions)]
    {
        if let Ok(value) = std::env::var("WAI_APP_SERVER_MANAGED_CONFIG_PATH") {
            return if value.is_empty() {
                None
            } else {
                Some(PathBuf::from(value))
            };
        }
    }

    None
}

#[cfg(test)]
#[path = "main_tests.rs"]
mod tests;
