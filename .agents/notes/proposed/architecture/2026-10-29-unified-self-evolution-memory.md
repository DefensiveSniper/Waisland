# Agent Note: 自进化记忆统一，单一作者、单一落点、单一投递口

Status: proposed

> 2026-11-23 重排：单一作者已落地，单一投递口（阶段 1 到 3）和单一落点（阶段 4）同日写完，真实目录 17:39 迁移完成。还差删除 `~/.wai/memories`，要用户确认。

## Problem

学到的东西已经有四种形态：画像（记「你」）、知识库（记「事」）、技能（记「做法」）、侧聊会话记忆。它们各自能用，
合在一起有五个问题，每条都能在代码里核实。

1. **同一批原料有两个潜在的固结者。** 内核 Phase 1 把每场会话抽成 `raw_memory`，写进 `memories_1.sqlite` 的
   `stage1_outputs`。evolve 的 `profile.py` 已经读它做画像固结；内核 Phase 2 若放行，会对同一批 `raw_memory` 再起一个
   固结子智能体，产出 `MEMORY.md`、`memory_summary.md`、`skills/`。现在靠岛无条件下发 `memories.use_memories=false`
   （`AppServerBridge.swift:727`）压住。但 `start.rs:69` 把 Phase 2 和读路径绑在同一个开关上，想要内核的读取协议就必然
   带上第二个固结者，`memory_summary.md` 里的 User Profile、User preferences 就和画像的「关于你」重复。
2. **学到的东西和它的原料散在六个根目录。** `~/.wai/evolve/`（画像、向量库、COOKBOOK）、`~/.wai/wiki/`、`~/.wai/skills/`、
   `~/.wai/sidechats/`、`~/.wai/memories/`，以及喂给画像固结的被动感知 `~/.wai/skysight/`。这些路径在 Swift 与 Python 里共有
   100 多处引用，分布在 30 来个文件；内核里还有一处读 skysight 事件流（`app_usage.rs:30`）。
3. **注入走岛自己的旁路，内核官方的投递口闲置。** 岛在起内核前把 `COOKBOOK.md` 与 `skysight/CURRENT.md` 拼进
   `instructions-merged.md`（`effectiveInstructionsFile`）。内核的 `ContextContributor`（`ext/memories`，在
   `build_initial_context` 里读 `memory_summary.md`）没人用，它带的读取协议也就用不上：何时查记忆、快速查询不超过
   4 到 6 步、凭记忆回答要标注可能过期。
4. **上游管线在本机从未产生过价值。** 59 行 `stage1_outputs` 的 `usage_count` 全空；全局固结作业最后一次运行在
   2026-07-04，之后每次 Phase 1 成功都把输入水位往前推，一直 `pending` 无人消费；`~/.wai/memories/` 只有空的
   `extensions/`。
5. **`raw_memory` 的大半内容没有下游。** Phase 1 的输出有固定小节：`Preference signals`、`Reusable knowledge`、
   `Failures and how to do differently`、`References`（`stage_one_system.md`）。现在只有画像的 `summary` 流读它，
   且只产出偏好、沟通、在做、常用四类；可复用知识和失败护栏没有任何消费者，满 30 天未被用过就被
   `prune_stage1_outputs_for_retention` 清掉。

## Proposal

> 2026-11-23 按现状重排。已经落地的不再列：Phase 2 停用、Phase 1 只在后台内核跑、主会话静置换线程、stage1 三节由知识库会话整理读取（见 [2026-11-19 笔记](../../implemented/architecture/2026-11-19-main-rotation-and-background-phase1.md)）。

evolve 是唯一的学习域和唯一的固结者。它把学到的东西渲染成一份 `~/.wai/evolve/memory/memory_summary.md`，内核经官方投递口（`ContextContributor`）读这份文件。内核只保留传感器（Phase 1）和投递口，自己不产出任何记忆内容。

**运行时不变量**：内核的记忆读路径只投递 evolve 渲染的文件。写入口不变：画像只经 `profile.py` 的 `commit()`，知识库只经合并回合，技能只经蒸馏与会话内修订，会话记忆只经 `session_memory_*`。

**非目标**：不改 Phase 1 的抽取逻辑；不移动内核运行状态（`memories_1.sqlite`、`state_5.sqlite`）；不改知识库的单写者与提案队列；不改画像存储与 `memory_update` 增量同步的格式；不改技能蒸馏门槛；不改 skysight 的采集与摘要。

### 阶段 1：内核开关（要重编内核）

1. 新配置 `memories.root`：`memory_root()`、`ext/memories` 的 `prompts.rs` 与 `local.rs`、`core/src/config/mod.rs` 的沙箱可读根都读它，缺省仍是 `codex_home/memories`。
2. 新配置 `memories.startup_pipeline`（缺省 true）：`start.rs` 读它决定要不要随 turn 起记忆启动任务。现在岛靠 `features.memories=false` 挡住启动任务，但读路径也要这个总闸，所以两者必须拆开。岛设 false，`extract.py` 的后台内核保持 true。
3. Phase 2 的判断只看 `consolidate_memories`，不再因 `use_memories` 触发。
4. 改写 `read_path.md`：去掉引用块、`MEMORY.md`、ad hoc 笔记；工具指向 `recall`、`wiki_search`、`wiki_read`、`remember`、`wiki_submit`；保留何时查、快速查询不超过 4 到 6 步、凭记忆回答要标注可能过期三条协议。正文控制在 1.5KB 以内。

### 阶段 2：渲染 `memory_summary.md`

`tools/evolve/memory_summary.py` 把已有产物拼成 `~/.wai/evolve/memory/memory_summary.md`，不调模型，读产物到替换文件全程持 `flock`。COOKBOOK 仍由 `render.py` 写，作为中间产物。首行保留 `<!-- profile_seq: N -->`，顺序即优先级：

1. `## 关于你`：现有选取规则不变（置信×新鲜度 ≥0.7，偏好与沟通保底 4 席，总席位 16，选中集内余弦 ≥0.80 去重）。
2. `## 常用实体`。
3. `## 最近在做`：`skysight/CURRENT.md` 的内容，skysight 开着时才有。
4. `## 知识库`：各分类的页数，加最近更新的页面，每页一行标题。

内核按 2500 token 掐中间，渲染端必须自己裁到预算内：先裁知识库，再裁最近在做，再裁常用实体，「关于你」不裁。

不列技能：内核的 `build_initial_context` 已经注入技能清单。不生成 `MEMORY.md`：知识库 260 页，检索由 `wiki_search` 和 `recall` 负责，再造一份 grep 用的目录没有读者。

刷新时机：学习管线一轮结束；`rollup.py` 写完 `CURRENT.md` 之后；设置里切换 skysight 时。

### 阶段 3：切到内核投递口（岛）

1. 岛下发 `features.memories=true`、`memories.use_memories=true`、`memories.startup_pipeline=false`、`memories.root=~/.wai/evolve/memory`。
2. `effectiveInstructionsFile` 只返回基础指令文件，不再拼 COOKBOOK 与 `CURRENT.md`，`instructions-merged.md` 不再生成。
3. 同步水位改读 `memory_summary.md` 首行：新线程第一轮之前、压缩开始之前各读一次作基线。内核在 `build_initial_context` 里读文件，时间在基线之后，所以内核读到的内容不会比基线旧，最坏只是 `memory_update` 重发一条已有的变化。
4. 摘要在不在上下文由内核保证：`ContextContributor` 增加 `presence_marker`，记忆扩展返回摘要的开始标记。稳态路径每轮查历史里的开发者消息，没有这个标记就调一次贡献者补上。这样切换前的旧线程恢复后拿到完整摘要，不受附加上下文 1000 token 的限制，也不会重复。
5. 水位规则：
   - 本轮带的同步在内核发出这一轮的 `userMessage` 时才算送到。轮前压缩失败时附加上下文不进历史，也没有这个事件，下一轮重发。
   - 压缩完成后水位退回压缩开始时的序号，下一次同步不排除本线程，把压缩丢掉的自己写的记忆补回来。轮前压缩成功的那一轮带的同步也按没送到处理，下一轮会重发一次，内容相同，这是有意的。
   - 恢复时从 rollout 找上下文里最后一个序号：最后一次压缩之后的开发者消息，其次是压缩记录里的开发者消息，工具输出和用户消息里的不算。线程压缩过或没找到序号时，下一次同步不排除本线程。
   - 撤回轮次后水位退回基线，下一次同步不排除本线程。
   - 关掉学习后不再发 `memory_update`。这个进程的内核没注入摘要时没有基线，不发增量。

### 阶段 4：目录迁移

`~/.wai/wiki`、`skills`、`skills_disabled`、`sidechats`、`skysight` 搬到 `~/.wai/evolve/` 下。目录规则只有一条，岛的 `DataLayout.directory`、内核的 `learned_data_dir`、脚本的 `tools/runtime/learned_paths.py` 各实现一份：`evolve/.layout` 存在，或新目录在而旧目录不在时用新位置，否则用旧位置。岛和脚本认 `WAI_SKILLS_ROOT`、`WAI_SKYSIGHT_ROOT`、`WAI_WIKI_ROOT` 覆盖；内核不读这些变量，只把它们传给子进程。

App 启动时、起任何内核之前调一次 `DataLayout.migrateAtLaunch()`：有其他 WAI 内核或工具脚本在跑就这次不迁；新旧目录同时存在就一个都不动，继续用旧位置并提示；否则逐目录同卷 `renamex_np(RENAME_EXCL)`，最后写 `.layout`。`~/.wai/memories` 里的 Phase 2 旧产物跟用户确认后删除。

阶段 1 到 3 不依赖这一步。

## 相关笔记

- [LLM Wiki 知识库支柱](../../implemented/architecture/2026-10-14-llm-wiki-knowledge-pillar.md)：部分重叠。根目录从 `~/.wai/wiki/` 迁到 `~/.wai/evolve/wiki/`；「知识库不注入」仍成立，注入的只是目录，页面全文仍靠工具按需读。
- [共享记忆的增量同步与侧聊会话记忆](../../implemented/architecture/2026-10-26-shared-memory-sync-and-sidechat-memory.md)：部分重叠。侧聊记忆目录迁到 `evolve/sidechats/`；`memory_update` 机制不变，快照序号的来源由 COOKBOOK 首行改为 `memory_summary.md` 首行。
- [技能会话内修订](../../implemented/architecture/2026-10-28-skill-revision-in-session.md)：部分重叠。技能根迁到 `evolve/skills/`，其余不变。
- [删除配方车道](../../implemented/simplification/2026-10-28-remove-recipe-lane.md)：部分重叠，仅技能根路径。
- [知识库通知进主会话](../../implemented/architecture/2026-10-24-wiki-inbox-notices-to-main.md)：仅涉及知识库路径，机制无关。

## Acceptance criteria

1. 岛的内核不起记忆启动任务，`extract.py` 的后台内核照常抽取；`consolidate_memories` 没开时 `phase2::run` 不进入。
2. 新起的主会话、侧聊、工单 bot、定时任务，初始上下文里含 `memory_summary.md`；压缩后重新注入的是当时最新的文件；`instructions-merged.md` 不再生成。
3. `memory_summary.md` 不超过 2500 token，不被内核截断；预算不够时按知识库、最近在做、常用实体的顺序裁，「关于你」的席位规则不变。
4. 同一条画像事实在初始上下文里只出现一次；换线程与压缩之后，快照之后的画像变化都能经 `memory_update` 到达模型。
5. 目录迁移完成后 `~/.wai/` 下不再有 `wiki`、`skills`、`skills_disabled`、`sidechats`、`skysight`、`memories`；设置页、知识库工具、技能加载、侧聊会话记忆、Drive 镜像照常工作；运行代码都经上面那条目录规则取路径，没有旧路径的字面量。
6. `cargo test` 覆盖新配置项与读路径开关；evolve、知识库的 Python 测试通过；新增渲染预算测试；迁移在真实数据的克隆上演练。
7. `docs/Architecture/memory-and-evolve.html` 与 `information-flow.html` 同批更新，后者按同一路径重新发布。
