use wai_protocol::config_types::ReasoningSummary;
use wai_protocol::config_types::Verbosity;
use wai_protocol::openai_models::ApplyPatchToolType;
use wai_protocol::openai_models::ConfigShellToolType;
use wai_protocol::openai_models::ModelInfo;
use wai_protocol::openai_models::ModelVisibility;
use wai_protocol::openai_models::ReasoningEffort;
use wai_protocol::openai_models::ReasoningEffortPreset;
use wai_protocol::openai_models::ToolMode;
use wai_protocol::openai_models::TruncationMode;
use wai_protocol::openai_models::TruncationPolicyConfig;
use wai_protocol::openai_models::WebSearchToolType;
use wai_protocol::openai_models::default_input_modalities;

use crate::config::ModelsManagerConfig;
use tracing::debug;
use wai_utils_output_truncation::approx_bytes_for_tokens;

/// 合并后的统一 WAI 指令(prompt.md)。全模型(含未来新增)的基础指令都归一到这一份,
/// 见 with_config_overrides;per-model 的指令不再写进 models.json。
pub const BASE_INSTRUCTIONS: &str = include_str!("../prompt.md");

pub fn with_config_overrides(mut model: ModelInfo, config: &ModelsManagerConfig) -> ModelInfo {
    if let Some(supports_reasoning_summaries) = config.model_supports_reasoning_summaries
        && supports_reasoning_summaries
    {
        model.supports_reasoning_summaries = true;
    }
    if let Some(context_window) = config.model_context_window {
        model.context_window = Some(
            model
                .max_context_window
                .map_or(context_window, |max_context_window| {
                    context_window.min(max_context_window)
                }),
        );
    }
    if let Some(auto_compact_token_limit) = config.model_auto_compact_token_limit {
        model.auto_compact_token_limit = Some(auto_compact_token_limit);
    }
    if let Some(token_limit) = config.tool_output_token_limit {
        model.truncation_policy = match model.truncation_policy.mode {
            TruncationMode::Bytes => {
                let byte_limit =
                    i64::try_from(approx_bytes_for_tokens(token_limit)).unwrap_or(i64::MAX);
                TruncationPolicyConfig::bytes(byte_limit)
            }
            TruncationMode::Tokens => {
                let limit = i64::try_from(token_limit).unwrap_or(i64::MAX);
                TruncationPolicyConfig::tokens(limit)
            }
        };
    }

    // 全模型统一身份:模型基础指令只存在于合并后的 prompt.md(BASE_INSTRUCTIONS),不再写进
    // models.json。这里是所有 ModelInfo(bundled / remote / fallback,含后续新增)返回前的唯一
    // 收口(construct_model_info_from_candidates 必调),因此在此无条件归一:除非上层显式传入
    // base_instructions 覆盖(如岛经 model_instructions_file),否则一律用合并指令;per-model 的
    // model_messages(模板 / personality)一律清空,避免盖过统一身份。
    model.base_instructions = match &config.base_instructions {
        Some(base_instructions) => base_instructions.clone(),
        None => BASE_INSTRUCTIONS.to_string(),
    };
    model.model_messages = None;

    model
}

/// Build a fallback model descriptor for missing/unknown slugs.
///
/// 能力位对齐收录条目的分布：并行调用/patch/截断/图像细节一律拉满；
/// hosted 搜索与 tool_search 只给 gpt 系（网关实证：claude/gemini/grok 的
/// hosted web_search 会被中转网关剥离，非 gpt 一律走 standalone 客户端搜索）。
pub fn model_info_from_slug(slug: &str) -> ModelInfo {
    debug!("Synthesizing dynamic model metadata for {slug}.");
    let lower = slug.to_ascii_lowercase();
    let is_gpt = lower.contains("gpt");
    // 上下文窗一律 500k(与 models.json 收录条目一致);有效窗口比例统一由 effective_context_window_percent(95%) 折算。
    let context_window = 500_000;
    // grok 系写不出 code mode 要的裸 JS(实测 17/17 失败:写 Python、调 console/process),
    // 钉死 Direct 让它只走直调工具,避免整轮空转。
    let tool_mode = lower.contains("grok").then_some(ToolMode::Direct);
    ModelInfo {
        slug: slug.to_string(),
        display_name: slug.to_string(),
        description: None,
        default_reasoning_level: None,
        // 动态模型默认开放完整推理档位，设置中新加模型无需写入 models.json 或重编内核。
        supported_reasoning_levels: default_reasoning_levels(),
        shell_type: ConfigShellToolType::ShellCommand,
        visibility: ModelVisibility::List,
        supported_in_api: true,
        priority: 99,
        additional_speed_tiers: Vec::new(),
        service_tiers: Vec::new(),
        default_service_tier: None,
        availability_nux: None,
        upgrade: None,
        base_instructions: BASE_INSTRUCTIONS.to_string(),
        model_messages: None,
        supports_reasoning_summaries: true,
        default_reasoning_summary: ReasoningSummary::Auto,
        support_verbosity: is_gpt,
        default_verbosity: is_gpt.then_some(Verbosity::Low),
        apply_patch_tool_type: Some(ApplyPatchToolType::Freeform),
        web_search_tool_type: if is_gpt {
            WebSearchToolType::TextAndImage
        } else {
            WebSearchToolType::Text
        },
        truncation_policy: TruncationPolicyConfig::tokens(/*limit*/ 10_000),
        supports_parallel_tool_calls: true,
        supports_image_detail_original: true,
        context_window: Some(context_window),
        max_context_window: Some(context_window),
        auto_compact_token_limit: None,
        effective_context_window_percent: 95,
        experimental_supported_tools: Vec::new(),
        input_modalities: default_input_modalities(),
        used_fallback_model_metadata: true,
        supports_search_tool: is_gpt,
        supports_hosted_web_search: is_gpt,
        use_responses_lite: false,
        auto_review_model_override: None,
        tool_mode,
        multi_agent_version: None,
    }
}

fn default_reasoning_levels() -> Vec<ReasoningEffortPreset> {
    vec![
        ReasoningEffortPreset {
            effort: ReasoningEffort::Low,
            description: "Fast responses with lighter reasoning".to_string(),
        },
        ReasoningEffortPreset {
            effort: ReasoningEffort::Medium,
            description: "Balanced reasoning for everyday tasks".to_string(),
        },
        ReasoningEffortPreset {
            effort: ReasoningEffort::High,
            description: "Deeper reasoning for complex problems".to_string(),
        },
        ReasoningEffortPreset {
            effort: ReasoningEffort::XHigh,
            description: "Extra-high reasoning depth for hard problems".to_string(),
        },
        ReasoningEffortPreset {
            effort: ReasoningEffort::Custom("max".to_string()),
            description: "Maximum reasoning budget".to_string(),
        },
    ]
}

#[cfg(test)]
#[path = "model_info_tests.rs"]
mod tests;
