use super::super::{wait_condition, wait_live};
use super::*;
use std::time::{Duration, Instant};

pub(super) fn do_wait(scope: &ComputerScope, args: &ComputerArgs) -> Result<ActionResult, String> {
    let request = wait_condition::parse(
        args.condition.as_deref(),
        args.query.as_deref(),
        args.element_index.as_ref().and_then(|i| i.to_usize()),
        args.value.as_deref(),
        args.timeout_ms,
        args.duration_ms,
    )?;
    let Some(request) = request else {
        if let Some(ms) = args.duration_ms {
            let ms = ms.min(10_000);
            std::thread::sleep(Duration::from_millis(ms));
            return Ok(ActionResult::Text(format!("waited {ms} ms")));
        }
        let pid = require_pid(scope)?;
        let win = unsafe { bound_ax_window(scope, pid) }
            .ok_or("the target app has no window to watch")?;
        let settled = settle_window(win.0, 5_000);
        return Ok(ActionResult::Text(if settled {
            "AX structure was temporarily stable; this does not establish that loading completed"
                .into()
        } else {
            "AX structure was still changing after the observation budget".into()
        }));
    };
    let started = Instant::now();
    let deadline = started + Duration::from_millis(request.timeout_ms.max(100));
    let pid = require_pid(scope)?;
    let mut evidence = serde_json::Value::Null;
    let mut error = None;
    let mut sampled = false;
    loop {
        let sample = if sampled && started.elapsed().as_millis() >= u128::from(request.timeout_ms) {
            Ok(wait_condition::Sample::Pending)
        } else {
            match &request.condition {
                wait_condition::Condition::ElementExists { query } => bound_window_id(scope)
                    .ok_or_else(|| "no bound window for live observation".to_string())
                    .and_then(|id| unsafe { wait_live::find_in_window(pid, id, query, deadline) })
                    .map(|found| {
                        evidence = serde_json::json!(found);
                        if evidence.is_null() {
                            wait_condition::Sample::Pending
                        } else {
                            wait_condition::Sample::Matched
                        }
                    }),
                wait_condition::Condition::ValueEquals {
                    element_index,
                    value,
                } => {
                    // 保留原目标引用；条件读取不会重新定位成另一个控件。
                    let target = with_snapshot(scope, |snap| {
                        let entry = snap.entries.get(*snap.id_to_pos.get(element_index)?)?;
                        if entry.ax.0.is_null() {
                            return None;
                        }
                        unsafe { CFRetain(entry.ax.0 as CFTypeRef) };
                        Some(SendRef(entry.ax.0))
                    })?;
                    target
                        .ok_or_else(|| "value_equals requires a live AX target".to_string())
                        .and_then(|target| unsafe {
                            let window = wait_live::window_id(target.0, deadline)?;
                            if cg_window_owner_and_layer(window).map(|(owner, _)| owner)
                                != Some(pid)
                            {
                                return Err(
                                    "the target window is no longer owned by the observed app"
                                        .into(),
                                );
                            }
                            wait_live::value_text(target.0, deadline)
                        })
                        .and_then(|actual| {
                            actual.ok_or_else(|| "target AXValue is unavailable".to_string())
                        })
                        .map(|actual| {
                            let matched = actual == *value;
                            evidence = serde_json::json!({"value": actual});
                            if matched {
                                wait_condition::Sample::Matched
                            } else {
                                wait_condition::Sample::Pending
                            }
                        })
                }
            }
        };
        sampled = true;
        let sample = sample.unwrap_or_else(|reason| {
            error = Some(reason);
            wait_condition::Sample::Unobserved
        });
        let elapsed_ms = started.elapsed().as_millis() as u64;
        let status = match wait_condition::decide(sample, elapsed_ms, request.timeout_ms) {
            wait_condition::Decision::Matched => "matched",
            wait_condition::Decision::TimedOut => "timed_out",
            wait_condition::Decision::Unobserved => "unobserved",
            wait_condition::Decision::Continue { sleep_ms } => {
                std::thread::sleep(Duration::from_millis(sleep_ms));
                continue;
            }
        };
        return Ok(ActionResult::Json(serde_json::json!({
            "condition": args.condition,
            "status": status,
            "elapsed_ms": elapsed_ms,
            "observed": status != "unobserved",
            "evidence": evidence,
            "error": error,
            "result": if status == "matched" {
                "The AX condition matched. Read get_app_state for current indices and verify the task result."
            } else {
                "The condition was not confirmed. Inspect current state before dependent actions or retries."
            }
        })));
    }
}
