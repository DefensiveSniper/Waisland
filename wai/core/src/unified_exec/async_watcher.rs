use std::pin::Pin;
use std::sync::Arc;

use tokio::sync::Mutex;
use tokio::time::Duration;
use tokio::time::Instant;
use tokio::time::Sleep;

use super::UnifiedExecContext;
use super::process::UnifiedExecProcess;
use super::process_log::ProcessLog;
use crate::exec::MAX_EXEC_OUTPUT_DELTAS_PER_CALL;
use crate::session::session::Session;
use crate::session::turn_context::TurnContext;
use crate::tools::events::ToolEmitter;
use crate::tools::events::ToolEventCtx;
use crate::tools::events::ToolEventFailure;
use crate::tools::events::ToolEventStage;
use crate::unified_exec::head_tail_buffer::HeadTailBuffer;
use wai_protocol::exec_output::ExecToolCallOutput;
use wai_protocol::models::ContentItem;
use wai_protocol::models::ResponseItem;
use wai_shell_command::parse_command::extract_shell_command;
use wai_shell_command::parse_command::shlex_join;
use wai_protocol::exec_output::StreamOutput;
use wai_protocol::protocol::EventMsg;
use wai_protocol::protocol::ExecCommandOutputDeltaEvent;
use wai_protocol::protocol::ExecCommandSource;
use wai_protocol::protocol::ExecOutputStream;
use wai_utils_absolute_path::AbsolutePathBuf;

pub(crate) const TRAILING_OUTPUT_GRACE: Duration = Duration::from_millis(100);

/// Upper bound for a single ExecCommandOutputDelta chunk emitted by unified exec.
///
/// The unified exec output buffer already caps *retained* output (see
/// `UNIFIED_EXEC_OUTPUT_MAX_BYTES`), but we also cap per-event payload size so
/// downstream event consumers (especially app-server JSON-RPC) don't have to
/// process arbitrarily large delta payloads.
const UNIFIED_EXEC_OUTPUT_DELTA_MAX_BYTES: usize = 8192;

/// Spawn a background task that continuously reads from the PTY, appends to the
/// shared transcript, and emits ExecCommandOutputDelta events on UTF‑8
/// boundaries.
pub(crate) fn start_streaming_output(
    process: &UnifiedExecProcess,
    context: &UnifiedExecContext,
    transcript: Arc<Mutex<HeadTailBuffer>>,
    log: ProcessLog,
) {
    let mut receiver = process.output_receiver();
    let output_drained = process.output_drained_notify();
    let exit_token = process.cancellation_token();

    let session_ref = Arc::clone(&context.session);
    let turn_ref = Arc::clone(&context.turn);
    let call_id = context.call_id.clone();

    tokio::spawn(async move {
        use tokio::sync::broadcast::error::RecvError;

        let mut pending = Vec::<u8>::new();
        let mut emitted_deltas: usize = 0;

        let mut grace_sleep: Option<Pin<Box<Sleep>>> = None;

        loop {
            tokio::select! {
                _ = exit_token.cancelled(), if grace_sleep.is_none() => {
                    let deadline = Instant::now() + TRAILING_OUTPUT_GRACE;
                    grace_sleep.replace(Box::pin(tokio::time::sleep_until(deadline)));
                }

                _ = async {
                    if let Some(sleep) = grace_sleep.as_mut() {
                        sleep.as_mut().await;
                    }
                }, if grace_sleep.is_some() => {
                    output_drained.notify_one();
                    break;
                }

                received = receiver.recv() => {
                    let chunk = match received {
                        Ok(chunk) => chunk,
                        Err(RecvError::Lagged(_)) => {
                            continue;
                        },
                        Err(RecvError::Closed) => {
                            output_drained.notify_one();
                            break;
                        }
                    };

                    process_chunk(
                        &mut pending,
                        &transcript,
                        &call_id,
                        &session_ref,
                        &turn_ref,
                        &mut emitted_deltas,
                        chunk,
                        &log,
                    ).await;
                }
            }
        }
    });
}

/// Spawn a background watcher that waits for the PTY to exit and then emits a
/// single ExecCommandEnd event with the aggregated transcript.
#[allow(clippy::too_many_arguments)]
pub(crate) fn spawn_exit_watcher(
    process: Arc<UnifiedExecProcess>,
    session_ref: Arc<Session>,
    turn_ref: Arc<TurnContext>,
    call_id: String,
    command: Vec<String>,
    cwd: AbsolutePathBuf,
    process_id: i32,
    transcript: Arc<Mutex<HeadTailBuffer>>,
    started_at: Instant,
    description: Option<String>,
) {
    let exit_token = process.cancellation_token();
    let output_drained = process.output_drained_notify();

    tokio::spawn(async move {
        exit_token.cancelled().await;
        output_drained.notified().await;

        let duration = Instant::now().saturating_duration_since(started_at);
        let failure = process.failure_message();
        let exit_code = if failure.is_some() {
            -1
        } else {
            process.exit_code().unwrap_or(-1)
        };
        // 先定归属:模型还不知道它结束了,才由这里报告。
        let claim = session_ref
            .services
            .unified_exec_manager
            .claim_exit_report(process_id, &process)
            .await;
        let report = match &claim {
            Some(claim) => {
                let output = resolve_aggregated_output(&transcript, String::new()).await;
                let waited = is_wait_for_script(&command);
                let status = if claim.stopped_by_user {
                    "stopped"
                } else if waited && failure.is_none() && exit_code == 0 {
                    "matched"
                } else if waited && exit_code == crate::tools::handlers::unified_exec::WAIT_FOR_TIMEOUT_EXIT {
                    "timeout"
                } else if failure.is_some() || exit_code != 0 {
                    "failed"
                } else {
                    "completed"
                };
                Some(exec_report_text(ExecReportParts {
                    call_id: &call_id,
                    status,
                    command: &command,
                    description: claim.description.as_deref(),
                    cwd: &cwd,
                    exit_code,
                    failure: failure.as_deref(),
                    duration,
                    log_path: claim.log_path.as_deref(),
                    output: &output,
                }))
            }
            None => None,
        };
        if let Some(message) = failure {
            emit_failed_exec_end_for_unified_exec(
                Arc::clone(&session_ref),
                turn_ref,
                call_id,
                command,
                cwd,
                Some(process_id.to_string()),
                transcript,
                String::new(),
                message,
                duration,
                description.clone(),
            )
            .await;
        } else {
            emit_exec_end_for_unified_exec(
                Arc::clone(&session_ref),
                turn_ref,
                call_id,
                command,
                cwd,
                Some(process_id.to_string()),
                transcript,
                String::new(),
                exit_code,
                duration,
                description.clone(),
            )
            .await;
        }
        if let (Some(claim), Some(report)) = (claim, report) {
            deliver_exec_reports(&session_ref, vec![report], claim.start_turn).await;
        }
    });
}

/// `wait_for` 拼出来的脚本(见 `tools/handlers/unified_exec/wait_for.rs`)。
fn is_wait_for_script(command: &[String]) -> bool {
    let script = match extract_shell_command(command) {
        Some((_, script)) => script,
        None => return false,
    };
    script.starts_with("end=$((SECONDS+") && script.contains("&& exit 124; sleep")
}

/// 报告里放输出的最后几行;完整输出在日志文件里。
const EXEC_REPORT_TAIL_LINES: usize = 30;
/// 每行最多保留的字符,防一行巨长的输出撑爆上下文。
const EXEC_REPORT_LINE_CHARS: usize = 400;

pub(crate) struct ExecReportParts<'a> {
    pub call_id: &'a str,
    /// completed / failed / stopped / matched / timeout
    pub status: &'a str,
    pub command: &'a [String],
    pub description: Option<&'a str>,
    pub cwd: &'a AbsolutePathBuf,
    pub exit_code: i32,
    pub failure: Option<&'a str>,
    pub duration: Duration,
    pub log_path: Option<&'a std::path::Path>,
    pub output: &'a str,
}

/// 后台命令结束报告的正文。岛按开头的 `<exec_report call="…">` 认出它。
pub(crate) fn exec_report_text(parts: ExecReportParts<'_>) -> String {
    let shown = match extract_shell_command(parts.command) {
        Some((_, script)) => script.to_string(),
        None => shlex_join(parts.command),
    };
    let lines: Vec<&str> = parts.output.trim_end().lines().collect();
    let tail: Vec<String> = lines[lines.len().saturating_sub(EXEC_REPORT_TAIL_LINES)..]
        .iter()
        .map(|line| line.chars().take(EXEC_REPORT_LINE_CHARS).collect())
        .collect();
    let total = parts.duration.as_secs();
    let duration_text = if total >= 60 {
        format!("{}m{}s", total / 60, total % 60)
    } else {
        format!("{:.1}s", parts.duration.as_secs_f64())
    };
    let mut body = format!(
        "<exec_report call=\"{}\" status=\"{}\" exit_code=\"{}\" duration=\"{duration_text}\">\n",
        parts.call_id, parts.status, parts.exit_code
    );
    body.push_str(match parts.status {
        "stopped" => "你之前放到后台的命令被用户停了，按这个结果调整手上的任务。\n",
        "matched" => "你在等的条件成立了，根据结果继续手上的任务。\n",
        "timeout" => "你在等的条件到时间也没成立，根据结果决定下一步。\n",
        _ => "你之前放到后台的命令已经结束，根据结果继续手上的任务。\n",
    });
    if let Some(description) = parts.description {
        body.push_str(&format!("说明：{description}\n"));
    }
    body.push_str(&format!("命令：{shown}\n"));
    body.push_str(&format!("目录：{}\n", parts.cwd.display()));
    if let Some(message) = parts.failure {
        body.push_str(&format!("失败原因：{message}\n"));
    }
    if let Some(path) = parts.log_path {
        body.push_str(&format!("完整输出：{}\n", path.display()));
    }
    if tail.is_empty() {
        body.push_str("输出末尾：（无输出）\n");
    } else {
        body.push_str("输出末尾：\n");
        body.push_str(&tail.join("\n"));
        body.push('\n');
    }
    body.push_str("</exec_report>");
    body
}

/// 把后台命令的结束报告交给模型。`start_turn` 时会话空闲就由内核起一轮;
/// 正忙、计划模式、已有待起的回合,或不让起轮(用户刚停下这一轮)时,注入当前回合或记进历史等下一轮。
pub(crate) async fn deliver_exec_reports(
    session: &Arc<Session>,
    reports: Vec<String>,
    start_turn: bool,
) {
    if reports.is_empty() {
        return;
    }
    let items: Vec<ResponseItem> = reports
        .into_iter()
        .map(|text| ResponseItem::Message {
            id: None,
            role: "user".to_string(),
            content: vec![ContentItem::InputText { text }],
            phase: None,
        })
        .collect();
    let items = if start_turn {
        match session.try_start_turn_if_idle(items).await {
            Ok(()) => return,
            Err(rejected) => rejected.into_input(),
        }
    } else {
        items
    };
    session.inject_no_new_turn(items, None).await;
}

async fn process_chunk(
    pending: &mut Vec<u8>,
    transcript: &Arc<Mutex<HeadTailBuffer>>,
    call_id: &str,
    session_ref: &Arc<Session>,
    turn_ref: &Arc<TurnContext>,
    emitted_deltas: &mut usize,
    chunk: Vec<u8>,
    log: &ProcessLog,
) {
    pending.extend_from_slice(&chunk);
    while let Some(prefix) = split_valid_utf8_prefix(pending) {
        {
            let mut guard = transcript.lock().await;
            guard.push_chunk(prefix.to_vec());
        }
        log.append(&prefix);

        if *emitted_deltas >= MAX_EXEC_OUTPUT_DELTAS_PER_CALL {
            continue;
        }

        let event = ExecCommandOutputDeltaEvent {
            call_id: call_id.to_string(),
            stream: ExecOutputStream::Stdout,
            chunk: prefix,
        };
        session_ref
            .send_event(turn_ref.as_ref(), EventMsg::ExecCommandOutputDelta(event))
            .await;
        *emitted_deltas += 1;
    }
}

/// Emit an ExecCommandEnd event for a unified exec session, using the transcript
/// as the primary source of aggregated_output and falling back to the provided
/// text when the transcript is empty.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn emit_exec_end_for_unified_exec(
    session_ref: Arc<Session>,
    turn_ref: Arc<TurnContext>,
    call_id: String,
    command: Vec<String>,
    cwd: AbsolutePathBuf,
    process_id: Option<String>,
    transcript: Arc<Mutex<HeadTailBuffer>>,
    fallback_output: String,
    exit_code: i32,
    duration: Duration,
    description: Option<String>,
) {
    let aggregated_output = resolve_aggregated_output(&transcript, fallback_output).await;
    let output = ExecToolCallOutput {
        exit_code,
        stdout: StreamOutput::new(aggregated_output.clone()),
        stderr: StreamOutput::new(String::new()),
        aggregated_output: StreamOutput::new(aggregated_output),
        duration,
        timed_out: false,
    };
    let event_ctx = ToolEventCtx::new(
        session_ref.as_ref(),
        turn_ref.as_ref(),
        &call_id,
        /*turn_diff_tracker*/ None,
    );
    let emitter = ToolEmitter::unified_exec(
        &command,
        cwd,
        ExecCommandSource::UnifiedExecStartup,
        process_id,
    )
    .with_description(description);
    emitter
        .emit(
            event_ctx,
            ToolEventStage::Success {
                output,
                applied_patch_delta: None,
            },
        )
        .await;
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn emit_failed_exec_end_for_unified_exec(
    session_ref: Arc<Session>,
    turn_ref: Arc<TurnContext>,
    call_id: String,
    command: Vec<String>,
    cwd: AbsolutePathBuf,
    process_id: Option<String>,
    transcript: Arc<Mutex<HeadTailBuffer>>,
    fallback_output: String,
    message: String,
    duration: Duration,
    description: Option<String>,
) {
    let stdout = if fallback_output.is_empty() {
        resolve_aggregated_output(&transcript, fallback_output).await
    } else {
        fallback_output
    };
    let aggregated_output = if stdout.is_empty() {
        message.clone()
    } else {
        format!("{stdout}\n{message}")
    };
    let output = ExecToolCallOutput {
        exit_code: -1,
        stdout: StreamOutput::new(stdout),
        stderr: StreamOutput::new(message),
        aggregated_output: StreamOutput::new(aggregated_output),
        duration,
        timed_out: false,
    };
    let event_ctx = ToolEventCtx::new(
        session_ref.as_ref(),
        turn_ref.as_ref(),
        &call_id,
        /*turn_diff_tracker*/ None,
    );
    let emitter = ToolEmitter::unified_exec(
        &command,
        cwd,
        ExecCommandSource::UnifiedExecStartup,
        process_id,
    )
    .with_description(description);
    emitter
        .emit(
            event_ctx,
            ToolEventStage::Failure(ToolEventFailure::Output(output)),
        )
        .await;
}

fn split_valid_utf8_prefix(buffer: &mut Vec<u8>) -> Option<Vec<u8>> {
    split_valid_utf8_prefix_with_max(buffer, UNIFIED_EXEC_OUTPUT_DELTA_MAX_BYTES)
}

fn split_valid_utf8_prefix_with_max(buffer: &mut Vec<u8>, max_bytes: usize) -> Option<Vec<u8>> {
    if buffer.is_empty() {
        return None;
    }

    let max_len = buffer.len().min(max_bytes);
    let mut split = max_len;
    while split > 0 {
        if std::str::from_utf8(&buffer[..split]).is_ok() {
            let prefix = buffer[..split].to_vec();
            buffer.drain(..split);
            return Some(prefix);
        }

        if max_len - split > 4 {
            break;
        }
        split -= 1;
    }

    // If no valid UTF-8 prefix was found, emit the first byte so the stream
    // keeps making progress and the transcript reflects all bytes.
    let byte = buffer.drain(..1).collect();
    Some(byte)
}

async fn resolve_aggregated_output(
    transcript: &Arc<Mutex<HeadTailBuffer>>,
    fallback: String,
) -> String {
    let guard = transcript.lock().await;
    if guard.retained_bytes() == 0 {
        return fallback;
    }

    String::from_utf8_lossy(&guard.to_bytes()).to_string()
}

#[cfg(test)]
#[path = "async_watcher_tests.rs"]
mod tests;
