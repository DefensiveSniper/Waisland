use std::sync::Arc;

use wai_core::config::Config;
use wai_extension_api::ConfigContributor;
use wai_extension_api::ContextContributor;
use wai_extension_api::ExtensionData;
use wai_extension_api::ExtensionRegistryBuilder;
use wai_extension_api::PromptFragment;
use wai_extension_api::ThreadLifecycleContributor;
use wai_extension_api::ThreadStartInput;
use wai_extension_api::ToolContributor;
use wai_features::Feature;
use wai_utils_absolute_path::AbsolutePathBuf;

use crate::local::LocalMemoriesBackend;
use crate::prompts::build_memory_tool_developer_instructions;
use crate::tools;

/// Contributes Codex memory read-path prompt context and memory read tools.
/// The begin line of the summary block in `read_path.md`.
const MEMORY_SUMMARY_MARKER: &str = "========= MEMORY_SUMMARY BEGINS =========";

#[derive(Clone, Default)]
pub(crate) struct MemoriesExtension;

#[derive(Clone, Debug)]
pub(crate) struct MemoriesExtensionConfig {
    pub(crate) enabled: bool,
    pub(crate) dedicated_tools: bool,
    pub(crate) root: AbsolutePathBuf,
}

impl MemoriesExtensionConfig {
    pub(crate) fn from_config(config: &Config) -> Self {
        Self {
            // Research lane isolates workers from personal memory summaries.
            enabled: config.features.enabled(Feature::MemoryTool)
                && config.memories.use_memories
                && config.island_lane.as_deref() != Some("research"),
            dedicated_tools: config.memories.dedicated_tools,
            root: config.memories.read_root(&config.codex_home),
        }
    }
}

impl ContextContributor for MemoriesExtension {
    fn contribute<'a>(
        &'a self,
        _session_store: &'a ExtensionData,
        thread_store: &'a ExtensionData,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Vec<PromptFragment>> + Send + 'a>> {
        Box::pin(async move {
            let Some(config) = thread_store.get::<MemoriesExtensionConfig>() else {
                return Vec::new();
            };
            if !config.enabled {
                return Vec::new();
            }

            build_memory_tool_developer_instructions(&config.root)
                .await
                .map(PromptFragment::developer_policy)
                .into_iter()
                .collect()
        })
    }

    fn presence_marker(&self, thread_store: &ExtensionData) -> Option<&'static str> {
        let config = thread_store.get::<MemoriesExtensionConfig>()?;
        config.enabled.then_some(MEMORY_SUMMARY_MARKER)
    }
}

#[async_trait::async_trait]
impl ThreadLifecycleContributor<Config> for MemoriesExtension {
    async fn on_thread_start(&self, input: ThreadStartInput<'_, Config>) {
        input
            .thread_store
            .insert(MemoriesExtensionConfig::from_config(input.config));
    }
}

impl ConfigContributor<Config> for MemoriesExtension {
    fn on_config_changed(
        &self,
        _session_store: &ExtensionData,
        thread_store: &ExtensionData,
        _previous_config: &Config,
        new_config: &Config,
    ) {
        thread_store.insert(MemoriesExtensionConfig::from_config(new_config));
    }
}

impl ToolContributor for MemoriesExtension {
    fn tools(
        &self,
        _session_store: &ExtensionData,
        thread_store: &ExtensionData,
    ) -> Vec<Arc<dyn wai_extension_api::ToolExecutor<wai_extension_api::ToolCall>>> {
        let Some(config) = thread_store.get::<MemoriesExtensionConfig>() else {
            return Vec::new();
        };
        if !config.enabled || !config.dedicated_tools {
            return Vec::new();
        }

        tools::memory_tools(LocalMemoriesBackend::from_memory_root(config.root.to_path_buf()))
    }
}

/// Installs the memories extension contributors into the extension registry.
pub fn install(registry: &mut ExtensionRegistryBuilder<Config>) {
    let extension = Arc::new(MemoriesExtension);
    registry.thread_lifecycle_contributor(extension.clone());
    registry.config_contributor(extension.clone());
    registry.prompt_contributor(extension.clone());
    registry.tool_contributor(extension);
}
