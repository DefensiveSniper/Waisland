use super::*;
use crate::ModelsManagerConfig;
use pretty_assertions::assert_eq;

#[test]
fn reasoning_summaries_override_true_enables_support() {
    let model = model_info_from_slug("unknown-model");
    let config = ModelsManagerConfig {
        model_supports_reasoning_summaries: Some(true),
        ..Default::default()
    };

    let updated = with_config_overrides(model.clone(), &config);
    let mut expected = model;
    expected.supports_reasoning_summaries = true;

    assert_eq!(updated, expected);
}

#[test]
fn reasoning_summaries_override_false_does_not_disable_support() {
    let mut model = model_info_from_slug("unknown-model");
    model.supports_reasoning_summaries = true;
    let config = ModelsManagerConfig {
        model_supports_reasoning_summaries: Some(false),
        ..Default::default()
    };

    let updated = with_config_overrides(model.clone(), &config);

    assert_eq!(updated, model);
}

#[test]
fn model_context_window_override_clamps_to_max_context_window() {
    let mut model = model_info_from_slug("unknown-model");
    model.context_window = Some(273_000);
    model.max_context_window = Some(400_000);
    let config = ModelsManagerConfig {
        model_context_window: Some(500_000),
        ..Default::default()
    };

    let updated = with_config_overrides(model.clone(), &config);
    let mut expected = model;
    expected.context_window = Some(400_000);

    assert_eq!(updated, expected);
}

#[test]
fn grok_slugs_pin_direct_tool_mode() {
    // grok 系写不出 code mode 要的裸 JS(实测全失败),元数据层钉死 Direct;
    // 该位优先于 features.code_mode(见 turn_context 的 unwrap_or_else)。
    for slug in ["grok-4.6", "grok-4.5", "Grok-Code-Fast", "x-ai/grok-3-mini"] {
        assert_eq!(
            model_info_from_slug(slug).tool_mode,
            Some(ToolMode::Direct),
            "{slug} should be pinned to direct tool mode"
        );
    }
}

/// 未收录 slug 的能力位须对齐收录条目的分布：通用能力拉满,hosted 搜索/tool_search
/// 只给 gpt 系(网关会剥离非 gpt 的 hosted 搜索,非 gpt 走 standalone 客户端搜索)。
#[test]
fn fallback_capabilities_match_bundled_distribution() {
    use wai_protocol::openai_models::ApplyPatchToolType;
    use wai_protocol::openai_models::TruncationMode;

    for slug in ["gpt-9.9-nova", "claude-omega", "gemini-9.9-flash", "some-local-llm"] {
        let model = model_info_from_slug(slug);
        let is_gpt = slug.contains("gpt");
        assert!(model.supports_parallel_tool_calls, "{slug}");
        assert!(model.supports_reasoning_summaries, "{slug}");
        assert!(model.supports_image_detail_original, "{slug}");
        assert_eq!(
            model.apply_patch_tool_type,
            Some(ApplyPatchToolType::Freeform),
            "{slug}"
        );
        assert_eq!(model.truncation_policy.mode, TruncationMode::Tokens, "{slug}");
        assert_eq!(model.context_window, Some(500_000), "{slug}");
        assert_eq!(model.max_context_window, Some(500_000), "{slug}");
        assert_eq!(model.supports_hosted_web_search, is_gpt, "{slug}");
        assert_eq!(model.supports_search_tool, is_gpt, "{slug}");
        assert_eq!(model.support_verbosity, is_gpt, "{slug}");
        assert_eq!(model.shell_type, ConfigShellToolType::ShellCommand, "{slug}");
        assert_eq!(model.visibility, ModelVisibility::List, "{slug}");
        assert!(!model.supported_reasoning_levels.is_empty(), "{slug}");
    }
}
