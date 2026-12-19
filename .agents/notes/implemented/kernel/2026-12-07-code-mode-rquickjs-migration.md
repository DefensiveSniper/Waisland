# Code Mode JavaScript runtime on rquickjs (QuickJS-NG)

Status: implemented

## Problem

`wai-code-mode` embedded V8 (`v8 = "=147.4.0"`) together with `deno_core_icudata` (`0.77.0`) solely to evaluate short-lived JavaScript modules for the `exec`/`wait` tool. That engine added roughly 37 MB of static binary weight to `wai-app-server` (bringing the stripped release binary to 131 MB), imposed ~15–25 MB per-isolate runtime overhead, and required fetching a prebuilt `librusty_v8.a` artifact and initializing a process-global V8 platform and ICU table on startup.

## Decision

`wai-code-mode` uses `rquickjs = { version = "0.15.0", features = ["loader"] }` (backed by QuickJS-NG) as its embedded JavaScript runtime while preserving the full Code Mode surface:

- **Top-level `await` ES module execution**: `Module::evaluate(ctx, "exec_main.mjs", source)` evaluates each cell in strict module mode and returns a `Promise` driven through `ctx.drain_jobs()`.
- **Complete helper and sandbox parity**: `tools.*`, `ALL_TOOLS`, `text()`, `image()`, `generatedImage()`, `console.{log,info,warn,error,debug}()`, `store()`/`load()`, `notify()`, `progress()`, `setTimeout()`/`clearTimeout()`, `yield_control()`, and `exit()` behave identically, with `Atomics`, `SharedArrayBuffer`, and `WebAssembly` removed from `globalThis` and all static/dynamic `import` statements rejected via `RejectModuleResolver`/`RejectModuleLoader`.
- **Cooperative termination and memory bounds**: `RuntimeTerminateHandle` wraps an `Arc<AtomicBool>` checked by `Runtime::set_interrupt_handler`, stopping CPU-bound loops (`while (true) {}`) without requiring a V8 `IsolateHandle`. Each cell runtime sets a 256 MiB memory ceiling via `Runtime::set_memory_limit`.
- **Deterministic GC handle cleanup**: `JsHandleCleanupGuard` drops all `Persistent<Function>` handles in `pending_tool_calls` and `pending_timeouts` before `Context` and `Runtime` drop on every exit path, preventing QuickJS refcount assertions on unwind or termination.
- **Error formatting**: `value_to_error_text` prefixes QuickJS `Error.stack` frames with the stringified error header so callers receive both message and stack trace.

## Alternatives considered

1. **Remove Code Mode entirely**: Would save the same binary size with less code, but removes programmatic multi-tool orchestration (`exec`/`wait`) that users can enable in Settings.
2. **Route Code Mode JS into the embedded CEF Chromium V8 engine**: Would avoid shipping a second JS engine, but couples the Rust kernel (`wai-app-server`, which also runs headless and in background jobs without a browser view) to CEF's main-thread AppKit/Chromium process lifecycle and breaks sandbox isolation from web browsing state.
3. **Keep `v8` and `deno_core_icudata`**: Preserves full ICU locale formatting (`Date.prototype.toLocaleString("fr-FR", ...)`), but keeps 37 MB of binary bloat and higher per-cell memory and startup cost for a feature rarely needed by agent orchestration scripts.

## Consequences

- **Binary size**: Stripped release `wai-app-server` shrinks from 131 MB to 94 MB (−37 MB / −28.2%).
- **Runtime overhead & build simplicity**: No prebuilt `librusty_v8.a` download or global V8/ICU initialization; `rquickjs` compiles from source in seconds and runs with low per-cell memory footprint.
- **Tradeoff**: Full ICU locale formatting (`Intl` / locale-specific `Date.prototype.toLocaleString` options) is not bundled; standard ISO/UTC date APIs (`toISOString`, `Date.parse`, etc.) remain fully available.
- **Verification**. Integration tests cover the QuickJS globals, error messages, valid inline images and namespaced dynamic tools. File-gated tests use explicit yields and check completion before reading shared values. The gate timeout bounds the wait for an external process.
- **Output budgets**. Tests check the command output inside JavaScript and the excerpt visible in the next model request separately. History keeps both ends and labels the omitted amount. The marker measures omitted output in characters or estimated tokens. Source positions depend on the command that produced the text.
