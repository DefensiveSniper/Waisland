# Agent Note: 后台单轮任务的精简系统提示词、零默认注入与按角色缓存键

Status: implemented

## Problem

WAI 的 12 个后台单轮 LLM 任务（SkySight 10m/6h/日报/信号研判、演示录制蒸馏、画像固结与灰区去重、对抗式技能蒸馏、Wiki 合并/概览/会话整理、记忆 Phase 1 唤醒轮）均通过 `app_server_turn.py` 拉起隔离的 `wai-app-server` 子进程执行。此前它们存在三处结构性 Token 浪费与安全冗余：

1. **前台完整上下文透传给后台**：每次后台单轮默认发送完整的 31 KB 前台系统提示词（`prompt.md`）、技能目录、权限说明、协作模式说明、环境上下文、记忆注入与 `AGENTS.md`，实际任务规则反而塞在 `user` 消息里，每次调用凭空多出 10K–22K 输入 Token。
2. **`update_plan` 残留工具定义**：`text_only=True` 已清空 `environments` 并关闭各类 feature，但 `PlanHandler` 无条件注册，导致后台请求的 `tools` 数组仍非空。
3. **跨次调用无法复用前缀缓存**：每次子进程启动生成全新 `thread_id` UUID 作为 `prompt_cache_key`，相同角色的周期性后台任务（例如每 10 分钟一次的 SkySight 摘要）永远冷启动、缓存命中率为 0；同时 `extract.py` 的 Phase 1 唤醒轮未开 `text_only=True`，携带全量工具与系统提示词只为让模型回复 `OK`。

## Decision

1. **内核纯文本后台支持与角色缓存键**：
   - `wai/core/src/session/session.rs`：`ModelClient::with_prompt_cache_key_override` 在非 guardian 会话下读取环境变量 `WAI_PROMPT_CACHE_KEY`，让同一后台角色跨进程复用固定 `prompt_cache_key`。
   - `wai/core/src/tools/spec_plan.rs`：`PlanHandler`（`update_plan`）改为仅在 `environment_mode.has_environment() || config.include_collaboration_mode_instructions` 时注册，确保纯文本后台回合 `tools` 为空数组。
2. **`app_server_turn.py` 精简后台模式与 `baseInstructions` 透传**：
   - `text_only_overrides()` 追加关闭所有前台默认注入：`features.code_mode_only=false`、`features.personality=false`、`features.memories=false`、`memories.use_memories=false`、`include_permissions_instructions=false`、`include_apps_instructions=false`、`include_collaboration_mode_instructions=false`、`include_environment_context=false`、`skills.include_instructions=false`、`project_doc_max_bytes=0`。调用方的 `config_overrides` 排在之后，可按需覆盖（如 `extract.py` 显式打开 `features.memories=true`）。
   - `run_turn()` 与 `run_turn_result()` 新增可选关键字参数 `system_prompt`（映射为 `thread/start` 的 `baseInstructions`）与 `cache_key`（写入子进程 `WAI_PROMPT_CACHE_KEY`）。
3. **12 个后台任务全部拆分专用系统提示词与固定缓存键**：
   - 采用**英文骨架 + 明确 `Output language: Simplified Chinese` 约束 + 保留既有协议哨兵/JSON schema/信任边界**的设计：静态规则进入 `system`（`baseInstructions`），`user` 消息仅承载动态观测/提案/轨迹数据。
   - 各任务固定 `cache_key`：`bg-skysight-10m`、`bg-skysight-6h`、`bg-skysight-daily`、`bg-skysight-signals`、`bg-record-distill`、`bg-evolve-profile`、`bg-evolve-profile-dedup`、`bg-evolve-skill-distill`、`bg-wiki-merge`、`bg-wiki-overview`、`bg-wiki-distill`、`bg-evolve-extract-wake`。
   - `evolve/extract.py` 启用 `text_only=True` 与极简唤醒提示词，同时通过后置 `config_overrides` 保留 `features.memories=true` 触发内核 Phase 1 记忆抽取管线。

## Alternatives considered

- **继续把角色规则留在 `user` 消息，仅靠空 `baseInstructions` 省掉 `prompt.md`**：能砍掉 31 KB 前台提示词，但规则与数据混在 `user` 层，既削弱了 `system` vs `user` 的指令层级（不利于抵御屏幕/投稿内容里的间接提示词注入），也无法利用 Anthropic 在 `system` 块尾部的缓存断点跨次命中。
- **使用全中文撰写全部 12 套后台系统提示词**：可读性略直观，但主流模型在指令层级、结构化 JSON/哨兵严格遵循、防注入边界上的后训练对齐以英文为主，且英文系统提示词同语义 Token 少约 15%–30%。采用英文指令骨架配合显式简体中文输出规则兼顾遵循稳定性、安全边界与低 Token 消耗。
- **让 `signals.py` 开放只读工具在研判时按需查日历/提醒**：会重新把工具定义引入不可信屏幕数据的研判轮，扩大注入攻击面且增加往返延迟。当前架构由 Swift 确定性读取未来 14 天 EventKit 日历与提醒并经 stdin 注入 `signals.py`，零工具即可完成全部研判。

## Consequences

- **收益**：每个后台单轮调用削减约 10K–22K 无效系统前缀 Token，`extract.py` 唤醒轮降至不足百 Token；同类后台任务跨次执行可复用前缀缓存；系统指令与不可信屏幕/投稿数据严格分层。
- **代价**：各任务的静态规则现分布于各自模块的 `*_SYSTEM_PROMPT` 或模板文件（`profile_extraction.md`、`skill_extraction.md`），调整规则需确保不破坏既有哨兵与 JSON 字段契约；重编 release 版 `wai-app-server` 并重新打包 `WAI.app` 后，内核侧两项变更才会在安装包中生效。
- **验证**：`cargo test -p wai-core --lib tools::spec_plan`（28/28）、`cargo check -p wai-app-server`、`py_compile` 全量语法检查，以及 `test_rollup_speech_daily.py`、`test_skill_store.py`、`test_identity_gate.py`、`test_profile_history.py`、`test_runtime_clients.py`、`test_skill_distill.py`、`test_refine_parse.py`、`test_wiki.py` 全部通过。
