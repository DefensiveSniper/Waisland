//! 原 wai-chatgpt::connectors 的本地替身。
//!
//! ChatGPT 云端侧(backend-client / chatgpt / cloud-config)已整体移除。上游实现里
//! 云目录取数被 `features.apps_enabled_for_auth(uses_codex_backend)` 守门,无 ChatGPT
//! 登录时恒为假、直接返回空列表;此处保持完全相同的签名与行为,让 apps
//! 调用面无需感知云端目录曾经存在。纯本地的合并逻辑原样保留。

use std::collections::HashSet;

use wai_app_server_protocol::AppInfo;
use wai_connectors::filter::filter_disallowed_connectors;
use wai_connectors::merge::merge_connectors;
use wai_core::config::Config;
pub(crate) use wai_core::connectors::list_accessible_connectors_from_mcp_tools_with_environment_manager;
pub(crate) use wai_core::connectors::list_cached_accessible_connectors_from_mcp_tools;
pub(crate) use wai_core::connectors::with_app_enabled_state;
use wai_login::default_client::originator;

/// 云目录缓存已不存在:等价于上游 apps 关闭时的 `Some(Vec::new())`。
pub(crate) async fn list_cached_all_connectors(_config: &Config) -> Option<Vec<AppInfo>> {
    Some(Vec::new())
}

/// 云目录拉取已不存在:等价于上游 apps 关闭时的 `Ok(Vec::new())`。
pub(crate) async fn list_all_connectors_with_options(
    _config: &Config,
    _force_refetch: bool,
) -> anyhow::Result<Vec<AppInfo>> {
    Ok(Vec::new())
}

pub(crate) fn merge_connectors_with_accessible(
    connectors: Vec<AppInfo>,
    accessible_connectors: Vec<AppInfo>,
    all_connectors_loaded: bool,
) -> Vec<AppInfo> {
    let accessible_connectors = if all_connectors_loaded {
        let connector_ids: HashSet<&str> = connectors
            .iter()
            .map(|connector| connector.id.as_str())
            .collect();
        accessible_connectors
            .into_iter()
            .filter(|connector| connector_ids.contains(connector.id.as_str()))
            .collect()
    } else {
        accessible_connectors
    };
    let merged = merge_connectors(connectors, accessible_connectors);
    filter_disallowed_connectors(merged, originator().value.as_str())
}
