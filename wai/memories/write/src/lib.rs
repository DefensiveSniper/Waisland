//! Extract raw memories from eligible threads for downstream consumers.

mod control;
mod phase1;
mod prompts;
mod runtime;
mod start;

pub use control::clear_memory_roots_contents;
pub use prompts::build_stage_one_input_message;
pub use start::start_memories_startup_task;

#[cfg(test)]
mod startup_tests;

/// 抽取优先使用指定的模型提供商，未配置或找不到时沿用会话提供商。
fn memory_provider(
    config: &wai_core::config::Config,
) -> Option<(&String, &wai_model_provider_info::ModelProviderInfo)> {
    let id = config.memories.model_provider.as_ref()?;
    let found = config.model_providers.get_key_value(id);
    if found.is_none() {
        tracing::warn!("memories.model_provider `{id}` not found; using the session provider");
    }
    found
}

mod stage_one {
    pub(super) const MODEL: &str = "gpt-5.4-mini";
    pub(super) const REASONING_EFFORT: wai_protocol::openai_models::ReasoningEffort =
        wai_protocol::openai_models::ReasoningEffort::Low;
    pub(super) const CONCURRENCY_LIMIT: usize = 8;
    pub(super) const JOB_LEASE_SECONDS: i64 = 3_600;
    pub(super) const JOB_RETRY_DELAY_SECONDS: i64 = 3_600;
    pub(super) const THREAD_SCAN_LIMIT: usize = 5_000;
    pub(super) const PRUNE_BATCH_SIZE: usize = 200;

    /// Prompt used for phase 1 extraction.
    pub(super) const PROMPT: &str = include_str!("../templates/memories/stage_one_system.md");

    /// Fallback stage-1 rollout truncation limit (tokens) when model metadata
    /// does not include a valid context window.
    pub(super) const DEFAULT_ROLLOUT_TOKEN_LIMIT: usize = 150_000;

    /// Portion of the model effective input window reserved for the stage-1
    /// rollout input.
    ///
    /// Keeping this below 100% leaves room for system instructions, prompt framing,
    /// and model output.
    pub(super) const CONTEXT_WINDOW_PERCENT: i64 = 70;
}
