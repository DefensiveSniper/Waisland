//! 内核第一手事实的本地落盘。
//!
//! `AnalyticsFact` 分两半:协议原始流(裹着完整 JSON-RPC 载荷)与 `Custom`(协议面上
//! 不存在、专门算出来的结构化事实)。这里**只落 Custom**——协议流的内容 rollout 已经
//! 有了,而 evolve 现在恰恰拿不到 token 用量、生效配置、结构化错误与 skill 调用频次。
//!
//! 硬约束两条:
//!   1. 不落任何自由文本(prompt/工具参数/输出正文)。字段只允许标识符、枚举、数值、时间戳。
//!   2. 密钥零接触:配置事实只记 provider id 与 env_key 的**键名**,绝不记值。
//!
//! 落盘用 `O_APPEND` 行原子追加:岛是每会话一个 app-server 子进程,会有 N 个并发写者。

use std::fs::OpenOptions;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;

use serde::Serialize;
use serde_json::Value;
use serde_json::json;

use crate::events::CodexTurnEventParams;
use crate::facts::CustomAnalyticsFact;

/// 破坏性变更时 +1。下游(evolve)按它决定怎么解析。
const SCHEMA_VERSION: u32 = 1;
/// 单文件上限:超过即滚存一代。事实是高频写入,不设上限会无界增长。
const MAX_BYTES: u64 = 32 * 1024 * 1024;

/// 一条落盘事实。回合级事实 `turn_id` 必填(evolve 按回合归因);线程级事实见
/// `THREAD_SCOPED_KINDS`,只要求 `thread_id`,`turn_id` 落空串。
#[derive(Serialize)]
struct FactRecord<'a> {
    v: u32,
    ts: String,
    kind: &'static str,
    thread_id: &'a str,
    turn_id: &'a str,
    data: Value,
}

/// 天然没有回合的事实:记忆抽取是后台作业,针对的是另一个线程的整场会话。
const THREAD_SCOPED_KINDS: &[&str] = &["memory_extraction"];

pub(crate) struct LocalFactSink {
    path: PathBuf,
    /// 挂不上 turn 而被丢弃的条数。静默丢弃会让「没数据」和「丢了数据」不可区分。
    dropped_orphans: u64,
}

impl LocalFactSink {
    pub(crate) fn new(evolve_dir: &Path) -> Self {
        Self {
            path: evolve_dir.join("kernel-facts.jsonl"),
            dropped_orphans: 0,
        }
    }

    /// reducer 的 turn 汇总。它跨几十上百个事件累积出单条事实给不出的量:
    /// 工具调用分类计数、steer 次数(用户中途插话——挣扎度的直接信号)、真实耗时。
    pub(crate) fn record_turn_summary(&mut self, p: &CodexTurnEventParams) {
        if p.turn_id.is_empty() || p.thread_id.is_empty() {
            self.dropped_orphans += 1;
            return;
        }
        // 与逐条事实同一道白名单。刻意排除:`codex_error_subreason` 与 `turn_error`
        // (都可能带 provider 原始响应体)、session_id、cwd 派生字段。
        let data = json!({
            "status": p.status.as_ref().map(debug_str),
            "error_kind": p.codex_error_kind.as_ref().map(debug_str),
            "error_http_status": p.codex_error_http_status_code,
            "steer_count": p.steer_count,
            "tool_calls": {
                "total": p.total_tool_call_count,
                "shell": p.shell_command_count,
                "file_change": p.file_change_count,
                "mcp": p.mcp_tool_call_count,
                "dynamic": p.dynamic_tool_call_count,
                "subagent": p.subagent_tool_call_count,
                "web_search": p.web_search_count,
                "image_generation": p.image_generation_count,
            },
            "tokens": {
                "input": p.input_tokens,
                "cached_input": p.cached_input_tokens,
                "output": p.output_tokens,
                "reasoning": p.reasoning_output_tokens,
                "total": p.total_tokens,
            },
            "timing_ms": {
                "duration": p.duration_ms,
                "before_first_sampling": p.before_first_sampling_ms,
                "sampling": p.sampling_ms,
                "tool_blocking": p.tool_blocking_ms,
                "after_last_sampling": p.after_last_sampling_ms,
            },
            "sampling_requests": p.sampling_request_count,
            "sampling_retries": p.sampling_retry_count,
            "model": p.model,
            "provider": p.model_provider,
            "effort": p.reasoning_effort,
            "approval_policy": p.approval_policy,
            "sandbox_network": p.sandbox_network_access,
            "is_first_turn": p.is_first_turn,
            "num_input_images": p.num_input_images,
        });
        self.write("turn_summary", &p.thread_id, &p.turn_id, data);
    }

    pub(crate) fn record(&mut self, fact: &CustomAnalyticsFact) {
        let Some((kind, thread_id, turn_id, data)) = project(fact) else {
            return;
        };
        let needs_turn = !THREAD_SCOPED_KINDS.contains(&kind);
        if thread_id.is_empty() || (needs_turn && turn_id.is_empty()) {
            self.dropped_orphans += 1;
            tracing::debug!(
                kind,
                dropped = self.dropped_orphans,
                "kernel fact without turn association; dropped"
            );
            return;
        }
        self.write(kind, &thread_id, &turn_id, data);
    }

    fn write(&self, kind: &'static str, thread_id: &str, turn_id: &str, data: Value) {
        let record = FactRecord {
            v: SCHEMA_VERSION,
            ts: now_iso(),
            kind,
            thread_id,
            turn_id,
            data,
        };
        let Ok(mut line) = serde_json::to_string(&record) else {
            return;
        };
        line.push('\n');
        self.append(line.as_bytes());
    }

    /// 落盘失败不冒泡:观测是旁路,绝不能影响主流程。
    fn append(&self, bytes: &[u8]) {
        if let Some(parent) = self.path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        self.rotate_if_needed();
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&self.path) {
            let _ = file.write_all(bytes);
        }
    }

    fn rotate_if_needed(&self) {
        let Ok(meta) = std::fs::metadata(&self.path) else {
            return;
        };
        if meta.len() < MAX_BYTES {
            return;
        }
        // 只留一代:事实的价值随时间衰减,留更多只是占盘。
        let _ = std::fs::rename(&self.path, self.path.with_extension("jsonl.1"));
    }
}

fn now_iso() -> String {
    chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

/// 事实 → (kind, thread_id, turn_id, data)。
///
/// **白名单式投影,默认拒绝**:只有在这里显式列出的字段才会落盘。上游给结构体加字段
/// 时不会自动流出——黑名单永远补不全,这条边界必须是正向的。
///
/// 刻意排除:`permission_profile_cwd`(真实工作目录路径)、`skill_path`(改用归一后的
/// skill_id)、一切自由文本。
fn project(fact: &CustomAnalyticsFact) -> Option<(&'static str, String, String, Value)> {
    match fact {
        CustomAnalyticsFact::TurnTokenUsage(f) => Some((
            "turn_token_usage",
            f.thread_id.clone(),
            f.turn_id.clone(),
            json!({
                "input": f.token_usage.input_tokens,
                "cached_input": f.token_usage.cached_input_tokens,
                "output": f.token_usage.output_tokens,
                "reasoning": f.token_usage.reasoning_output_tokens,
                "total": f.token_usage.total_tokens,
            }),
        )),
        CustomAnalyticsFact::TurnResolvedConfig(f) => Some((
            "turn_resolved_config",
            f.thread_id.clone(),
            f.turn_id.clone(),
            json!({
                "model": f.model,
                "provider": f.model_provider,
                "effort": enum_str(&f.reasoning_effort),
                "approval_policy": debug_str(&f.approval_policy),
                // 复用 reducer 的短标签(read_only/workspace_write/full_access/…)。
                // 直接 Debug 会落出 200 字的嵌套结构转储,而 evolve 只想区分权限档。
                // cwd 只参与判定,不落盘。
                "permission_profile": crate::reducer::sandbox_policy_mode(
                    &f.permission_profile, f.permission_profile_cwd.as_path()),
                "sandbox_network": f.sandbox_network_access,
                "collaboration_mode": debug_str(&f.collaboration_mode),
                "session_source": debug_str(&f.session_source),
                "submission_type": enum_str(&f.submission_type),
                "num_input_images": f.num_input_images,
                "ephemeral": f.ephemeral,
                "is_first_turn": f.is_first_turn,
            }),
        )),
        CustomAnalyticsFact::TurnProfile(f) => Some((
            "turn_profile",
            String::new(),
            f.turn_id.clone(),
            json!({
                "before_first_sampling_ms": f.profile.before_first_sampling_ms,
                "sampling_ms": f.profile.sampling_ms,
                "tool_blocking_ms": f.profile.tool_blocking_ms,
                "after_last_sampling_ms": f.profile.after_last_sampling_ms,
                "sampling_requests": f.profile.sampling_request_count,
                "sampling_retries": f.profile.sampling_retry_count,
            }),
        )),
        CustomAnalyticsFact::TurnCodexError(f) => Some((
            "turn_error",
            f.thread_id.clone(),
            f.turn_id.clone(),
            // 只取归类与状态码。`subreason` 明确会带原始 provider 响应体
            // (见 facts.rs 的注释),属自由文本,不落。
            json!({
                "kind": debug_str(&f.error.kind),
                "http_status": f.error.http_status_code,
            }),
        )),
        CustomAnalyticsFact::SkillInvoked(f) => Some((
            "skill_invoked",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({
                "skills": f.invocations.iter().map(|s| json!({
                    "skill_name": s.skill_name,
                    "scope": debug_str(&s.skill_scope),
                    "invocation_type": debug_str(&s.invocation_type),
                })).collect::<Vec<_>>(),
            }),
        )),
        CustomAnalyticsFact::AppUsed(f) => Some((
            "app_used",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({ "app": f.app.app_name, "connector": f.app.connector_id }),
        )),
        CustomAnalyticsFact::HookRun(f) => Some((
            "hook_run",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({
                "event": debug_str(&f.hook.event_name),
                "source": debug_str(&f.hook.hook_source),
                "status": debug_str(&f.hook.status),
            }),
        )),
        CustomAnalyticsFact::Compaction(f) => Some((
            "compaction",
            f.thread_id.clone(),
            f.turn_id.clone(),
            json!({ "trigger": debug_str(&f.trigger), "status": debug_str(&f.status) }),
        )),
        CustomAnalyticsFact::ToolCall(f) => Some((
            "tool_call",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({
                "call_id": f.call_id,
                "tool": f.tool_name,
                "cell_id": f.code_mode_cell_id,
                "duration_ms": f.duration_ms,
                "status": f.status,
                "exit_code": f.exit_code,
                "mcp_server": f.mcp_server,
            }),
        )),
        CustomAnalyticsFact::ToolSandbox(f) => Some((
            "tool_sandbox",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({
                "call_id": f.call_id,
                "tool": f.tool_name,
                "outcome": f.outcome,
                "initial_ms": f.initial_duration_ms,
                "escalated_ms": f.escalated_duration_ms,
            }),
        )),
        CustomAnalyticsFact::SkillCatalog(f) => Some((
            "skill_catalog",
            f.tracking.thread_id.clone(),
            f.tracking.turn_id.clone(),
            json!({
                "total": f.total_count,
                "included": f.included_count,
                "omitted": f.omitted_count,
                "truncated_descriptions": f.truncated_description_count,
                "truncated_description_chars": f.truncated_description_chars,
            }),
        )),
        CustomAnalyticsFact::MemoryExtraction(f) => Some((
            "memory_extraction",
            f.thread_id.clone(),
            String::new(),
            json!({
                "status": f.status,
                "duration_ms": f.duration_ms,
                "tokens": f.token_usage.as_ref().map(|t| json!({
                    "input": t.input_tokens,
                    "cached_input": t.cached_input_tokens,
                    "output": t.output_tokens,
                    "reasoning": t.reasoning_output_tokens,
                    "total": t.total_tokens,
                })),
            }),
        )),
        // 其余(AppMentioned/GuardianReview/SubAgentThreadStarted)暂不落:
        // evolve 现在用不上,等它真需要再逐个开——先接出来看用得上哪些,不预先扩充。
        _ => None,
    }
}

fn debug_str<T: std::fmt::Debug>(value: &T) -> String {
    format!("{value:?}")
}

fn enum_str<T: std::fmt::Debug>(value: &Option<T>) -> Option<String> {
    value.as_ref().map(|v| format!("{v:?}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::events::CodexAppServerClientMetadata;
    use wai_protocol::models::PermissionProfile;
    use crate::events::CodexRuntimeMetadata;
    use crate::facts::MemoryExtractionFact;
    use crate::facts::MemoryExtractionStatus;
    use crate::facts::SkillCatalogFact;
    use crate::facts::ToolCallFact;
    use crate::facts::ToolCallStatus;
    use crate::facts::ToolSandboxFact;
    use crate::facts::ToolSandboxOutcome;
    use crate::facts::TrackEventsContext;
    use crate::facts::TurnTokenUsageFact;
    use wai_protocol::protocol::TokenUsage;

    fn usage(thread: &str, turn: &str) -> CustomAnalyticsFact {
        CustomAnalyticsFact::TurnTokenUsage(Box::new(TurnTokenUsageFact {
            turn_id: turn.to_string(),
            thread_id: thread.to_string(),
            token_usage: TokenUsage {
                input_tokens: 10,
                cached_input_tokens: 4,
                output_tokens: 6,
                reasoning_output_tokens: 2,
                total_tokens: 16,
            },
        }))
    }

    /// 54 字段的 turn 汇总夹具。只填被投影用到的那些,其余取零值——正是白名单
    /// 的意思:没列出的字段就算有值也不该出现在落盘里。
    fn sample_turn_params() -> CodexTurnEventParams {
        CodexTurnEventParams {
            thread_id: "th_1".to_string(),
            session_id: "se_1".to_string(),
            turn_id: "tu_1".to_string(),
            submission_type: None,
            app_server_client: CodexAppServerClientMetadata {
                product_client_id: String::new(),
                client_name: None,
                client_version: None,
                rpc_transport: crate::events::AppServerRpcTransport::Stdio,
                experimental_api_enabled: None,
            },
            runtime: CodexRuntimeMetadata {
                codex_rs_version: String::new(),
                runtime_os: String::new(),
                runtime_os_version: String::new(),
                runtime_arch: String::new(),
            },
            ephemeral: false,
            thread_source: None,
            initialization_mode: crate::facts::ThreadInitializationMode::New,
            subagent_source: None,
            parent_thread_id: None,
            model: Some("m".to_string()),
            model_provider: "local".to_string(),
            sandbox_policy: None,
            reasoning_effort: None,
            reasoning_summary: None,
            service_tier: String::new(),
            approval_policy: "never".to_string(),
            approvals_reviewer: String::new(),
            sandbox_network_access: false,
            collaboration_mode: None,
            personality: None,
            workspace_kind: None,
            num_input_images: 0,
            is_first_turn: true,
            status: None,
            turn_error: None,
            codex_error_kind: None,
            codex_error_subreason: None,
            codex_error_http_status_code: None,
            steer_count: None,
            total_tool_call_count: None,
            shell_command_count: None,
            file_change_count: None,
            mcp_tool_call_count: None,
            dynamic_tool_call_count: None,
            subagent_tool_call_count: None,
            web_search_count: None,
            image_generation_count: None,
            input_tokens: None,
            cached_input_tokens: None,
            output_tokens: None,
            reasoning_output_tokens: None,
            total_tokens: None,
            before_first_sampling_ms: 0,
            sampling_ms: 0,
            between_sampling_overhead_ms: 0,
            tool_blocking_ms: 0,
            after_last_sampling_ms: 0,
            sampling_request_count: 0,
            sampling_retry_count: 0,
            duration_ms: None,
            started_at: None,
            completed_at: None,
        }
    }

    fn sample_resolved_config() -> CustomAnalyticsFact {
        use wai_protocol::protocol::AskForApproval;
        CustomAnalyticsFact::TurnResolvedConfig(Box::new(crate::facts::TurnResolvedConfigFact {
            turn_id: "tu_1".to_string(),
            thread_id: "th_1".to_string(),
            num_input_images: 0,
            submission_type: None,
            ephemeral: false,
            session_source: Default::default(),
            model: "m".to_string(),
            model_provider: "local".to_string(),
            permission_profile: PermissionProfile::Disabled,
            permission_profile_cwd: PathBuf::from("/tmp/SENTINEL-CWD"),
            reasoning_effort: None,
            reasoning_summary: None,
            service_tier: None,
            approval_policy: AskForApproval::Never,
            approvals_reviewer: Default::default(),
            sandbox_network_access: false,
            collaboration_mode: Default::default(),
            personality: None,
            workspace_kind: None,
            is_first_turn: true,
        }))
    }

    fn read(dir: &Path) -> String {
        std::fs::read_to_string(dir.join("kernel-facts.jsonl")).unwrap_or_default()
    }

    #[test]
    fn writes_one_line_per_fact_with_turn_association() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&usage("th_1", "tu_1"));
        let line = read(dir.path());
        let value: Value = serde_json::from_str(line.trim()).expect("json line");
        assert_eq!(value["kind"], "turn_token_usage");
        assert_eq!(value["thread_id"], "th_1");
        assert_eq!(value["turn_id"], "tu_1");
        assert_eq!(value["data"]["total"], 16);
        assert_eq!(value["v"], SCHEMA_VERSION);
    }

    /// evolve 的 episode 是 turn 粒度;挂不上 turn 的事实无法归因,落下去只是噪声。
    #[test]
    fn drops_facts_without_turn_association() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&usage("th_1", ""));
        sink.record(&usage("", "tu_1"));
        assert_eq!(read(dir.path()), "");
        assert_eq!(sink.dropped_orphans, 2);
    }

    /// 落盘是行追加:岛每会话一个 app-server 子进程,会有并发写者。
    #[test]
    fn appends_rather_than_truncates() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&usage("th_1", "tu_1"));
        sink.record(&usage("th_1", "tu_2"));
        assert_eq!(read(dir.path()).lines().count(), 2);
    }

    /// 权限档要落成短标签,且真实工作目录不得随之落盘。
    #[test]
    fn permission_profile_is_a_label_not_a_debug_dump() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&sample_resolved_config());
        let value: Value = serde_json::from_str(read(dir.path()).trim()).expect("json");
        let label = value["data"]["permission_profile"].as_str().expect("str");
        assert!(
            ["read_only", "workspace_write", "full_access", "external_sandbox"].contains(&label),
            "权限档应是短标签,得到 {label}"
        );
        let line = read(dir.path());
        assert!(!line.contains("FileSystemSandboxEntry"), "落出了结构转储: {line}");
        assert!(!line.contains("SENTINEL-CWD"), "真实工作目录泄漏: {line}");
    }

    /// turn 汇总把 reducer 跨事件累积的量落下来:工具分类计数、steer 次数、真实耗时。
    #[test]
    fn turn_summary_carries_cross_event_aggregates() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        let mut params = sample_turn_params();
        params.steer_count = Some(3);
        params.total_tool_call_count = Some(12);
        params.shell_command_count = Some(7);
        sink.record_turn_summary(&params);
        let value: Value = serde_json::from_str(read(dir.path()).trim()).expect("json");
        assert_eq!(value["kind"], "turn_summary");
        assert_eq!(value["data"]["steer_count"], 3);
        assert_eq!(value["data"]["tool_calls"]["total"], 12);
        assert_eq!(value["data"]["tool_calls"]["shell"], 7);
    }

    /// `codex_error_subreason` 会带 provider 原始响应体,`turn_error` 同理。
    /// 白名单是正向的:它们没被列出,就不该出现在落盘里。
    #[test]
    fn turn_summary_never_leaks_free_text() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        let mut params = sample_turn_params();
        params.codex_error_subreason = Some("PROVIDER-RAW-BODY-SENTINEL".to_string());
        sink.record_turn_summary(&params);
        let line = read(dir.path());
        assert!(!line.contains("PROVIDER-RAW-BODY-SENTINEL"), "自由文本泄漏: {line}");
        assert!(!line.contains("subreason"));
    }

    #[test]
    fn turn_summary_without_turn_association_is_dropped() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        let mut params = sample_turn_params();
        params.turn_id = String::new();
        sink.record_turn_summary(&params);
        assert_eq!(read(dir.path()), "");
        assert_eq!(sink.dropped_orphans, 1);
    }

    /// 白名单是正向的:自由文本一律不落。错误事实只取归类与状态码——`subreason`
    /// 明确会带原始 provider 响应体。
    #[test]
    fn projection_never_emits_free_text() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&usage("th_1", "tu_1"));
        let value: Value = serde_json::from_str(read(dir.path()).trim()).expect("json");
        let data = value["data"].as_object().expect("object");
        for v in data.values() {
            assert!(v.is_number(), "事实字段只允许标识符/枚举/数值,发现 {v:?}");
        }
    }

    fn tracking(thread: &str, turn: &str) -> TrackEventsContext {
        TrackEventsContext {
            model_slug: "m".to_string(),
            thread_id: thread.to_string(),
            turn_id: turn.to_string(),
        }
    }

    fn value_of(dir: &Path) -> Value {
        serde_json::from_str(read(dir).trim()).expect("json")
    }

    /// 工具调用只落标识符与数值;退出码单独成字段,嵌套调用带所属 exec 单元。
    #[test]
    fn tool_call_carries_exit_code_and_cell() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&CustomAnalyticsFact::ToolCall(Box::new(ToolCallFact {
            tracking: tracking("th_1", "tu_1"),
            call_id: "call_1".to_string(),
            tool_name: "exec_command".to_string(),
            code_mode_cell_id: Some("7".to_string()),
            duration_ms: 42,
            status: ToolCallStatus::Completed,
            exit_code: Some(1),
            mcp_server: None,
        })));
        let value = value_of(dir.path());
        assert_eq!(value["kind"], "tool_call");
        assert_eq!(value["data"]["status"], "completed");
        assert_eq!(value["data"]["exit_code"], 1);
        assert_eq!(value["data"]["cell_id"], "7");
        let keys: Vec<&String> = value["data"].as_object().expect("object").keys().collect();
        assert_eq!(
            keys,
            ["call_id", "cell_id", "duration_ms", "exit_code", "mcp_server", "status", "tool"]
        );
    }

    #[test]
    fn tool_sandbox_records_outcome_label() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&CustomAnalyticsFact::ToolSandbox(Box::new(ToolSandboxFact {
            tracking: tracking("th_1", "tu_1"),
            call_id: "call_1".to_string(),
            tool_name: "exec_command".to_string(),
            outcome: ToolSandboxOutcome::TimedOut,
            initial_duration_ms: 10,
            escalated_duration_ms: None,
        })));
        let value = value_of(dir.path());
        assert_eq!(value["kind"], "tool_sandbox");
        assert_eq!(value["data"]["outcome"], "timed_out");
    }

    #[test]
    fn skill_catalog_records_budget_counts() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        sink.record(&CustomAnalyticsFact::SkillCatalog(Box::new(SkillCatalogFact {
            tracking: tracking("th_1", "tu_1"),
            total_count: 60,
            included_count: 52,
            omitted_count: 8,
            truncated_description_count: 3,
            truncated_description_chars: 120,
        })));
        let value = value_of(dir.path());
        assert_eq!(value["kind"], "skill_catalog");
        assert_eq!(value["data"]["omitted"], 8);
    }

    /// 记忆抽取是线程级:没有回合也要落,没有线程才算孤儿。
    #[test]
    fn memory_extraction_is_thread_scoped() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut sink = LocalFactSink::new(dir.path());
        let fact = |thread: &str| {
            CustomAnalyticsFact::MemoryExtraction(Box::new(MemoryExtractionFact {
                thread_id: thread.to_string(),
                status: MemoryExtractionStatus::SucceededNoOutput,
                duration_ms: 900,
                token_usage: None,
            }))
        };
        sink.record(&fact("th_extracted"));
        sink.record(&fact(""));
        let value = value_of(dir.path());
        assert_eq!(value["kind"], "memory_extraction");
        assert_eq!(value["turn_id"], "");
        assert_eq!(value["data"]["status"], "succeeded_no_output");
        assert_eq!(sink.dropped_orphans, 1);
    }
}
