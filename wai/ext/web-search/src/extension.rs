use std::sync::Arc;

use wai_api::AllowedCaller;
use wai_api::ApproximateLocation;
use wai_api::LocationType;
use wai_api::SearchContextSize;
use wai_api::SearchFilters;
use wai_api::SearchSettings;
use wai_core::config::Config;
use wai_extension_api::ConfigContributor;
use wai_extension_api::ExtensionData;
use wai_extension_api::ExtensionRegistryBuilder;
use wai_extension_api::ThreadLifecycleContributor;
use wai_extension_api::ThreadStartInput;
use wai_extension_api::ToolContributor;
use wai_features::Feature;
use wai_login::AuthManager;
use wai_model_provider::create_model_provider;
use wai_model_provider_info::ModelProviderInfo;
use wai_protocol::config_types::WebSearchContextSize;
use wai_protocol::config_types::WebSearchMode;

use wai_model_provider_info::WireApi;

use crate::backend::configured_backends;
use crate::backend::google_provider_configured;
use crate::cache::SearchCache;
use crate::tool::SearchMode;
use crate::tool::WebSearchTool;

#[derive(Clone)]
struct WebSearchExtension {
    auth_manager: Arc<AuthManager>,
    cache: Arc<SearchCache>,
}

#[derive(Clone)]
struct WebSearchExtensionConfig {
    available: bool,
    provider: ModelProviderInfo,
    settings: SearchSettings,
    local_search_enabled: bool,
}

impl From<&Config> for WebSearchExtensionConfig {
    fn from(config: &Config) -> Self {
        let web_search_mode = config.web_search_mode.value();
        Self {
            // Core selects this executor per turn using the feature flag or model metadata.
            available: provider_eligible(&config.model_provider)
                && web_search_mode != WebSearchMode::Disabled,
            provider: config.model_provider.clone(),
            settings: search_settings(config, web_search_mode),
            local_search_enabled: config.features.enabled(Feature::StandaloneWebSearch),
        }
    }
}

/// 全协议可用：standalone 是纯 Function 工具，Responses/Anthropic/Chat 三条 wire 都能
/// 序列化与回放（此前只放 Responses，导致其余 wire 无任何搜索）。
///
/// 刻意**不**把「是否配好搜索 provider」纳入判定：工具缺席会逼模型即兴发挥并编造搜索
/// 结果；未配置属于运行期状态，由工具返回的明确拒绝文本承担。
fn provider_eligible(provider: &ModelProviderInfo) -> bool {
    provider.is_openai()
        || matches!(
            provider.wire_api,
            WireApi::Responses | WireApi::Anthropic | WireApi::Chat
        )
}

fn search_settings(config: &Config, web_search_mode: WebSearchMode) -> SearchSettings {
    let web_search_config = config.web_search_config.as_ref();
    SearchSettings {
        user_location: web_search_config
            .and_then(|config| config.user_location.as_ref())
            .map(|location| ApproximateLocation {
                r#type: LocationType::Approximate,
                country: location.country.clone(),
                region: location.region.clone(),
                city: location.city.clone(),
                timezone: location.timezone.clone(),
            }),
        search_context_size: web_search_config
            .and_then(|config| config.search_context_size)
            .map(|size| match size {
                WebSearchContextSize::Low => SearchContextSize::Low,
                WebSearchContextSize::Medium => SearchContextSize::Medium,
                WebSearchContextSize::High => SearchContextSize::High,
            }),
        filters: web_search_config
            .and_then(|config| config.filters.as_ref())
            .map(|filters| SearchFilters {
                allowed_domains: filters.allowed_domains.clone(),
                blocked_domains: None,
            }),
        allowed_callers: Some(vec![AllowedCaller::Direct]),
        external_web_access: Some(match web_search_mode {
            WebSearchMode::Live => true,
            WebSearchMode::Cached | WebSearchMode::Disabled => false,
        }),
        ..Default::default()
    }
}

#[async_trait::async_trait]
impl ThreadLifecycleContributor<Config> for WebSearchExtension {
    async fn on_thread_start(&self, input: ThreadStartInput<'_, Config>) {
        input
            .thread_store
            .insert(WebSearchExtensionConfig::from(input.config));
    }
}

impl ConfigContributor<Config> for WebSearchExtension {
    fn on_config_changed(
        &self,
        _session_store: &ExtensionData,
        thread_store: &ExtensionData,
        _previous_config: &Config,
        new_config: &Config,
    ) {
        thread_store.insert(WebSearchExtensionConfig::from(new_config));
    }
}

impl ToolContributor for WebSearchExtension {
    fn tools(
        &self,
        session_store: &ExtensionData,
        thread_store: &ExtensionData,
    ) -> Vec<Arc<dyn wai_extension_api::ToolExecutor<wai_extension_api::ToolCall>>> {
        let Some(config) = thread_store.get::<WebSearchExtensionConfig>() else {
            return Vec::new();
        };
        if !config.available {
            return Vec::new();
        }

        let provider =
            create_model_provider(config.provider.clone(), Some(self.auth_manager.clone()));
        let google_configured = google_provider_configured();
        let mode = if config.provider.is_openai() && !google_configured {
            SearchMode::Upstream {
                provider,
                settings: config.settings.clone(),
            }
        } else {
            let backends = if config.local_search_enabled || google_configured {
                configured_backends()
            } else {
                Vec::new()
            };
            SearchMode::Local {
                provider,
                backends,
                cache: Arc::clone(&self.cache),
            }
        };

        vec![Arc::new(WebSearchTool {
            session_id: session_store.level_id().to_string(),
            mode,
        })]
    }
}

pub fn install(registry: &mut ExtensionRegistryBuilder<Config>, auth_manager: Arc<AuthManager>) {
    let extension = Arc::new(WebSearchExtension {
        auth_manager,
        cache: Arc::new(SearchCache::default()),
    });
    registry.thread_lifecycle_contributor(extension.clone());
    registry.config_contributor(extension.clone());
    registry.tool_contributor(extension);
}

#[cfg(test)]
mod tests {
    use pretty_assertions::assert_eq;
    use wai_extension_api::ExtensionData;
    use wai_extension_api::ExtensionRegistryBuilder;
    use wai_extension_api::ToolName;
    use wai_login::CodexAuth;
    use wai_model_provider_info::ModelProviderInfo;

    use super::AuthManager;
    use super::Config;
    use super::WebSearchExtensionConfig;
    use super::install;
    use wai_tools::WEB_SEARCH_TOOL_NAME;

    #[test]
    fn installed_extension_contributes_web_search_when_enabled() {
        let mut builder = ExtensionRegistryBuilder::<Config>::new();
        install(
            &mut builder,
            AuthManager::from_auth_for_testing(CodexAuth::from_api_key("dummy")),
        );
        let registry = builder.build();
        let session_store = ExtensionData::new("session");
        let thread_store = ExtensionData::new("11111111-1111-4111-8111-111111111111");
        thread_store.insert(WebSearchExtensionConfig {
            available: true,
            provider: ModelProviderInfo::create_openai_provider(/*base_url*/ None),
            settings: Default::default(),
            local_search_enabled: true,
        });

        let tool_names = registry
            .tool_contributors()
            .iter()
            .flat_map(|contributor| contributor.tools(&session_store, &thread_store))
            .map(|tool| (tool.tool_name(), tool.supports_parallel_tool_calls()))
            .collect::<Vec<_>>();

        assert_eq!(
            tool_names,
            vec![(ToolName::plain(WEB_SEARCH_TOOL_NAME), true)]
        );
    }

    /// 自建 / 代理网关（OpenAI 兼容 Responses）必须同样拿到工具——原实现只认官方
    /// provider，导致该扩展在网关场景下恒不可用。
    #[test]
    fn custom_responses_gateway_is_eligible() {
        let official = ModelProviderInfo::create_openai_provider(/*base_url*/ None);
        assert!(super::provider_eligible(&official));

        let mut gateway = ModelProviderInfo::create_openai_provider(/*base_url*/ None);
        gateway.name = "Local".to_string();
        assert!(!gateway.is_openai(), "网关 provider 不应被当成官方");
        assert!(super::provider_eligible(&gateway));
    }

}
