# Shared single `wai-app-server` daemon across Waisland lanes

Status: implemented

## Problem

Each Waisland session (`main`, side chats, ticket bots, scheduled job runs, and wrapup forks) spawned its own `wai-app-server` child process. Opening multiple side chats or background ticket bots multiplied resident memory, SQLite handles, MCP client connections, and cold-start latency (500–2000 ms per new session).

## Decision

All `AppServerBridge` instances sharing the same `binaryURL` multiplex onto a single stdio `wai-app-server` daemon managed by `SharedAppServerDaemon`:

- **Per-thread configuration, secret hygiene & job originator**: `ConfigToml` / `Config` accept optional per-thread `island_lane`, `island_job_id` and `island_wrapup` fields scoped to each thread. `CreateThreadParams` and `RolloutRecorderParams::Create` carry `originator_override` end-to-end through `LocalThreadStore` so `island_lane = "job"` persists `originator = "wai-island-job"` in the rollout JSONL header for desktop job classification. `drop_lockfile_inputs` strips `model_providers.*.experimental_bearer_token` so thread credentials remain runtime-only and never appear in exported `.config.lock.toml` files. Generated `config.schema.json`, TypeScript bindings, and JSON Schemas are kept in sync.
- **On-demand instance-scoped subtree unload**: `ThreadUnsubscribeParams` adds an optional `unload: Option<bool>` flag. When `unload: true` and no subscribers remain on the root thread, `wai-app-server` marks each thread in `pending_thread_unloads`, shuts down the root thread first and drains all loaded descendants (both in-memory `parent_thread_id` and `state_db.list_thread_spawn_descendants`) in a fixed-point loop until the entire spawned tree (including in-flight `spawn_agent` children/grandchildren) terminates, leaving all unrelated sessions untouched. All unload paths (explicit unload, deferred timeout reaper, idle unload, and running-thread cold resume) share `finalize_thread_instance_unload`, which removes the thread from `ThreadManager` via `Arc::ptr_eq` (`remove_thread_if_same`) and clears state/watch/`pending_thread_unloads` atomically only for the terminated instance; on shutdown timeout or submit failure, closing state remains active (rejecting premature `thread/resume`), an error is returned to the caller, and a single background reaper completes teardown once the old instance actually terminates.
- **Per-thread overrides & cross-session isolation**: `AppServerBridge` sends model, provider (`island_thread` with `experimental_bearer_token`), wire API, anthropic beta headers, approval policy, sandbox, developer instructions, per-session `/mcp/s/<key>` URL, explicit per-lane island tool feature flags, both Code Mode flags (`features.code_mode` and `features.code_mode_only` from the same preference), memory settings, `island_lane`, the bound `island_job_id` for job runs, and `island_wrapup` on `thread/start`, `thread/resume`, and `thread/fork` (including normal `/fork`). API keys stay strictly on the private stdio pipe (never in `ps` args, child shell env, or config lockfiles). Session-scoped `AgentControl` enforces same-session-tree ownership (`owns_live_thread` / `ensure_owned_stored_thread`) across live messaging, status, interrupt, close, and rollout resume so independent sessions sharing `ThreadManager` cannot interfere with each other.
- **Strict routing, generation guards & unload result propagation**: `SharedAppServerDaemon` pools one process per normalized `binaryURL`, coalesces concurrent `attach()` handshakes, routes responses by JSON-RPC `id`, and routes notifications/server requests strictly by `threadId` (registering child routing only from real `spawnAgent` events and `thread/started.parentThreadId`, plus recording unmatched early terminal child events so fast children never lock `hasActiveTurn`). Any message carrying a `threadId` with no registered owner is immediately rejected or dropped; single-bridge fallback applies only when a message omits `threadId`. `detach` synchronously registers a per-`threadId` `pendingUnloads` barrier before returning and dispatches the `thread/unsubscribe(unload: true)` write onto a serial background queue bound to `processGeneration`. `PendingUnload`, `awaitPendingUnload`, `unloadThread`, `awaitShutdown`, `reconfigure`, `resumeThread`, `startWrapupThread`, and `deleteSideChat` propagate unload failures and timeouts rather than treating them as success. `reset()` and `forkThread()` release and unload old threads; failed `resumeThread` unregisters temporary ownership. `ensureStarted`, async approval/user-input/elicitation/tool callbacks, `handleDaemonMessage`, `handleDaemonExit`, and `handleDaemonRestart` check session `shutdownEpoch`/`threadEpoch` and daemon `processGeneration` so close-during-handshake, stale callbacks after restart, and stale exit notifications cannot corrupt active sessions. Daemon startup args include the default built-in `mcp_servers.waisland.url` (`.../mcp`) while `listMcpTools()` and `listExtensionsMcpServers()` pass `threadId` whenever an active thread is bound.
- **Zero-restart reconfiguration & subtree-aware deferred env reload**: Changing model, provider, or Code Mode unloads and cold-resumes only that session's thread on the shared daemon. Process-level environment changes (proxy URL, web search keys, OmniParser settings) set `pendingEnvRestart` whenever any session has an active parent turn, compaction, or active spawned child/grandchild subagent turn (`activeChildThreads`), and automatically restart the daemon once the entire subtree finishes (`noteBridgeIdle()` and next `attach()`). Detaching the last bridge or calling `SharedAppServerDaemon.shutdownAll()` on app exit closes stdin so the daemon exits cleanly via EOF.

## 回合与反向请求

主线程、子线程和手动压缩读取 `turn/completed` 中的 `turn.status`。可重试错误只更新状态，显式中断单独结算。新建、恢复、复制和收尾共用线程参数，只有收尾副本使用临时存储。

`ServerCall` 在分发和答复时核对进程代际、线程版本与回合。每个请求只能答复一次，失效请求和无人接收的请求共用各方法的取消结果。MCP 征询允许缺少回合 ID。未知方法返回 -32601。Code Mode 和电脑操作的步骤按线程归属，含 kind 的事件独立于坐标、租约和光标节拍。

## 桌面租约与后台运行时

内核环境更新等待后台命令、子线程、回合和压缩结束。单线程异步卸载用代际与令牌识别响应，超时通知全部等待者。单个等待者取消只撤回自己的等待。退出时冻结调度，结算任务及命令记录，刷新存档，再等待卸载和守护进程退出。

最后一个桌面租约释放时先关闭 stdin，让内核执行线程和命令清理；直接终止进程可能留下独立进程组中的命令。单线程卸载失败必须传递给恢复、删除和重配置调用方。

学习、摘要和知识库的 Python 运行时通过 WAI_APP_SERVER 选择同一打包二进制，另起独立的 exec 进程。握手后创建线程和轮次，按完成的助手条目收集正文，等轮次终态再判定结果。无人值守时明确拒绝需要交互的请求。保留有界诊断并回收临时进程，按 rollout 首行的 exec 来源清理过期记录。开发工具与随包 Python 脚本分目录维护，打包验证须覆盖后台入口。

验证独立后台运行时要覆盖失败轮仍有完整正文、输出含非 JSON 行、进程提前结束和超时回收。保留失败标记，限制诊断量，清理时按来源区分用户会话。纯渲染操作与完整学习管线共用文件锁，避免旧快照覆盖删除后的结果。

## Alternatives considered

按方法后缀识别审批可以自动接收新类型，但不同类型的授权结果结构不同。桌面只按完整方法名选择应答形状。

1. **Expose a local TCP/WebSocket or Unix domain socket listener on `wai-app-server` for both Swift and Python workers**: Would also let short-lived Python `evolve`/`skysight`/`wiki` runs reuse the daemon, but introduces a local IPC socket attack surface on a TCC-privileged helper process that `KernelPeers` trusts without tokens. Keeping the shared daemon on private anonymous stdio pipes inside `WAI.app` preserves the exact TCC and `KernelPeers` trust boundary while eliminating all persistent multi-process multiplication.
2. **Keep one process per lane (`main`/`side`/`bot`) and only pool within each lane**: Avoids per-thread `island_lane` config, but still spawns 3–4 concurrent `wai-app-server` processes and forces extra process restarts on wrapup forks and jobs.

## Consequences

- **Process & memory reduction**: Opening N side chats, ticket bots, jobs, and wrapup forks keeps `wai-app-server` at 1 process instead of N+1.
- **Faster session startup & switching**: Starting a new side chat or reconfiguring a session's model/provider becomes a single `thread/start` or `thread/unsubscribe` + `thread/resume` RPC rather than a full process spawn + handshake.
- **Security & isolation invariants preserved**: Single child PID registered in `KernelPeers`, full TCC inheritance from `WAI.app`, zero new listening sockets, strict per-`threadId` routing preventing cross-session tool execution, and full subagent subtree teardown on session close.
- **Verification**: Verified via `cargo test -p wai-core --lib` (`session::config_lock::tests`, `agent::control::tests`, `tools::handlers::island_common`), `cargo test -p wai-thread-store --lib`, `cargo test -p wai-app-server-protocol` (146 tests), `cargo test -p wai-app-server --test all thread_unsubscribe` (8 tests, including real-kernel subagent subtree unload, in-flight spawn during unload, shutdown-timeout closing-state retention + resumed turn execution, and `island_lane=job` rollout `originator` persistence), and the full Swift `WaislandTests` suite (586 tests, including 13 tests in `SharedAppServerDaemonTests`).
