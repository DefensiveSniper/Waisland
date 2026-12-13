use std::cell::RefCell;
use std::rc::Rc;

use rquickjs::Ctx;
use rquickjs::Persistent;
use rquickjs::Promise;
use rquickjs::Result as JsResult;
use rquickjs::Value;

use crate::response::DEFAULT_IMAGE_DETAIL;
use crate::response::FunctionCallOutputContentItem;

use super::EXIT_SENTINEL;
use super::PendingToolCall;
use super::RuntimeEvent;
use super::RuntimeState;
use super::timers;
use super::value::coerce_key_string;
use super::value::error_to_text;
use super::value::js_value_to_json;
use super::value::json_to_js;
use super::value::normalize_output_image;
use super::value::serialize_output_text;
use super::value::split_inline_images;
use super::value::throw_type_error;
use super::value::value_to_rust_string;

pub(super) fn tool_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    tool_index: usize,
    args: Vec<Value<'js>>,
) -> JsResult<Value<'js>> {
    let input = match args.into_iter().next() {
        None => Ok(None),
        Some(arg) => js_value_to_json(ctx, arg),
    };
    let input = match input {
        Ok(input) => input,
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };

    let (promise, resolve, reject) = Promise::new(ctx)
        .map_err(|_| throw_type_error(ctx, "failed to create tool promise"))?;

    let (tool_name, tool_kind) = {
        let state = state.borrow();
        let Some(tool) = state.enabled_tools.get(tool_index) else {
            return Err(throw_type_error(ctx, "tool callback data is out of range"));
        };
        (tool.tool_name.clone(), tool.kind)
    };

    let pending = PendingToolCall {
        resolve: Persistent::save(ctx, resolve),
        reject: Persistent::save(ctx, reject),
    };

    let (id, event_tx) = {
        let mut state = state.borrow_mut();
        let id = format!("tool-{}", state.next_tool_call_id);
        state.next_tool_call_id = state.next_tool_call_id.saturating_add(1);
        state.pending_tool_calls.insert(id.clone(), pending);
        (id, state.event_tx.clone())
    };

    let _ = event_tx.send(RuntimeEvent::ToolCall {
        id,
        name: tool_name,
        kind: tool_kind,
        input,
    });
    Ok(promise.into_value())
}

pub(super) fn text_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let value = args
        .into_iter()
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let text = match serialize_output_text(ctx, value) {
        Ok(text) => text,
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };
    emit_text(state, text);
    Ok(())
}

/// `console.log/info/warn/error/debug`:与 `text()` 一样输出;多个参数用空格拼,
/// 字符串原样,其余按 `text()` 的规则序列化(对象转 JSON)。
pub(super) fn console_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let mut parts = Vec::with_capacity(args.len());
    for value in args {
        if value.is_string() {
            parts.push(value_to_rust_string(ctx, &value));
            continue;
        }
        match serialize_output_text(ctx, value) {
            Ok(text) => parts.push(text),
            Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
        }
    }
    emit_text(state, parts.join(" "));
    Ok(())
}

fn emit_text(state: &Rc<RefCell<RuntimeState>>, text: String) {
    let (text, image_urls) = split_inline_images(&text);
    let event_tx = state.borrow().event_tx.clone();
    let _ = event_tx.send(RuntimeEvent::ContentItem(
        FunctionCallOutputContentItem::InputText { text },
    ));
    for image_url in image_urls {
        let _ = event_tx.send(RuntimeEvent::ContentItem(
            FunctionCallOutputContentItem::InputImage {
                image_url,
                detail: Some(DEFAULT_IMAGE_DETAIL),
            },
        ));
    }
}

pub(super) fn image_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let mut args = args.into_iter();
    let value = args
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let detail_override = match args.next() {
        None => None,
        Some(detail) if detail.is_string() => Some(value_to_rust_string(ctx, &detail)),
        Some(detail) if detail.is_null() || detail.is_undefined() => None,
        Some(_) => {
            return Err(throw_type_error(
                ctx,
                "image detail must be a string when provided",
            ));
        }
    };
    let image_item = normalize_output_image(ctx, value, detail_override)?;
    let _ = state
        .borrow()
        .event_tx
        .send(RuntimeEvent::ContentItem(image_item));
    Ok(())
}

pub(super) fn generated_image_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let value = args
        .into_iter()
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let output_hint = match generated_image_output_hint(ctx, &value) {
        Ok(output_hint) => output_hint,
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };
    let image_item = normalize_output_image(ctx, value, /*detail_override*/ None)?;
    let event_tx = state.borrow().event_tx.clone();
    let _ = event_tx.send(RuntimeEvent::ContentItem(image_item));
    if let Some(text) = output_hint {
        let _ = event_tx.send(RuntimeEvent::ContentItem(
            FunctionCallOutputContentItem::InputText { text },
        ));
    }
    Ok(())
}

fn generated_image_output_hint<'js>(
    ctx: &Ctx<'js>,
    value: &Value<'js>,
) -> Result<Option<String>, String> {
    let object = value
        .as_object()
        .ok_or_else(|| "generatedImage expects an image generation result object".to_string())?;
    let output_hint: Value<'js> = object
        .get("output_hint")
        .map_err(|err| error_to_text(ctx, err))?;
    if output_hint.is_undefined() {
        return Ok(None);
    }
    if !output_hint.is_string() {
        return Err("generatedImage output_hint must be a string when provided".to_string());
    }
    Ok(Some(value_to_rust_string(ctx, &output_hint)))
}

pub(super) fn store_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let mut args = args.into_iter();
    let key_val = args
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let Some(key) = coerce_key_string(ctx, key_val) else {
        return Err(throw_type_error(ctx, "store key must be a string"));
    };
    let value = args
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let serialized = match js_value_to_json(ctx, value) {
        Ok(Some(value)) => value,
        Ok(None) => {
            return Err(throw_type_error(
                ctx,
                &format!("Unable to store {key:?}. Only plain serializable objects can be stored."),
            ));
        }
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };
    let mut state = state.borrow_mut();
    state.stored_values.insert(key.clone(), serialized.clone());
    state.stored_value_writes.insert(key, serialized);
    Ok(())
}

pub(super) fn load_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<Value<'js>> {
    let key_val = args
        .into_iter()
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let Some(key) = coerce_key_string(ctx, key_val) else {
        return Err(throw_type_error(ctx, "load key must be a string"));
    };
    let value = state.borrow().stored_values.get(&key).cloned();
    let Some(value) = value else {
        return Ok(Value::new_undefined(ctx.clone()));
    };
    json_to_js(ctx, &value).ok_or_else(|| throw_type_error(ctx, "failed to load stored value"))
}

pub(super) fn notify_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let value = args
        .into_iter()
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let text = match serialize_output_text(ctx, value) {
        Ok(text) => text,
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };
    if text.trim().is_empty() {
        return Err(throw_type_error(ctx, "notify expects non-empty text"));
    }
    // notify 只带文本,图片不随它发出;base64 换成占位,免得整段进上下文。
    let (text, _) = split_inline_images(&text);
    let (call_id, event_tx) = {
        let state = state.borrow();
        (state.tool_call_id.clone(), state.event_tx.clone())
    };
    let _ = event_tx.send(RuntimeEvent::Notify { call_id, text });
    Ok(())
}

pub(super) fn progress_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    let value = args
        .into_iter()
        .next()
        .unwrap_or_else(|| Value::new_undefined(ctx.clone()));
    let text = match serialize_output_text(ctx, value) {
        Ok(text) => text,
        Err(error_text) => return Err(throw_type_error(ctx, &error_text)),
    };
    if text.trim().is_empty() {
        return Err(throw_type_error(ctx, "progress expects non-empty text"));
    }
    let (text, _) = split_inline_images(&text);
    let _ = state.borrow().event_tx.send(RuntimeEvent::Progress { text });
    Ok(())
}

pub(super) fn set_timeout_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<f64> {
    match timers::schedule_timeout(ctx, state, &args) {
        Ok(timeout_id) => Ok(timeout_id as f64),
        Err(error_text) => Err(throw_type_error(ctx, &error_text)),
    }
}

pub(super) fn clear_timeout_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
    args: Vec<Value<'js>>,
) -> JsResult<()> {
    match timers::clear_timeout(ctx, state, &args) {
        Ok(()) => Ok(()),
        Err(error_text) => Err(throw_type_error(ctx, &error_text)),
    }
}

pub(super) fn yield_control_callback(state: &Rc<RefCell<RuntimeState>>) -> JsResult<()> {
    let _ = state.borrow().event_tx.send(RuntimeEvent::YieldRequested);
    Ok(())
}

pub(super) fn exit_callback<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
) -> JsResult<()> {
    state.borrow_mut().exit_requested = true;
    Err(match rquickjs::String::from_str(ctx.clone(), EXIT_SENTINEL) {
        Ok(sentinel) => ctx.throw(sentinel.into_value()),
        Err(err) => err,
    })
}
