use std::cell::RefCell;
use std::rc::Rc;

use rquickjs::Array;
use rquickjs::Ctx;
use rquickjs::Function;
use rquickjs::Object;
use rquickjs::Value;
use rquickjs::function::Rest;

use super::RuntimeState;
use super::callbacks::clear_timeout_callback;
use super::callbacks::console_callback;
use super::callbacks::exit_callback;
use super::callbacks::generated_image_callback;
use super::callbacks::image_callback;
use super::callbacks::load_callback;
use super::callbacks::notify_callback;
use super::callbacks::progress_callback;
use super::callbacks::set_timeout_callback;
use super::callbacks::store_callback;
use super::callbacks::text_callback;
use super::callbacks::tool_callback;
use super::callbacks::yield_control_callback;

pub(super) fn install_globals<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
) -> Result<(), String> {
    let global = ctx.globals();
    delete_global(&global, "console")?;
    delete_global(&global, "Atomics")?;
    delete_global(&global, "SharedArrayBuffer")?;
    delete_global(&global, "WebAssembly")?;

    let tools = build_tools_object(ctx, state)?;
    let all_tools = build_all_tools_value(ctx, state)?;

    let st = Rc::clone(state);
    let clear_timeout = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        clear_timeout_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("clearTimeout"))
    .map_err(|err| format!("failed to create helper function `clearTimeout`: {err}"))?;

    let st = Rc::clone(state);
    let set_timeout = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        set_timeout_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("setTimeout"))
    .map_err(|err| format!("failed to create helper function `setTimeout`: {err}"))?;

    let st = Rc::clone(state);
    let text = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        text_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("text"))
    .map_err(|err| format!("failed to create helper function `text`: {err}"))?;

    let st = Rc::clone(state);
    let image = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        image_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("image"))
    .map_err(|err| format!("failed to create helper function `image`: {err}"))?;

    let st = Rc::clone(state);
    let generated_image =
        Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
            generated_image_callback(&ctx, &st, args)
        })
        .and_then(|f| f.with_name("generatedImage"))
        .map_err(|err| format!("failed to create helper function `generatedImage`: {err}"))?;

    let st = Rc::clone(state);
    let store = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        store_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("store"))
    .map_err(|err| format!("failed to create helper function `store`: {err}"))?;

    let st = Rc::clone(state);
    let load = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        load_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("load"))
    .map_err(|err| format!("failed to create helper function `load`: {err}"))?;

    let st = Rc::clone(state);
    let notify = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        notify_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("notify"))
    .map_err(|err| format!("failed to create helper function `notify`: {err}"))?;

    let st = Rc::clone(state);
    let progress = Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
        progress_callback(&ctx, &st, args)
    })
    .and_then(|f| f.with_name("progress"))
    .map_err(|err| format!("failed to create helper function `progress`: {err}"))?;

    let st = Rc::clone(state);
    let yield_control = Function::new(ctx.clone(), move || yield_control_callback(&st))
        .and_then(|f| f.with_name("yield_control"))
        .map_err(|err| format!("failed to create helper function `yield_control`: {err}"))?;

    let st = Rc::clone(state);
    let exit = Function::new(ctx.clone(), move |ctx: Ctx<'js>| exit_callback(&ctx, &st))
        .and_then(|f| f.with_name("exit"))
        .map_err(|err| format!("failed to create helper function `exit`: {err}"))?;

    set_global(&global, "tools", tools)?;
    set_global(&global, "ALL_TOOLS", all_tools)?;
    set_global(&global, "clearTimeout", clear_timeout)?;
    set_global(&global, "setTimeout", set_timeout)?;
    set_global(&global, "text", text)?;
    set_global(&global, "image", image)?;
    set_global(&global, "generatedImage", generated_image)?;
    set_global(&global, "store", store)?;
    set_global(&global, "load", load)?;
    set_global(&global, "notify", notify)?;
    set_global(&global, "progress", progress)?;
    set_global(&global, "yield_control", yield_control)?;
    set_global(&global, "exit", exit)?;

    let console = Object::new(ctx.clone())
        .map_err(|err| format!("failed to allocate console object: {err}"))?;
    for method in ["log", "info", "warn", "error", "debug"] {
        let st = Rc::clone(state);
        let function =
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
                console_callback(&ctx, &st, args)
            })
            .and_then(|f| f.with_name(method))
            .map_err(|err| format!("failed to create console.{method}: {err}"))?;
        set_global(&console, method, function)?;
    }
    set_global(&global, "console", console)?;
    Ok(())
}

fn build_tools_object<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
) -> Result<Object<'js>, String> {
    let tools = Object::new(ctx.clone())
        .map_err(|err| format!("failed to allocate tools object: {err}"))?;
    let enabled_tools = state.borrow().enabled_tools.clone();

    for (tool_index, tool) in enabled_tools.iter().enumerate() {
        let st = Rc::clone(state);
        let function =
            Function::new(ctx.clone(), move |ctx: Ctx<'js>, Rest(args): Rest<Value<'js>>| {
                tool_callback(&ctx, &st, tool_index, args)
            })
            .and_then(|f| f.with_name(&tool.global_name))
            .map_err(|err| format!("failed to create tool function `{}`: {err}", tool.global_name))?;
        tools
            .set(tool.global_name.as_str(), function)
            .map_err(|err| format!("failed to bind tool `{}`: {err}", tool.global_name))?;
    }
    Ok(tools)
}

fn build_all_tools_value<'js>(
    ctx: &Ctx<'js>,
    state: &Rc<RefCell<RuntimeState>>,
) -> Result<Array<'js>, String> {
    let enabled_tools = state.borrow().enabled_tools.clone();
    let array = Array::new(ctx.clone())
        .map_err(|err| format!("failed to allocate ALL_TOOLS array: {err}"))?;

    for (index, tool) in enabled_tools.iter().enumerate() {
        let item = Object::new(ctx.clone())
            .map_err(|err| format!("failed to allocate ALL_TOOLS entry: {err}"))?;
        item.set("name", tool.global_name.as_str())
            .map_err(|_| "failed to set ALL_TOOLS name".to_string())?;
        item.set("description", tool.description.as_str())
            .map_err(|_| "failed to set ALL_TOOLS description".to_string())?;
        array
            .set(index, item)
            .map_err(|_| "failed to append ALL_TOOLS metadata".to_string())?;
    }

    Ok(array)
}

fn set_global<'js, V: rquickjs::IntoJs<'js>>(
    object: &Object<'js>,
    name: &str,
    value: V,
) -> Result<(), String> {
    object
        .set(name, value)
        .map_err(|_| format!("failed to set global `{name}`"))
}

fn delete_global<'js>(global: &Object<'js>, name: &str) -> Result<(), String> {
    if global
        .contains_key(name)
        .map_err(|_| format!("failed to inspect global `{name}`"))?
    {
        global
            .remove(name)
            .map_err(|_| format!("failed to remove global `{name}`"))?;
    }
    Ok(())
}
