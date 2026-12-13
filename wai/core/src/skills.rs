use crate::config::Config;
use crate::session::session::Session;
use crate::session::turn_context::TurnContext;
use wai_analytics::InvocationType;
use wai_analytics::SkillInvocation;
use wai_analytics::build_track_events_context;
use wai_protocol::protocol::SkillScope;
use wai_utils_absolute_path::AbsolutePathBuf;

pub use wai_core_skills::SkillError;
pub use wai_core_skills::SkillLoadOutcome;
pub use wai_core_skills::SkillMetadata;
pub use wai_core_skills::SkillPolicy;
pub use wai_core_skills::SkillRenderReport;
pub use wai_core_skills::SkillsLoadInput;
pub use wai_core_skills::SkillsManager;
pub use wai_core_skills::build_available_skills;
pub use wai_core_skills::build_skill_name_counts;
pub use wai_core_skills::config_rules;
pub use wai_core_skills::default_skill_metadata_budget;
pub use wai_core_skills::detect_implicit_skill_invocation_for_command;
pub use wai_core_skills::filter_skill_load_outcome_for_product;
pub use wai_core_skills::injection;
pub use wai_core_skills::injection::SkillInjections;
pub use wai_core_skills::injection::build_skill_injections;
pub use wai_core_skills::injection::collect_explicit_skill_mentions;
pub use wai_core_skills::loader;
pub use wai_core_skills::manager;
pub use wai_core_skills::model;
pub use wai_core_skills::render;
pub use wai_core_skills::render::SkillRenderSideEffects;
pub use wai_core_skills::system;

pub(crate) fn skills_load_input_from_config(config: &Config) -> SkillsLoadInput {
    SkillsLoadInput::new(
        config.cwd.clone(),
        config.config_layer_stack.clone(),
        config.bundled_skills_enabled(),
    )
}

pub(crate) async fn maybe_emit_implicit_skill_invocation(
    sess: &Session,
    turn_context: &TurnContext,
    command: &str,
    workdir: &AbsolutePathBuf,
) {
    let Some(candidate) = detect_implicit_skill_invocation_for_command(
        turn_context.turn_skills.outcome.as_ref(),
        command,
        workdir,
    ) else {
        return;
    };
    let invocation = SkillInvocation {
        skill_name: candidate.name,
        skill_scope: candidate.scope,
        skill_path: candidate.path_to_skills_md.to_path_buf(),
        invocation_type: InvocationType::Implicit,
    };
    let skill_scope = match invocation.skill_scope {
        SkillScope::User => "user",
        SkillScope::Repo => "repo",
        SkillScope::System => "system",
        SkillScope::Admin => "admin",
    };
    let skill_path = invocation.skill_path.to_string_lossy();
    let skill_name = invocation.skill_name.clone();
    let seen_key = format!("{skill_scope}:{skill_path}:{skill_name}");
    let inserted = {
        let mut seen_skills = turn_context
            .turn_skills
            .implicit_invocation_seen_skills
            .lock()
            .await;
        seen_skills.insert(seen_key)
    };
    if !inserted {
        return;
    }

    // 强归因:把本轮隐式调用(shell 命令命中)的技能 slug 落进 runs.jsonl(skill_score 的
    // run_windows 读它做时间窗归因)。确定性、不靠模型自觉调 note_skill_run。
    record_skill_run(
        turn_context.config.codex_home.as_path(),
        &sess.thread_id.to_string(),
        &turn_context.sub_id,
        &skill_name,
        "implicit",
    );
    sess.services
        .analytics_events_client
        .track_skill_invocations(
            build_track_events_context(
                turn_context.model_info.slug.clone(),
                sess.thread_id.to_string(),
                turn_context.sub_id.clone(),
            ),
            vec![invocation],
        );
}

/// 把「本轮注入/调用了哪条技能」追加到 `codex_home/skills/runs.jsonl` —— 给 `skill_score.py`
/// 的**强归因**(`run_windows`:按运行标记的时间窗把 computer 动作对到技能上)用。这是
/// **确定性**信号(内核在真正注入/调用技能时落,不靠模型自觉调 `note_skill_run`)。
/// `invoke` ∈ `injected`(显式点名注入全文)| `implicit`(shell 命令命中)。
/// 一切错误吞掉——登记绝不能反过来弄坏一轮(对齐 event_stream 的「记录不致命」原则)。
pub(crate) fn record_skill_run(
    codex_home: &std::path::Path,
    thread_id: &str,
    turn_id: &str,
    slug: &str,
    invoke: &str,
) {
    use std::io::Write;
    let dir = wai_core_skills::learned_data_dir(codex_home, "skills");
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let ts = chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string();
    let line = serde_json::json!({
        "slug": slug, "thread": thread_id, "turn": turn_id, "ts": ts, "type": invoke,
    });
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("runs.jsonl"))
    {
        let _ = writeln!(f, "{line}");
    }
}
