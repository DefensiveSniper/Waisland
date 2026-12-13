use wai_analytics::AnalyticsEventsClient;
use wai_core::config::Config;

pub(crate) fn analytics_events_client_from_config(config: &Config) -> AnalyticsEventsClient {
    // 事实流与 evolve 的其余三源同目录:episodes / feedback / approvals 都在这里,
    // 下游按同一套字节偏移 watermark 消费。
    AnalyticsEventsClient::new(
        config.codex_home.as_path().join("evolve"),
        config.analytics_enabled,
    )
}
