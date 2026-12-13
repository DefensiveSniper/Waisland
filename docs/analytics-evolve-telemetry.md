# analytics 转本地：内核第一手结构化事实喂 evolve

> 状态：doing
> 立项日期：2026-08-20
> 改动日期：2026-09-15
> 起因：D-1 裁剪清点到 `wai/analytics` 时，用户裁决**不删**——「这是 evolve 做自进化输入的
> 重要资产」。本文记录这条改造的现状盘点、方案与待决项。
>
> 关联：`docs/wai-directory-pruning-inventory.md` §14（把 analytics 移出删除清单的记录）、
> `docs/done/self-evolution-BUILDLOG.md`（evolve 闭环本体）、
> `docs/done/skysight-jarvis-multimodal-prd.md`（D6「禁止从散文反推」的出处）。


## 终态摘要

**范围**：内核结构化事实（`~/.wai/evolve/kernel-facts.jsonl`）作为 evolve 的第一手输入；evolve 解析器认
`custom_tool_call`；学习单位从单轮 episode 扩到带上下文的任务。

**现行方案**
- 内核事实
  - `wai/analytics/src/local_sink.rs` 写入：白名单投影、不落自由文本、`O_APPEND` 行原子追加、32MB 滚一代。
    回合级 kind：`turn_summary` / `turn_resolved_config` / `turn_token_usage` / `turn_error` / `skill_invoked` /
    `compaction` / `app_used` / `hook_run` / `tool_call` / `tool_sandbox` / `skill_catalog`；线程级 kind：`memory_extraction`（turn_id 为空）。
  - `tool_call`：`core/src/tools/registry.rs` 派发处，逐次调用记 call_id、工具名、code mode 单元 ID、耗时、
    completed / unsuccessful / errored / rejected、shell 退出码、MCP 服务器。
  - `tool_sandbox`：`core/src/tools/orchestrator.rs`，运行时判定为沙箱拒绝时记 denied / timed_out / signal / escalated 与两段耗时。
  - `skill_catalog`：`core-skills/src/render.rs` 线程启动渲染，记启用数、放进上下文数、省略数、截断描述数与字数。
  - `memory_extraction`：`memories/write/src/phase1.rs`，记作业状态、耗时、token 分项。
  - `wai/otel` 已整体移除：SessionTelemetry 管线、全部指标与事件埋点、`[otel]` 配置段与 schema、
    `runtime_metrics` 特性开关（进 `REMOVED_FEATURE_KEYS`，老 config 静默忽略）、app-server 的 otel 日志层、出站 `traceparent` 注入。
- evolve 解析
  - evolve 与 eval 共用的 rollout 解析器（`app-desktop/tools/eval/score.py`，JS 切分在同目录 `code_mode.py`）
    认 `function_call` 与 `custom_tool_call`：code mode 单元按内核状态头判成败，嵌套 `tools.*` 调用从 JS 源码静态切出；
    `apply_patch` 认 `Exit code:` 头与 `apply_patch verification failed` 文案。
- 回合层 `turns.jsonl`：capture 对每个带用户原话的已定性轮次（含纯聊天轮）追加一行——线程 ID、轮序、前一轮、起止时间、
  完成 / 放弃、原话、助手末段正文（300 字）、工具调用数、`update_plan` 步骤、episode_id。账本缺失时 `load_state` 触发一次重建。
- 任务层 `tasks.jsonl`（`tasks.py`，每轮整体重算，零模型调用）
  - 合并：同线程下一句是纠正 / 延续 / 追问 / 指代，纯聊天后的 ≤12 字短指令，前轮失败后的 ≤30 字短句，10 分钟内的 ≤20 字短句。
  - 切开：换线程；无标记的句子隔 3 小时以上；其余无标记新句。带标记但隔 3 小时以上、或紧跟上一轮的完整新句，标「边界存疑」留给语义判定。
  - 记录：目标原话与聊天铺垫、纠正原话、逐轮轨迹、被纠正否掉的做法（`rejected_paths`）、失败分支、
    结局（success / success_after_correction / rejected / failed / abandoned / chat）、证据（纠正、前轮失败、插话数、精确 👍/👎、审批取消）、内核事实汇总。
- 事实摄取：已捕获轮次（含纯聊天轮）都记入 `state.kernel_facts`，每轮挂回 episode；`session_source=Exec` 的线程整条丢弃；
  逐次调用事实按键去重累积；线程级事实入 `state.thread_facts`。`rebuild.py` 带过事实账与蒸馏水位。
- 岛侧精确归属：👍/👎 写 thread_id + turn_id（实时轮由 `turn/start` 响应回填，resume 从 rollout 的 `session_meta` / `task_started` 还原）；
  审批记录写 thread_id / turn_id / item_id。带 turn_id 的反馈以最后一次点击为准，旧记录仍按关键词 + 6 小时窗口归因。

**关键取舍**
- 迁移事件形态而非指标形态：otel 指标只带 model / originator / session_source 等低基数标签，挂不回 episode。
- shell 成败不改 `ExecCommandToolOutput::success_for_logging`（它还决定 post-tool-use hook 与扩展的工具生命周期回调），
  事实里单独带退出码。
- 落点用 kernel-facts，不用 `logs_2.sqlite`：后者每线程约 10MiB、保留 10 天，工具输出全文会把旧行挤掉。
- 协议里的 `trace` 字段（JSON-RPC 请求、`Submission`、`W3cTraceContext`）与 `ThreadStartParams.serviceName` 保留为可接收不消费：
  删字段要改协议 schema，岛本来就不发。
- 任务层 P1 只用确定性规则，拿不准的边界打标，不在此处调 embedding；蒸馏、画像、skill 评分仍吃 episode。

**已否证 / 教训**
- ❌ otel `tool_result` 的成功位不能当 shell 成败：`ExecCommandToolOutput` 恒报 true，而岛上约 81% 的工具调用是 shell。
- ❌ 移除 otel 省不下依赖大头：tonic / prost / hyper 由 `wai-config` 自身引入；实际 `Cargo.lock` 少 219 行，helper 小 3.0MB。
- ❌ 改解析器不会自动回填历史：`capture` 对没产出 episode 的回合也记入 `processed_turns`，历史需 `rebuild.py` 重建。
- ❌ 只认「开头是这个/那个/刚才」与纠正词切任务，会把大量追问切成新任务：665 个非首轮 episode 只有 175 个并进多轮任务；
  补上追问（为什么 / 怎么 / 你… / …呢）与 10 分钟短句规则后为 344。
- ❌ 事实只挂在当轮内存里的 episode 上会丢：episode 行不带事实，下一轮重读账本就看不到 `steer_count`，必须从状态每轮挂回。

**遗留问题**
- 真实数据 1022 个任务里 360 个边界存疑，待接本地 embedding 判定；下游（蒸馏、画像、skill 评分）改吃任务尚未做。
- `tool_sandbox` 只覆盖运行时判定出的拒绝：unified exec 进程在检查窗口之后才退出时（离屏探针里 `touch` 只读目录），按普通非零退出记账。
- 完成状态的 exec 单元里，嵌套调用的 `tool_call` 带 cell_id，但 rollout 只在挂起单元的状态头里写 cell ID，逐步对齐未做，任务层只汇总到轮。
- 分叉线程的首个新回合与原线程上下文断开（turn_id 去重后，前序回合归原线程）。
- `turn_profile` 投影传入空 thread_id，每条都按孤儿丢弃（字段已含于 `turn_summary`）。
- 新事实与岛侧 ID 在重启岛（新 helper + 新 Swift）之后才开始产生；此前的反馈与审批记录没有 ID。

## 过程日志

> 2026-08-20 至 2026-08-25 的记录为旧式原文（§1–§6），原样保留；此后按日期追加。

## 1. 一句话

`wai/analytics` 已经在内核内部把会话事件归约成**结构化事实**，但唯一出口是
ChatGPT 的分析端点——在本机恒为死路。把这个出口从 HTTP 换成本地落盘，
evolve 就能拿到它现在只能从 rollout **文本反推**的那些量。

## 2. 现状盘点

### 2.1 analytics 有什么（2026-08-20 实测）

| 指标 | 值 |
|---|---|
| 总行数 | 9,586（生产 **5,104** / 测试 4,482） |
| 构成 | `reducer.rs` 2,653 · `events.rs` 1,090 · `facts.rs` 540 · `client.rs` 481 · `accepted_lines.rs` 256 · `lib.rs` 84 |
| 埋点方法 | **25 个** `track_*` |
| 真实调用点 | **49 个**（app-server 23 · core 19 · core-plugins 2 · core-skills 1） |
| 引用 `wai_analytics` 的文件 | 37 |

25 类事件按域分：

- **JSON-RPC 全链路**：`track_request` / `track_response` / `track_error_response` /
  `track_server_request` / `track_server_response` / `track_server_request_aborted` /
  `track_notification`（按方法白名单过滤，只收 turn 与 item 相关的）
- **Turn 层面**：`track_turn_token_usage` · `track_turn_profile` · `track_turn_resolved_config` ·
  `track_turn_codex_error` · `track_compaction`
- **工具与能力**：`track_skill_invocations` · `track_hook_run` · `track_app_used` · `track_app_mentioned`
- **插件生命周期**：`track_plugin_installed` / `_uninstalled` / `_enabled` / `_disabled` / `track_plugin_used`
- **其它**：`track_initialize` · `track_subagent_thread_started` · `track_guardian_review` ·
  `track_effective_permissions_approval_response`

`facts.rs` 里已成型的事实类型：`TurnResolvedConfigFact`、`TurnTokenUsageFact`、`TurnProfileFact`、
`TurnCodexErrorFact`、`HookRunFact`、`CodexCompactionEvent`、`CodexTurnSteerEvent`、
`SubAgentThreadStartedInput`、`TrackEventsContext`。
`reducer.rs` 还自带 skill 归一：`skill_id_for_local_skill()` / `normalize_path_for_skill_id()`。

### 2.2 为什么现在是死的

```rust
// analytics/src/client.rs:63-70 —— 队列消费循环
tokio::spawn(async move {
    let mut reducer = AnalyticsReducer::default();
    while let Some(input) = receiver.recv().await {
        let mut events = Vec::new();
        reducer.ingest(input, &mut events).await;      // ← 归约已完成
        send_track_events(&auth_manager, &base_url, events).await;  // ← 唯一出口
    }
});
```

`send_track_events` 内部（`client.rs:416`）：

```rust
if !auth.uses_codex_backend() { return; }
let url = format!("{base_url}/codex/analytics-events/events");
```

本机 `model_provider="local"` + `requires_openai_auth=false` → `uses_codex_backend()` 恒 false，
**5,104 行生产代码的全部产出在这里被丢弃**。构造侧还叠了两道：
`app-server/src/analytics_utils.rs` 传 `config.chatgpt_base_url` + `config.analytics_enabled`，
`app-server/src/main.rs:94` 传 `default_analytics_enabled = false`。

### 2.3 evolve 现在吃什么

`app-desktop/tools/evolve/pipeline.py` 三源，均带 watermark 幂等：

| 源 | 形态 | 产出 |
|---|---|---|
| rollout 文件 | `turns.rollout_paths(SESSIONS)` 按版本重读、按 turn_id 去重 | `episodes.jsonl` |
| `feedback.jsonl` | Swift 写（thumbs），按字节偏移增量 | 归因到 episode |
| `approvals.jsonl` | Swift 写，按字节偏移增量 | 审批信号 |

episode 字段：`episode_id · schema · turn_id · session_path · originator · created_at ·
intent_raw · intent_norm · app · is_system_app · steps · struggle · winning · failed_branches · outcome`。

### 2.4 缺口

evolve 的 episode 是**从 rollout 文本反推**出来的。而 skysight PRD 的设计约束 **D6 明写
「禁止从散文反推」**——analytics 恰好是这条约束的解药：它是内核第一手的结构化观测。

具体地说，下列量 evolve 现在拿不到或只能靠解析猜：

- **每轮 token 用量**（`TurnTokenUsageFact`）——现在要么解析 rollout，要么走 `thread/tokenUsage/updated`
  但那只到岛、不落 evolve
- **每轮生效配置快照**（`TurnResolvedConfigFact`：模型、effort、权限档）——判断「同一意图在不同
  配置下的成败差异」的必要维度
- **每轮性能画像**（`TurnProfileFact`）
- **结构化错误**（`TurnCodexErrorFact`）——比从散文里 grep "error" 可靠
- **skill 调用频次**（带 `skill_id` 归一，evolve 的 skill 车道正缺这个反馈信号）
- **hook 运行 / compaction 事件 / 子 agent 起线程**
- **权限审批的内核侧裁决**（`track_effective_permissions_approval_response`）——与 Swift 写的
  `approvals.jsonl` 互为印证，后者是 UI 侧视角

## 3. 方案：换出口，不动埋点

**最小改动是一行**：把 `send_track_events(...)` 换成本地 sink。埋点、reducer、事实类型全部
原样保留，49 个调用点零改动。

```text
[49 个 track_* 埋点] → mpsc 队列 → AnalyticsReducer::ingest() → Vec<TrackEventRequest>
                                                                    ↓
                                         现在：send_track_events() → ChatGPT（死路）
                                         改后：本地 jsonl/sqlite     → evolve 第四源
```

配套要动的：

1. `AnalyticsEventsQueue::new()` 去掉 `auth_manager` / `base_url` 两个参数（本地 sink 不需要）
2. `analytics_utils.rs` 与 `main.rs:94` 的 gating 语义反转——`analytics_enabled` 从「向上游发送」
   改为「本地记录」，默认值需重新裁决
3. `pipeline.py` 增加第四源，watermark 沿用 `feedback.jsonl`/`approvals.jsonl` 的字节偏移模式

## 4. 待决项（动手前必须定）

**D1 —— 落盘用什么形状？** `TrackEventRequest` 是 OpenAI 的上行 wire schema，原样持久化等于把
外来形状焊死进本地资产。三个选项：
  a) 原样落 `TrackEventRequest`——零改动，但形状受制于人
  b) 在 sink 处翻译成本地 record——多一层映射，形状自主
  c) **落 reducer 之前的 `AnalyticsFact`**——保留最原始信息，归约逻辑留给 evolve
  倾向 (c)：reducer 的归约是为上游报表服务的，evolve 的需求未必同构。

**D2 —— 落在哪、谁负责轮转？** 候选 `~/.wai/evolve/kernel-facts.jsonl`（与现有三源同目录）
或独立 `~/.wai/analytics/`。**硬约束：岛是每会话一个 bridge 子进程**（见
`docs/done/multi-session-plan.md`），会有 N 个 app-server 并发写同一文件 →
必须用 `O_APPEND` 行原子追加，与现有 jsonl 源同构。还需要尺寸上限与轮转，否则无限增长。

**D3 —— 隐私边界。** 需逐类核对事件里是否携带 prompt 正文/路径/文件名。上游有
`config.otel.log_user_prompt` 这类闸，analytics 侧的对应闸要确认。本地落盘不外发，但
evolve 的蒸馏会把内容喂给模型，等价于二次外发——**这条必须在落盘前收口**。

**D4 —— 与 `rollout-trace` 的关系。** 裁剪台账 §10.7 把 `rollout-trace`（12,033 行）单列，
判据是「Rust 版 evolve 是否消费 trace bundle」。本改造若成立，evolve 的结构化输入由
analytics 提供，**可能直接给 rollout-trace 判死刑**——两件事应一起决策，别各判各的。

**D5 —— 去 Codex 化的顺序。** `TurnCodexErrorFact`、`CodexCompactionEvent`、
`CodexTurnSteerEvent` 三个类型名带 Codex，`/codex/analytics-events/events` 端点串也在。
改名属 D-4 的机械改名批次，与本改造无依赖，但别在本改造中途混做。

## 5. 明确不做

- 不删 analytics（本文档的起因）
- 不动 49 个埋点调用点
- 不在本改造里加新埋点——先把已有的接出来，看 evolve 实际用得上哪些再谈扩充
- 不做岛内用量面板——那是消费侧，属另一条线

## 6. 变更记录

**2026-08-20 建档**：完成 analytics 现状全量盘点（9,586 行 / 25 类事件 / 49 调用点 / 37 引用文件）、
死路根因定位（`client.rs:416` 的 `uses_codex_backend` 闸）、evolve 现有三源与字段清点、
缺口分析与最小改造方案，列出 D1–D5 五个待决项。
**验证**：所有数字均为在 `wai/` 下实测（grep/wc 逐项核对，已剔除 `track_delta`、
`track_current_turn_event`、`track_singleton_source` 等同名无关方法）；死路判据经
`analytics/src/client.rs` 源码逐行确认；evolve 三源经 `app-desktop/tools/evolve/pipeline.py`
与 `~/.wai/evolve/` 实际文件对照。**本次只建档，零代码改动。**

**2026-08-25 交付并归档**：D1–D5 五个待决项全部落地，实现见 commit `90000ce`
（`feat(analytics): 内核第一手事实落本地，接成 evolve 第四源`）。
- D1 取 (c′)：只投影 Custom 那半边（token 用量、生效配置、结构化错误、skill 调用频次），
  协议原始流不落——那等于把 rollout 抄一遍。
- D2：出口改 `~/.wai/evolve/kernel-facts.jsonl`，O_APPEND 行原子追加、32MB 滚一代。
- D3：白名单式投影、**默认拒绝**；当场拦下 `TurnCodexError.subreason` 与 `turn_error`
  两处可能带 provider 原始响应体的真泄漏，另排除 `permission_profile_cwd` / `skill_path`。
- D4：不接 rollout-trace——查明它只在「子 agent 经 ThreadSpawn 派生且非 resume」时启用，本机从未产出过 bundle。
- D5：删除整条云端上行（`send_track_events` 等 + `/codex/analytics-events/events` 端点串），
  `analytics_enabled` 语义翻转为「本地记录」，数据不出本机。
- 消费侧：evolve `ingest_kernel_facts` 按 `turn_id` 挂回 episode（未匹配暂存封顶 2000 条、轮转后从头重读）；
  `struggle.py` 接入 `steer_count`（用户中途插话＝不满意的直接证据）。
- 如实记录的缺口：`SubAgentThreadStarted` 是 thread 级事件、无 `turn_id`，按「turn 必填」落不了盘，**当前无覆盖**。

**验证**：`wai-analytics` 77 项、`wai-app-server` 174 项全过；evolve 11 个测试文件全绿
（新增 `test_kernel_facts.py` 8 项）。`wai-core` 失败从 7 降到 6，本次引入的那例已修，
其余为既存 4 例 + 2 例 flaky（与 analytics 无关）。**完成时间：2026-08-25。**

## 2026-09-11 · otel 盘点、解析器认 custom_tool_call、episode 上下文诊断

**1. otel 指标盘点**：共 94 个指标名，分 13 组（模型请求与流式、回合、工具、线程与启动、skill、记忆、
任务类型、子代理、Guardian、hooks、目标、插件、存储）。指标默认标签为 auth_mode / session_source / originator /
service_name / model / app_version，不含 thread / turn / call ID。另有 42 个事件埋点（带 call_id 与会话 ID）。
**验证**：脚本扫全仓非测试代码的 `counter/histogram/record_duration/start_timer` 调用，常量逐个解析，
动态名（rollout 压缩、sqlite 遥测、MCP 工具列表、插件同步、目标状态）逐处读源码补齐。

**2. kernel-facts 盘点与重复项**：投影 9 类、落盘 6 类（8/25 起：turn_resolved_config 997、turn_summary 997、
turn_token_usage 993、skill_invoked 40、turn_error 7、compaction 2）。与 otel 重复：`codex.turn.token_usage`、
`codex.turn.e2e_duration_ms`、`codex.turn.tool.call`、`codex.conversation.turn.count`、`codex.api_request` 次数、
`codex.conversation_starts` / `codex.thread.started`、`codex.user_prompt`、`codex.task.compact`、`codex.skill.injected`、
`codex.hooks.run`、`codex.mcp.call` 次数。997 回合里岛前台 131 回合（全部 approval=never、full_access），其余 866 回合为后台。
**验证**：读 `local_sink.rs` 投影代码；逐 kind 统计本机 `kernel-facts.jsonl`；`kf_pending` 按 provider 归属统计。

**3. 迁移可行性**：四类事实的发射点均已确认——`ToolInvocation` 带 session / turn / call_id / source（含 cell_id），
沙箱结果在 `tools/orchestrator.rs`，skill 目录预算在 `core-skills/src/render.rs` 的线程启动副作用，
记忆抽取在 `memories/write/src/phase1.rs`。整体移除面：13 个 crate 依赖 wai-otel，67 个非测试文件、约 309 行引用。
链路追踪一半在岛上不产生效果：出站 `traceparent` 注入依赖未安装的全局传播器，岛不发 JSON-RPC `trace` 字段，
rollout 的 turn_context 不含 trace_id。
**验证**：读源码确认发射点与传播器依赖；抽 9 月 10 个 rollout 核对 turn_context 字段。

**4. 解析器认 custom_tool_call（已完成）**：改 `score.py`（调用建模、输出头判定、`load_session`）、
`turns.py`（回合解析）、`episode.py`（exec / apply_patch 的胜出命令），新增 `code_mode.py`（JS 调用切分）；
`READ_KLASS` 收为 `score.py` 单一来源。只认输出头部元数据，脚本打印内容里的同形文字不参与判定。
**验证**：`test_turns.py` 新增 5 项（状态头判定、挂起单元由 wait 定性、apply_patch 退出码与校验失败、
只更新计划的单元不作胜出步、JS 字面量切分），合计 16 项通过；evolve 目录 11 个测试文件单独运行全部通过。
真实 rollout 改动前后对照（完成回合 1423）：工具调用 7839→8590，exec 53→580，apply_patch 0→229，
失败调用 668→751，episode 886→914，struggle_success 95→103；嵌套 computer 调用 0→165（完成回合 79、未完成回合 86，
与源码正则计数一致）。

**5. episode 上下文诊断与任务层方案（方案待定）**：914 条 episode、568 个线程——67% 不是线程首轮；
16% 以「这个/那个/刚才/上面/之前」开头；提示词中位 34 字、四分位 17 字；33 条是纯聊天回合之后的 ≤12 字短指令；
严格口径下 41 次「前一回合 struggle_fail/abandoned → 后一回合成功」，只有 5 次被标 struggle_success；
下一句以「不对/不是/不行/还是不」开头的 10 条里 8 条被标 clean_success 或 minor。
可复用的上下文来源：纯聊天回合、下一句用户反应、`memories_1.sqlite` 110 个线程的 `rollout_summary`（均长约 5.1k 字）、
`update_plan` 步骤、压缩摘要。方案：回合层补线程 ID、序号、前后链接、下一句反应、计划步骤（确定性、零 token）；
任务层按延续/纠正/指代/前轮失败合并相邻回合，记录目标、纠正、跨回合轨迹、结局与证据；
意图归一用模型目标 + embedding 聚类替代关键词表；下游蒸馏、画像（纠正作为新流）、skill 成效评分改吃任务。
**验证**：新解析器重放全部真实 rollout；正则口径抽样人工核对后改用严格口径。

完成时间：2026-09-11

## 2026-09-14 · 解析器改动进包并重建

**6. 重新打包与重建**：`build-app.sh release` 重打包，包内 tools 带上 `code_mode.py` 与新版解析器。`rebuild.py` 先补上
蒸馏水位带过（`distilled` / `skill_distilled` / `skill_distill_tries`），再重建真实数据：episode 1015、完成回合 1561、
配方 2、连招 24、实体 93，旧派生数据进 `backups/`。
**验证**：`test_turns.py` 的重建用例断言三项水位原样带过；evolve 11 个测试文件全过。
完成时间：2026-09-14

## 2026-09-15 · otel 迁入 kernel-facts 并整体移除

**7. 四类事实**：`wai/analytics` 新增 `ToolCallFact` / `ToolSandboxFact` / `SkillCatalogFact` / `MemoryExtractionFact`
与对应 `track_*`；`local_sink.rs` 新增四个投影，`memory_extraction` 列为线程级 kind（turn_id 允许为空）。
发射点：`tools/registry.rs` 派发结束（`ToolOutput::exit_code()` 新增默认实现，`ExecCommandToolOutput` 返回退出码）、
`tools/orchestrator.rs` 各拒绝 / 升级分支、`core-skills/src/render.rs` 线程启动渲染、`memories/write/src/phase1.rs` 作业包装。

**8. 移除 otel**：删 `wai/otel` crate 与 workspace 依赖（opentelemetry 系列、tracing-opentelemetry）；13 个 crate 的
SessionTelemetry 参数、字段与全部埋点；`otel_init`、`[otel]` 配置段与 schema、`runtime_metrics` 开关；app-server 的
otel 日志层、请求 span 远端父级挂接、`default_analytics_enabled` 启动参数；wai-client 出站 `traceparent` 注入；
纯 otel 测试（`core/tests/suite/otel.rs`、app-server 追踪测试、任务指标测试、otel 配置测试）。协议 `trace` 字段保留为可接收不消费。
**验证**：
- `cargo check --workspace --all-targets` 0 error，warning 与 HEAD 基线同为 16 条；`config.schema.json` 重生（−190 行）。
- 单测：17 个 crate 1288 过，wai-login 2 红（UA 正则与 keyring 路径哈希，HEAD 同样红）；`wai-core --lib` 全量 1829 过 2 红，
  项目配置黑名单测试随 `otel` 键下线修正后单跑通过，`unified_exec_pause_blocks_yield_timeout` 为时序抖动、单跑通过。
- 集成：强制重编的干净 HEAD 基线对照，app-server 失败名字集 42 = 42（HEAD 多出的 4 个通过项正是删掉的 4 个 otel 测试）；
  core 改动过的 9 个模块 92 过 2 红，两例在 HEAD 上同样红。Swift 全量 302 过。
- 离屏探针：release helper + 假网关跑一轮带两条 shell 调用的会话，`skill_catalog`、`tool_call`（退出码 3 与 1）、
  `turn_resolved_config`、`turn_token_usage`、`turn_summary` 落盘；`touch` 只读路径未触发 `tool_sandbox`（见终态摘要遗留）。
- 包：helper 142.7MB → 139.7MB，二进制里 `opentelemetry` 字符串 41 → 0。
完成时间：2026-09-15

## 2026-09-15 · 任务层 P1

**9. 回合层与任务层**：`turns.py` 记轮序、助手末段正文、`update_plan` 步骤；capture 与 rebuild 为每个带原话的已定性轮次
写 `turns.jsonl`（含纯聊天轮，复活通道原地替换）；新增 `tasks.py` 规则切分与任务记录，pipeline 每轮在实战信号之后重算
`tasks.jsonl`，rebuild 装载后同步重算；`load_state` 发现缺回合层账本时抛 `StaleStateError` 走自动重建。

**10. 事实摄取修正**：已捕获轮次都记账；`session_source=Exec` 线程整条丢弃；逐次调用事实按键去重；线程级事实单独记账；
每轮从状态挂回 episode；rebuild 带过事实账。

**11. 岛侧精确归属**：`AgentEvent.turnStarted` 把内核受理的线程 / 轮次写进回复消息，resume 从 rollout 还原；
`FeedbackLog` 写 thread_id / turn_id，`EvolveStore.logApproval` 写 thread_id / turn_id / item_id；`ingest_feedback` 优先精确归属。
顺带：`MarkdownTextView.swift` 的 `NSTextTableBlock` 重写签名改为可选 `controlView`，适配 macOS 27 SDK（release 全模块重编才暴露）。
**验证**：
- evolve 12 个测试文件全过（新增 `test_tasks.py` 12 项；`test_kernel_facts.py` 新增 5 项：后台线程跨轮丢弃、纯聊天轮入账、
  跨轮挂回、逐次调用去重、线程级事实）；Swift 新增转写绑定线程 / 轮次用例，全量 302 过。
- 离线度量（复制真实数据到临时目录重建）：事实 3338 行，后台丢弃 2856、入账 470、暂存 12（原先暂存被后台灌到 2000 上限）。
  665 个非首轮 episode 有 344 个并进多轮任务；纯聊天后的短指令 37 / 37 带上铺垫；「前轮失败 → 后轮成功」41 例并进 35 例，
  34 例任务结局为 success_after_correction（episode 层只有 5 例标 struggle_success）；下一句是纠正的 17 例全部并进同一任务，
  结局 14 例 success_after_correction、1 例 rejected、2 例 abandoned（episode 层其中 10 例标成功）。
- 真实数据 `rebuild.py`：episode 1018、回合 1561、任务 1022（多轮 338、存疑 360），旧数据备份到
  `backups/legacy-session-20260915T013327Z`；重建前后蒸馏候选逐条一致（40 条，扣水位后只剩新会话 1 条）。
完成时间：2026-09-15

## 2026-09-15 · 删除工具输出预览

**12. `log_preview` / `telemetry_preview`**：这对接口原本给 otel 的工具结果事件生成输出摘要，otel 删除后只剩测试调用。
删 `ToolOutput::log_preview` 及全部 28 处实现（Box 转发、MCP / 工具搜索 / 函数 / 补丁 / 中止 / shell 输出、多代理、计划、
图片、computer、联网搜索、生图），删 `wai-tools` 与 `wai-core` 两份 `telemetry_preview` 截断函数、常量与 3 个截断测试，
`wai-tools` 去掉因此无人使用的 `wai-utils-string` 依赖。
**验证**：`cargo check --workspace --all-targets` 0 error，warning 与 HEAD 基线同为 16 条；`wai-tools`、
`wai-web-search-extension`、`wai-image-generation-extension` 单测全过，`wai-core --lib` 的 tools 模块 422 项全过。
完成时间：2026-09-15
