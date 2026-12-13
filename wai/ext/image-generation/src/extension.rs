use std::sync::Arc;

use wai_core::config::Config;
use wai_extension_api::ConfigContributor;
use wai_extension_api::ExtensionData;
use wai_extension_api::ExtensionRegistryBuilder;
use wai_extension_api::ThreadLifecycleContributor;
use wai_extension_api::ThreadStartInput;
use wai_extension_api::ToolCall;
use wai_extension_api::ToolContributor;
use wai_extension_api::ToolExecutor;
use wai_login::AuthManager;
use wai_model_provider::create_model_provider;
use wai_model_provider_info::ModelProviderInfo;
use wai_utils_absolute_path::AbsolutePathBuf;

use crate::backend::CodexImagesBackend;
use crate::backend::ConfiguredImageBackend;
use crate::tool::ConfiguredImageGenerationTool;
use crate::tool::ImageGenerationTool;

#[derive(Clone)]
struct ImageGenerationExtension {
    auth_manager: Arc<AuthManager>,
}

#[derive(Clone)]
struct ImageGenerationExtensionConfig {
    available: bool,
    provider: ModelProviderInfo,
    codex_home: AbsolutePathBuf,
}

impl From<&Config> for ImageGenerationExtensionConfig {
    fn from(config: &Config) -> Self {
        // 未配独立生图后端时沿用 OpenAI 独占门禁，避免与自带 image_gen 命名空间的网关冲突。
        Self {
            available: config.model_provider.is_openai(),
            provider: config.model_provider.clone(),
            codex_home: config.codex_home.clone(),
        }
    }
}

#[async_trait::async_trait]
impl ThreadLifecycleContributor<Config> for ImageGenerationExtension {
    async fn on_thread_start(&self, input: ThreadStartInput<'_, Config>) {
        input
            .thread_store
            .insert(ImageGenerationExtensionConfig::from(input.config));
    }
}

impl ConfigContributor<Config> for ImageGenerationExtension {
    fn on_config_changed(
        &self,
        _session_store: &ExtensionData,
        thread_store: &ExtensionData,
        _previous_config: &Config,
        new_config: &Config,
    ) {
        thread_store.insert(ImageGenerationExtensionConfig::from(new_config));
    }
}

impl ToolContributor for ImageGenerationExtension {
    fn tools(
        &self,
        _session_store: &ExtensionData,
        thread_store: &ExtensionData,
    ) -> Vec<Arc<dyn ToolExecutor<ToolCall>>> {
        let Some(config) = thread_store.get::<ImageGenerationExtensionConfig>() else {
            return Vec::new();
        };

        // 用户已配置独立生图模型时暴露跨协议普通函数工具 generate_image，不依赖对话模型提供商。
        if let Some(configured) = ConfiguredImageBackend::from_env() {
            return vec![Arc::new(ConfiguredImageGenerationTool::new(
                configured,
                config.codex_home.clone(),
                thread_store.level_id().to_string(),
            ))];
        }

        if !config.available || !self.auth_manager.current_auth_uses_codex_backend() {
            return Vec::new();
        }

        vec![Arc::new(ImageGenerationTool::new(
            CodexImagesBackend::new(create_model_provider(
                config.provider.clone(),
                Some(self.auth_manager.clone()),
            )),
            config.codex_home.clone(),
            thread_store.level_id().to_string(),
        ))]
    }
}

/// Installs the standalone image-generation extension contributors.
pub fn install(registry: &mut ExtensionRegistryBuilder<Config>, auth_manager: Arc<AuthManager>) {
    let extension = Arc::new(ImageGenerationExtension { auth_manager });
    registry.thread_lifecycle_contributor(extension.clone());
    registry.config_contributor(extension.clone());
    registry.tool_contributor(extension);
}
