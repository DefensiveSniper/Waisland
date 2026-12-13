use std::cell::RefCell;
use std::rc::Rc;
use std::thread;
use std::time::Duration;

use rquickjs::Coerced;
use rquickjs::Ctx;
use rquickjs::FromJs;
use rquickjs::Function;
use rquickjs::Persistent;
use rquickjs::Value;

use super::RuntimeCommand;
use super::RuntimeState;
use super::module_loader::is_exit_exception;
use super::value::take_error_value;
use super::value::value_to_error_text;

pub(super) struct ScheduledTimeout {
    callback: Persistent<Function<'static>>,
}

pub(super) fn schedule_timeout<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: &[Value<'js>],
) -> Result<u64, String> {
    let Some(callback) = args.first().and_then(Value::as_function) else {
        return Err("setTimeout expects a function callback".to_string());
    };

    let delay_ms = args
        .get(1)
        .and_then(|val| coerce_number(ctx, val))
        .map(normalize_delay_ms)
        .unwrap_or(0);

    let callback = Persistent::save(ctx, callback.clone());
    let mut state = state.borrow_mut();
    let timeout_id = state.next_timeout_id;
    state.next_timeout_id = state.next_timeout_id.saturating_add(1);
    let runtime_command_tx = state.runtime_command_tx.clone();
    state
        .pending_timeouts
        .insert(timeout_id, ScheduledTimeout { callback });
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(delay_ms));
        let _ = runtime_command_tx.send(RuntimeCommand::TimeoutFired { id: timeout_id });
    });

    Ok(timeout_id)
}

pub(super) fn clear_timeout<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: &[Value<'js>],
) -> Result<(), String> {
    let Some(timeout_id) = timeout_id_from_args(ctx, args)? else {
        return Ok(());
    };

    state.borrow_mut().pending_timeouts.remove(&timeout_id);
    Ok(())
}

pub(super) fn invoke_timeout_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    timeout_id: u64,
) -> Result<bool, String> {
    let scheduled = state.borrow_mut().pending_timeouts.remove(&timeout_id);
    let Some(scheduled) = scheduled else {
        return Ok(false);
    };

    let callback = scheduled
        .callback
        .restore(ctx)
        .map_err(|err| format!("failed to restore timeout callback: {err}"))?;
    if let Err(err) = callback.call::<_, ()>(()) {
        if let Some(value) = take_error_value(ctx, err) {
            if is_exit_exception(state, &value) {
                return Ok(true);
            }
            return Err(value_to_error_text(ctx, value));
        }
        return Err("unknown code mode exception".to_string());
    }

    Ok(false)
}

fn timeout_id_from_args<'js>(
    ctx: &Ctx<'js>,
    args: &[Value<'js>],
) -> Result<Option<u64>, String> {
    let Some(first) = args.first() else {
        return Ok(None);
    };
    if first.is_null() || first.is_undefined() {
        return Ok(None);
    }

    let Some(timeout_id) = coerce_number(ctx, first) else {
        return Err("clearTimeout expects a numeric timeout id".to_string());
    };
    if !timeout_id.is_finite() || timeout_id <= 0.0 {
        return Ok(None);
    }

    Ok(Some(timeout_id.trunc().min(u64::MAX as f64) as u64))
}

fn coerce_number<'js>(ctx: &Ctx<'js>, value: &Value<'js>) -> Option<f64> {
    if let Some(number) = value.as_number() {
        return Some(number);
    }
    match <Coerced<f64> as FromJs>::from_js(ctx, value.clone()) {
        Ok(Coerced(number)) => Some(number),
        Err(_) => {
            if ctx.has_exception() {
                let _ = ctx.catch();
            }
            None
        }
    }
}

fn normalize_delay_ms(delay_ms: f64) -> u64 {
    if !delay_ms.is_finite() || delay_ms <= 0.0 {
        0
    } else {
        delay_ms.trunc().min(u64::MAX as f64) as u64
    }
}
