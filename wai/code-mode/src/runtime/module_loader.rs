use std::cell::RefCell;
use std::rc::Rc;

use rquickjs::Ctx;
use rquickjs::Module;
use rquickjs::Persistent;
use rquickjs::Promise;
use rquickjs::Value;
use rquickjs::loader::ImportAttributes;
use rquickjs::loader::Loader;
use rquickjs::loader::Resolver;
use rquickjs::module::Declared;
use rquickjs::promise::PromiseState;
use serde_json::Value as JsonValue;

use super::CompletionState;
use super::EXIT_SENTINEL;
use super::RuntimeState;
use super::value::error_to_text;
use super::value::json_to_js;
use super::value::take_error_value;
use super::value::throw_type_error;
use super::value::value_to_error_text;
use super::value::value_to_rust_string;

pub(super) struct RejectModuleResolver;

impl Resolver for RejectModuleResolver {
    fn resolve<'js>(
        &mut self,
        ctx: &Ctx<'js>,
        _base: &str,
        name: &str,
        _attributes: Option<ImportAttributes<'js>>,
    ) -> rquickjs::Result<String> {
        Err(throw_type_error(
            ctx,
            &format!("Unsupported import in exec: {name}"),
        ))
    }
}

pub(super) struct RejectModuleLoader;

impl Loader for RejectModuleLoader {
    fn load<'js>(
        &mut self,
        ctx: &Ctx<'js>,
        name: &str,
        _attributes: Option<ImportAttributes<'js>>,
    ) -> rquickjs::Result<Module<'js, Declared>> {
        Err(throw_type_error(
            ctx,
            &format!("Unsupported import in exec: {name}"),
        ))
    }
}

pub(super) fn evaluate_main_module<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    source_text: &str,
) -> Result<Option<Persistent<Promise<'static>>>, String> {
    let promise = match Module::evaluate(ctx.clone(), "exec_main.mjs", source_text) {
        Ok(promise) => promise,
        Err(err) => {
            if let Some(value) = take_error_value(ctx, err) {
                if is_exit_exception(state, &value) {
                    return Ok(None);
                }
                return Err(value_to_error_text(ctx, value));
            }
            return Err("unknown code mode exception".to_string());
        }
    };

    if drain_microtasks(ctx, state)? {
        return Ok(None);
    }

    Ok(Some(Persistent::save(ctx, promise)))
}

pub(super) fn drain_microtasks<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
) -> Result<bool, String> {
    if let Err(job_err) = ctx.drain_jobs() {
        let value = job_err
            .into_value(ctx)
            .map_err(|err| format!("failed to read code mode job error: {err}"))?;
        if is_exit_exception(state, &value) {
            return Ok(true);
        }
        return Err(value_to_error_text(ctx, value));
    }
    Ok(false)
}

pub(super) fn is_exit_exception<'js>(
    state: &Rc<RefCell<RuntimeState>>,
    exception: &Value<'js>,
) -> bool {
    state.borrow().exit_requested
        && exception.is_string()
        && value_to_rust_string(exception.ctx(), exception) == EXIT_SENTINEL
}

pub(super) fn resolve_tool_response<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    id: &str,
    response: Result<JsonValue, String>,
) -> Result<(), String> {
    let pending = state
        .borrow_mut()
        .pending_tool_calls
        .remove(id)
        .ok_or_else(|| format!("unknown tool call `{id}`"))?;

    match response {
        Ok(result) => {
            let resolve = pending
                .resolve
                .restore(ctx)
                .map_err(|err| format!("failed to restore tool resolver: {err}"))?;
            let value = json_to_js(ctx, &result)
                .ok_or_else(|| "failed to serialize tool response".to_string())?;
            if let Err(err) = resolve.call::<_, ()>((value,)) {
                return Err(error_to_text(ctx, err));
            }
        }
        Err(error_text) => {
            let reject = pending
                .reject
                .restore(ctx)
                .map_err(|err| format!("failed to restore tool rejecter: {err}"))?;
            let value = rquickjs::String::from_str(ctx.clone(), &error_text)
                .map_err(|_| "failed to allocate tool error".to_string())?;
            if let Err(err) = reject.call::<_, ()>((value,)) {
                return Err(error_to_text(ctx, err));
            }
        }
    }
    Ok(())
}

pub(super) fn completion_state<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    pending_promise: Option<&Persistent<Promise<'static>>>,
) -> CompletionState {
    let stored_value_writes = state.borrow().stored_value_writes.clone();

    let Some(pending_promise) = pending_promise else {
        return CompletionState::Completed {
            stored_value_writes,
            error_text: None,
        };
    };

    let Ok(promise) = pending_promise.clone().restore(ctx) else {
        return CompletionState::Completed {
            stored_value_writes,
            error_text: Some("failed to restore exec promise".to_string()),
        };
    };

    match promise.state() {
        PromiseState::Pending => CompletionState::Pending,
        PromiseState::Resolved => CompletionState::Completed {
            stored_value_writes,
            error_text: None,
        },
        PromiseState::Rejected => {
            let error_text = match promise.result::<Value<'js>>() {
                Some(Err(err)) => match take_error_value(ctx, err) {
                    Some(reason) if is_exit_exception(state, &reason) => None,
                    Some(reason) => Some(value_to_error_text(ctx, reason)),
                    None => Some("unknown code mode exception".to_string()),
                },
                Some(Ok(_)) | None => Some("unknown code mode exception".to_string()),
            };
            CompletionState::Completed {
                stored_value_writes,
                error_text,
            }
        }
    }
}
