# Agent Note: 会话记忆开关（memory_mode=disabled）跨管线隔离

Status: implemented

## Problem

用户在隐私会话里用 `/memories` 关闭记忆生成时，内核 `thread/memoryMode/set` 只阻断了 Rust 侧的 Phase 1 记忆抽取（`extract.py` 与 `wai/state` 的 `memory_mode = 'enabled'` 条件），而其它记忆与自进化消费链路仍会读取或整理该会话内容：

- `app-desktop/tools/evolve` 的 `pipeline.py`、`rebuild.py`、`sensor.py`、`profile.py`、`tasks.py` 与 `app-desktop/tools/wiki/wk_distill.py` 未过滤 `memory_mode = 'disabled'` 线程，隐私会话仍会进入 `episodes.jsonl`、`turns.jsonl`、`tasks.jsonl`、用户画像 `profile.jsonl`、技能蒸馏与知识库整理（含 36 小时回退任务视图）。
- 会话内模型自主调用 `remember` 工具时，`profile.py` 未校验调用方线程的 `memory_mode`，仍可直接写入共享画像。
- 桌面端 `SessionCenter+SidechatMemory.swift` 的侧聊后台收尾整理（`needsSidechatWrapup`）与 `SessionCenter+MainRotation.swift` 的主会话静置轮换收尾均未检查 `chat.memoryEnabled`。
- `ChatSession.memoryEnabled` 仅存内存且默认 `true`，重启或恢复历史会话时未从 `state_5.sqlite` 读回；且首轮未建线程前执行 `/memories` 会因 `requireThread()` 报错，无法在发送隐私内容前先关闭记忆。

## Decision

以内核 `state_5.sqlite::threads.memory_mode` 与 rollout `session_meta.memory_mode` 为跨进程唯一真相源，在 Swift 会话层、Python 自进化管线与知识库整理层统一执行 `memory_mode != 'disabled'` 约束：

1. **Swift 会话状态与生命周期**：
   - `ThreadTitleStore.memoryEnabled(of:from:)` 只读查询 `state_5.sqlite` 的 `threads.memory_mode`，在主会话恢复（`restoreMainSession`）与侧聊恢复（`importSession`）时先同步 `chat.memoryEnabled` 与 `AppServerBridge.syncMemoryModeState`，避免重启后状态回退或 `thread/resume` 覆盖开关。
   - `AppServerBridge.setMemoryMode(enabled:)` 在尚未建线程前允许直接记录本地状态，并在首轮 `thread/start` 与后续 `thread/fork` 通过 `memories.generate_memories = false` 下发内核；已有线程时仍走 `thread/memoryMode/set` RPC，关闭时立即取消该线程排队或在跑的侧聊收尾分身。
   - `needsSidechatWrapup` 要求 `chat.memoryEnabled == true`；主会话关闭记忆时静置轮换改用只写交接的 `mainRotateHandoffOnlyNotice`，换新线程或重置主会话时恢复默认开启。
2. **Python evolve 与 wiki 过滤**：
   - `turns.RolloutTrace` 解析全部 `session_meta` 行中的 `memory_mode`（后者覆盖前者），`sensor.py` 提供无外部依赖的 `disabled_memory_threads()`、`is_path_disabled()` 与 `is_thread_memory_disabled()`（只读 `PRAGMA query_only = ON` 查询 `WAI_STATE_DB`）。
   - `pipeline.capture` 与 `rebuild.collect_turn_data` 同时按 rollout `session_meta` 和 `state_5.sqlite` 跳过关闭记忆的会话；`pipeline.py`、`tasks.derive`、`sensor._rows`、`profile._gather` 与 `wk_distill`（`load_raw_memories` 与 `plan_units`）统一剔除已关闭记忆线程的历史记录，覆盖「聊到一半才关记忆」的场景。
   - `profile.remember()` 校验调用方 `thread` 是否处于 `memory_mode = 'disabled'`，命中即拒绝写入，阻断隐私会话内 `remember` 落入共享画像。

## Alternatives considered

- **仅在 Rust 内核 `island_memory.rs` 里拦截 `remember`，不动 Python 脚本**：虽然能给模型返回更具体的工具错误文案，但需要同步修改并重编内核二进制，且仍无法阻止 `evolve/pipeline.py`、`tasks.py`、`profile.py` 与 `wk_distill.py` 离线扫描 rollout 与 `stage1_outputs`。先在跨进程共享的 Python 落盘与扫描层统一兜底，无需重编内核即可堵住全部离线与在线入口。
- **把关闭记忆的线程 id 另存一份到 Swift `UserDefaults`**：实现简单，但与内核 `state_5.sqlite` 双写容易漂移，且 Python 后台管线无法读取 `UserDefaults`。复用内核既有 `threads.memory_mode` 字段与 rollout `session_meta` 可保证三端单一真相源。

## Consequences

- **收益**：用户可在新会话首轮发送前直接关闭 `/memories`，重启/恢复后状态不丢失；隐私会话不会再进入 Phase 1 抽取、侧聊后台收尾、主会话轮换写入、画像固结、技能蒸馏、知识库整理或会话内 `remember` 写入。桌面端无痕模式交互与视觉隔离见 [桌面端无痕侧聊交互与视觉隔离](../feature/2026-12-09-incognito-sidechat-mode.md)，相关机制详见 [主会话静置轮换与后台抽取](../architecture/2026-11-19-main-rotation-and-background-phase1.md) 与 [侧聊收尾整理分身](../architecture/2026-12-01-sidechat-wrapup-fork.md)。
- **代价与约束**：`remember` 工具在内核侧调用 `profile.py` 返回空时仍沿用现有通用失败提示；后续调整内核 `island_memory.rs` 时可补充「当前会话已关闭记忆生成」的专用提示，不改变底层拦截语义。
