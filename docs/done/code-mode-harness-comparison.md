# Code Mode 双 Harness 拆解对比（deepseek-harness × codex 上游）—— wai code mode 技术铺垫

- **状态**：已交付
- **立项日期**：2026-08-13
- **改动日期**：2026-08-25（正文改动跨 2026-08-13 → 2026-08-17，本日归档）
- **任务**：拆解 `ref/deepseek-harness`（DeepSeek Harness，下称 **dsh**）与 `ref/codex`（OpenAI codex 上游，下称 **上游**）各自的 code mode 实现，做三方对比（含 wai 现状），为 wai 后续 code mode 演进铺垫。
- **快照基准**：dsh @ `47f943859b`（2026-08-13）；上游 @ `4642370542`（2026-07-30）；wai = 本仓当前工作区。
- **前置文档**：[computer-use-gap-vs-codex.md](done/computer-use-gap-vs-codex.md) 已覆盖 wai code mode 的发现过程与 CU 视角收益分析，本文不重复其内容，只引用。
- **重要现场修正**：`~/.wai/config.toml` 已于 **2026-08-05** 加 `[features] code_mode = true`（纯增量档）。所以本文的命题不是「补上 code mode」，而是「**验证已开的 code mode + 从旧快照向上游/借鉴 dsh 演进**」。

---

## 0. 结论速览

1. **wai 手里的是上游 2026-03-20 诞生形态（in-process V8 单 crate）的快照**，可编译、接线完整、已实开。上游此后 5 个月的演进主线只有一条：**把 V8 迁出主进程**（独立 `codex-code-mode-host` 二进制 + wire 协议 + 客户端状态机，2026-07-30 收官，主进程不再链接 V8）。
2. **dsh 是另一套哲学**：Node worker_threads 跑**去类型的 TypeScript**，隔离定位自认「containment, not a security boundary」（模型代码可 require/网络/裸文件系统）；但它在**协议层**做出了三样两边（上游/wai）都没有的好东西——typed tool returns 的纯度、执行器塌缩三层一致、子调用原生同构 UI 行。
3. **两家在「权限不新增概念」上殊途同归**：dsh 靠 opaque parent token 回派原生管线，上游靠 delegate 回调回主进程走同一审批链。**wai 的 DispatchBroker 同构上游旧版，这条线不需要动**。
4. 对 wai 的铺垫结论（详见 §5）：第一梯队是**端到端验证 + cherry-pick 上游运行时加固 +借鉴 dsh 的 pragma description/自纠文案**；V8 出进程是第二梯队（收益主要是崩溃隔离，对单机桌面场景非必须）；dsh 的执行底座与双语言预铺**明确不抄**。

---

## 1. 三方基线

| | dsh | 上游 codex | wai |
|---|---|---|---|
| 定位 | 开源 agent harness（Cordis 插件架构，everything is a plugin） | codex CLI/app-server 内核 | codex 深度 fork，唯一出货二进制 wai-app-server |
| code mode 语言 | TypeScript（执行前 `stripTypeScriptTypes` 去类型）；Python 预铺未发布 | 原生 JavaScript（async ES module） | 原生 JavaScript（同上游旧版） |
| 执行引擎 | Node `worker_threads`，每 run 全新 worker | 裸 `v8` crate（rusty_v8），每 cell 一条 OS 线程 + 全新 isolate，**已迁独立进程** | 裸 `v8 =147.4.0` + `deno_core_icudata`（只借 ICU），**in-process** |
| 模型工具面 | `run_code` 单工具（含必填 `description` 参数） | `exec`（freeform+lark grammar）+ `wait` | `exec` + `wait`（同上游；claude 系降级为单 string 参数 function 工具，wai 自改） |
| 状态 | 生产路径（web UI 可选） | `code_mode` UnderDevelopment/默认关；`code_mode_host` **Stable/默认开** | UnderDevelopment/默认关；**用户 config 已开（2026-08-05）** |

---

## 2. dsh 的 code mode 拆解

> 源码：`packages/code-runtime/`（seam 包 + worker-thread 后端，约 4000 行）+ `packages/core/tools/src/`（code-mode.ts / ts-types.ts / index.ts 接线）。设计文档在 `.agents/notes/implemented/`（总纲 `feature/2026-06-15-code-mode.md` 等 9 份）。

### 2.1 架构链路

```
模型 → tool call: run_code { code, description }
  → ToolRuntime 完整管线（pre-execute → 审批 ask → guards，外层调用本身也走）
  → code-mode.ts execute()（packages/core/tools/src/code-mode.ts:328）
     ├─ 为「该 agent 可见工具集」逐工具建 binding 闭包 → 注入 namespace `tools`
     └─ WorkerThreadCodeRuntime.run()
        ├─ host 侧 stripTypeScriptTypes（语法错不起 worker）
        ├─ 每 run 全新 worker_thread（env:{}、heap 上限、stdout/stderr 捕获）
        └─ worker 内 new AsyncFunction(tools, ToolCallError, console, "'use strict';"+code)
            程序 await tools.name(args)
            → postMessage {type:'call', id, name, args}（args 是扁平 pre-order token 流）
            → host binding → 单 driver lane 调度回原生管线
               prepare（子调用自己的 pre-execute + 审批 + guards）
               → dispatch（工具体，parallel ≤ maxParallelSubCalls=10）
               → finalize（post-execute + settle 事件）
            → reply {id, ok, value}：成功=canonical JSON；失败=ToolCallError
  → CodeRunResult {logs, value?, error?} → 模型看到 {logs, result?}
观测面（不进模型上下文）：tool/code-dispatch-start / tool/code-dispatch 事件对
  → spill waterfall → Web UI ToolCallTree 子调用行
```

### 2.2 三档模式与执行器塌缩（最值得注意的机制之一）

- 开关是 `tools.mode: 'native' | 'code' | 'both'`（`packages/core/tools/src/index.ts:790-793`），默认 native。`code` 档**只发 `run_code` 一个工具**；`both` 档原生 schema 与 run_code 并存。per-agent 可用 `ctx.tools.presentAs(mode)` 覆盖部署默认（同进程内 code 模式 agent 与 native agent 共存）。
- **语义映射**：dsh `code` 档 ≈ wai/上游 `code_mode_only`；dsh `both` 档 ≈ wai/上游单开 `code_mode`。
- **执行器塌缩三层一致**（dsh 2026-08-07 bug-fix 文档，等于免费事故报告）：`code` 档下模型直调其它工具名——
  1. prompt 层：`tools:code-only` 段宣告「run_code 是唯一可直调工具」（order 99，排在每工具指导带之前）；
  2. 执行器层：`collapses()` 谓词在 `createExecution` 就拦（**早于审批**——人永远不会被要求审批一个注定失败的调用，`index.ts:1324-1326`）；
  3. 错误文案带自纠路由：`` only `run_code` is callable directly — call `X` from inside a `run_code` program instead ``（`index.ts:1440-1442`）。
  他们踩过的坑：早期只塌 schema 不塌执行器 → 模型直发未宣告的工具名**照样执行**。任何做 code-mode-only 的移植方必踩。

### 2.3 模型面（prompt 全文要点）

- `run_code` 两个必填 string 参数：`code`（async 函数体，顶层 await/return 合法）+ **`description`**（主动语态 5-10 词，「shown in the UI」——专为 UI 卡片标题设计，抄的 bash 工具契约）。
- 系统提示词 SDK 段（`ts-types.ts:250-259`）教了四件事：`await tools.name(args)` 调用形态（exotic 名用引号访问）、失败 reject `ToolCallError`（带 `toolName`，try/catch 继续）、**并发规约**（「Independent read-only calls MAY overlap under `Promise.all` — safe calls run concurrently; mutating calls run alone」）、**结果经济**（「ONLY what you print or return comes back — intermediate tool results never enter the conversation, so extract just what you need」）。
- SDK 类型块：`interface ToolArgsMap` + `interface ToolOutputMap` 双 map + `declare const tools: { [K in ToolName]: (args: ToolArgsMap[K]) => Promise<ToolOutputMap[K]> }`，每工具 description 变 JSDoc，**字典序排序保证 byte-stable 吃 prefix cache**。从注册表 JSON schema 动态生成（`jsonSchemaToTs`，不支持的构造降级 `unknown` 不中断装配）。

### 2.4 Typed tool returns（dsh 对 Cloudflare 原型最实质的超越）

- binding 成功解析为工具 **post-execute 之后的最终 canonical `JsonValue`**（不是渲染文本）；失败 reject worker 端物化的真实 `ToolCallError` 构造器（`instanceof` 成立）。
- **中间值三不原则**：不进模型上下文、不落盘、**无字节上限**（截断会腐化程序组合——宁可让 producer 的采集上限和进程内存做显式边界）。只有外层 `{logs, result}` 记账（64MiB 合并 ledger），超限走**显式 `output-limit` 失败**（保留 log 前缀+诊断）而不是静默截断——逼模型主动缩小结果，不给静默损坏的数据。
- 失败也带已捕获日志（`code run failed (<kind>): <message>\nCaptured output:\n<logs>`），模型可自纠。

### 2.5 执行引擎与隔离哲学

- 每 run 全新 worker_thread：`env:{}`、`execArgv:[]`、heap 上限 512MB、**忙时计费**（`eventLoopUtilization` 每 25ms 采样，await 慢工具不计费、热循环必死，computeMs 默认 60s）+ 墙钟 600s 兜底；取消无协议消息，一律 `worker.terminate()` 硬杀。
- **自认「containment, not a security boundary」**：模型代码可 require Node 内建、可网络、可裸文件系统（信任级=bash 工具，门控同一套审批）。因此付出整层 intrinsic 自卫工程：全量 intrinsic 捕获（约 30 个捕获常量）、扁平 token 流绕结构化克隆嵌套限制、host 视 worker 为敌对端逐字段重建消息、null-prototype descriptor 全套。**这层复杂度是隔离选型的代价而非收益**。
- reserved 标识符契约（portable identifier seam）：ES ∪ Python 保留字并集、`console`/`__dsh_main__` 等槽位、dunder 整族拒绝——归 seam 包所有，全后端 import 同一套，为不存在的 Python 后端预付了成本。

### 2.6 权限回派与 UI

- 子调用带确定性子 id（`` `${outerCallId}:code:${n}` ``）+ opaque `parent` token 回派 registry，pre-execute/审批/guards/post-execute **一样不少**；并发分类用与原生同一个 `isConcurrencySafe`，单 driver lane 保证 exclusive 调用独跑。**审批系统甚至不知道 code mode 存在**——零新增概念。
- UI：`tool/code-dispatch-start`（调度真正 start）+ `tool/code-dispatch`（settle，含**完整渲染 `content: ContentBlock[]`**，与原生 `tool/result` 同词汇）事件对，log-only 不进模型上下文；Web 端把事件对折叠成父行下的递归 subcall rows，每行走与原生行**完全相同**的 toolview 渲染路径（自定义 toolview 自动覆盖子行）；父行摘要=模型写的 `description`，展开=程序源码。超限 content 走 spill（preview+locator，全文落 spill 存储）。

---

## 3. 上游 codex 的 code mode 拆解（四 crate）

> 源码：`codex-rs/{code-mode-protocol, code-mode-runtime, code-mode-host, code-mode}` 共约 1.9 万行 + `core/src/tools/code_mode/` 接线。下文 `R = ref/codex/codex-rs`。

### 3.1 架构与进程模型

```
═══════ codex 主进程（≈ wai-app-server）═══════
 core/src/tools/code_mode/    exec/wait handler、CodeModeService、DispatchBroker
   ↓ 依赖
 codex-code-mode（客户端库，零 V8 依赖）
   remote_session：Process/WebSocket/Disabled 三种 Provider
   connection/driver：请求跟踪·会话注册·delegate 回调多路复用
   ↓ 依赖
 codex-code-mode-protocol（唯一双侧共享）
   description.rs（工具描述+TS typegen）、session trait、host/ wire 协议 V1
═══════ 进程边界（stdio 4字节小端长度帧+JSON，单帧上限 64MB；或 WebSocket）═══════
 codex-code-mode-host（独立二进制，--listen stdio|ws://IP:PORT）
   会话表、限流（256 并发请求/128 活跃 cell/1024 未决 delegate）
   ↓ 依赖
 codex-code-mode-runtime（唯一碰 V8 的 crate）
   每 cell 一线程+全新 isolate、cell_actor、session_runtime（store/load）、v8_init（--jitless）
```

- **拆四个的原因**：protocol 独立 → 客户端与 host 的编译闭包彻底解耦，**主进程不再链接 V8**（2026-07-30 `97576b1794` #36217 收官：Run code mode exclusively through the standalone host）。
- host 是随包发行的**第二个二进制**（不是 arg0 dispatch），按 install-context 布局旁置解析；首次用到 exec 才惰性 spawn（信号量防并发重复起），`process_group(0)` + `kill_on_drop`。
- 握手：`connection/hello{supportedVersions, capabilities}` → `connection/ready{V1}`，10s 超时；capabilities 为 V2 预留。WebSocket 监听带 `/readyz`、拒绝一切带 Origin 头的请求；app-server 可 `--code-mode-host ws://...` 共享远端 host。
- **断线换代**：连接死亡自动重开，generation 计数，旧代 cell 判 stale（wait 直接报错），**store 值不跨代恢复**（明确取舍）。

### 3.2 Feature 矩阵（`R/features/src/lib.rs:900-923` 实证）

| key | Stage | 默认 | 语义 |
|---|---|---|---|
| `code_mode` | UnderDevelopment | false | 开 exec/wait（增量档，直调保留） |
| `code_mode_only` | UnderDevelopment | false | 可嵌套直调工具从模型面消失；自动连带开 code_mode |
| `code_mode_host` | **Stable** | **true** | 允许用独立 host 进程；关掉则 Provider=Disabled |
| `code_mode_buffered_exec` | UnderDevelopment | false | exec 默认 yield 10s→30s |

- **第三条激活通道**：`ModelInfo.tool_mode: Option<Direct|CodeMode|CodeModeOnly>`（服务端模型元数据）**优先于 feature**——逐模型灰度的通道。出货侧证据：ChatGPT.app 内嵌 models.json 把 GPT-5.6 系全标 `code_mode_only`（见 [computer-use-gap-vs-codex.md](done/computer-use-gap-vs-codex.md) §0）。
- **优雅降级**：host 不可用时 CodeMode→Direct（一次性 Warning），CodeModeOnly 永远 fail-closed；`disable_in_process_fallback` 可让 CodeMode 也 fail-closed。
- 配置键：`excluded_tool_namespaces`（从嵌套面剔除）、`direct_only_tool_namespaces`（只直连：不进嵌套面、code-mode-only 下仍顶层）、`multi_agent_v2.non_code_mode_only`（默认 true）。
- 官方 docs 零提及 code mode——与 UnderDevelopment 一致。**系统提示词零注入**，所有指导都在工具描述里。

### 3.3 模型面与投影

- `exec`：Freeform（custom）工具 + lark grammar，输入是**原始 JS 源文本**（非 JSON）；首行 pragma `// @exec: {"yield_time_ms": 10000, "max_output_tokens": 1000}`。全局 helpers：`exit/text/image/audio/generatedImage/store/load/notify/setTimeout/clearTimeout/ALL_TOOLS/yield_control`。
- `wait`：普通 function 工具（`cell_id` 必填/`yield_time_ms`/`max_tokens`/`terminate`），只回**增量**输出。
- 投影：`ToolSpec → CodeModeToolDefinition` → `render_json_schema_to_typescript` 把 JSON Schema 渲成 TS 声明追加进各工具描述（运行时渲染，非构建期 codegen）；MCP 工具 output_schema 匹配 CallToolResult 形状时渲染成 `Promise<CallToolResult<T>>` 共享 TS 前言。命名：`namespace__name` + 非法字符归一 `_`，同名冲突取第一个、胜者名单记进 responses 元数据。
- deferred 工具不展开进描述，靠 `ALL_TOOLS` 过滤发现（描述里明示这条路径）。

### 3.4 运行时语义（wai 旧快照之后的增量）

- 每 cell：专用 OS 线程 + 全新 isolate，源码按 ES module 求值（origin `exec_main.mjs`），**任何 import 一律拒**；全局先删 `console/Atomics/SharedArrayBuffer/WebAssembly` 再装 helpers。
- cell 生命周期：`ObserveMode::YieldAfter`（到点把累计输出打包 Yielded）/`PendingFrontier`（pending-aware）；yield ≥10s 加 1s grace（#33867）；`wait{terminate:true}` → `IsolateHandle::terminate_execution()` 能掐死 `while(true){}`。
- **2026-06 cell 加固四连**（#29286-89）：终态线性化、关闭权威化、丢失输出保留、首 yield 保留——靠约 2400 行测试锁行为。
- 结果回填：状态头（`Script running with cell ID N`/`Script completed`/`Script failed` + wall time）→ 图像 detail 消毒（**强制 data: URL，拒远程 http(s)**，#33659——wai 旧快照仍允许 https）→ **token 截断**（默认 10k，formatted 中段截断「…N tokens truncated…」）→ `CustomToolCallOutput` 进 responses。
- 硬化增量：`--jitless`（V8JitMode，#31303）、编译期 `v8_enable_sandbox`、线程 panic `catch_unwind` 监督上报、audio helper（#34080）。

### 3.5 权限（与 dsh 殊途同归）

- JS `await tools.shell(...)` → host `delegate/request` → 客户端 DispatchBroker → `ToolCall{source: ToolCallSource::CodeMode{cell_id,...}}` → 与模型直调**同一条**审批/沙箱/hooks 管线。
- exec 不能调自己；exec/wait 返回前 `elicitations.wait_until_clear()` 等所有审批弹窗清空；wait 自身豁免 PreToolUse/PostToolUse hooks（嵌套调用照走）。
- **host 进程本身不套 sandbox policy**——隔离靠「能力饥饿」：JS 无 fs/网络/console、import 全拒、删危险全局，一切副作用必须经 delegate 回主进程走门控。

---

## 4. 三方对比总表

| 维度 | dsh | 上游 codex | wai 现状 |
|---|---|---|---|
| 工具面 | `run_code`（code+description 两参数） | `exec`（freeform 原始 JS + pragma）+ `wait` | 同上游旧版；claude 系自改降级为单 string function |
| 档位 | native / code / both（per-agent 覆盖） | Direct / CodeMode / CodeModeOnly（feature + 模型元数据双通道） | 同上游 flags；models.json 无 tool_mode 位（可自管） |
| 类型投影 | prompt SDK 段双 map，字典序 byte-stable | 每工具描述尾追 TS 声明；only 档 exec 内联全量 reference | 同上游旧版 |
| 返回值 | post-execute canonical JSON + 真实 ToolCallError | 结构化 JSON（`code_mode_result()`；exec_command 统一 `{exit_code, output,...}`） | 同上游旧版 |
| 引擎 | Node worker_threads（TS 去类型） | 裸 V8，**独立 host 进程** | 裸 V8，in-process |
| 隔离 | containment（可 require/net/fs）+ intrinsic 自卫 | 能力饥饿（no Node/fs/net/import）+ jitless/V8 sandbox 可选 | 能力饥饿（同上游旧版），无 jitless/panic 监督 |
| 权限回派 | parent token → 原生管线全走 | delegate → 主进程同一管线；审批弹窗清空闸 | 同上游旧版（DispatchBroker 走 ToolRouter 原路） |
| 长任务 | 无 cell；每 run 一次性（忙时 60s/墙钟 600s） | cell + wait 增量续跑 + store/load 跨 cell + yield_control/notify 主动交割 | 同上游（cell/wait/store/load 已有） |
| 结果经济 | 中间值三不 + 外层 64MiB 显式失败 | 中间值不进上下文 + 外层 token 截断（10k 默认） | 同上游旧版 |
| 取消 | worker.terminate() 硬杀 | terminate_execution 掐 CPU-bound + host operation/cancel | terminate_execution（同旧版） |
| UI | dispatch 事件对 + 子调用原生同构行（subcall rows） | rollout code-cell trace + executed_tool_calls 元数据 | 岛无 code mode 专属 UI |
| 直调拦截 | 塌缩三层一致 + 自纠文案 | only 档隐藏 spec（无专门自纠文案） | 同上游 |
| 系统提示词 | 有专段（code-only 宣告 + SDK 契约） | 零注入（全在工具描述） | 零注入（prompt.md 无 code mode 段，与上游同构） |

**两家哲学分野一句话**：dsh 把 code mode 当「注册表的类型化投影 + 原生管线复用」的协议问题（执行底座反而随便，worker_thread 就行）；上游把它当「隔离与进程边界」的系统问题（协议层反而朴素，描述即接口）。wai 承接的是上游血统，**协议层的好东西恰好可以从 dsh 补**。

---

## 5. 对 wai 的技术铺垫（路线建议）

### 第一梯队：低成本高价值，不动架构

1. **端到端验证已开的 code_mode**（当前最欠的一步）。config 已开但从未实测模型真的用 `exec` 编排。基准现成：`app_instructions/apple_music.md` 播歌预算「~10 次 computer 调用」，code mode 目标压到 1-2 次 exec。验证点：模型是否主动用 exec、嵌套 computer 调用是否走审批、`wait`/yield 续跑是否正常、claude 系降级形态（单 string 参数）是否可用。
2. **cherry-pick 上游运行时加固**（in-process 同样适用，改动都在 wai/code-mode 单 crate 内，模块与上游 runtime crate 同名同源）：
   - 线程 panic `catch_unwind` 监督上报（上游 runtime/mod.rs）——现在 wai isolate 线程 panic 是什么表现未知，先补这个；
   - 图像收紧为 data: URL only（wai value.rs:61-66 仍允许 https，有 SSRF 面）；
   - yield ≥10s 加 1s grace；
   - cell 加固四连（终态线性化/关闭权威化/丢失输出保留/首 yield 保留）——**连测试一起搬**（上游约 2400 行测试锁行为）；
   - `--jitless` 可选项（v8_init）。
3. **借鉴 dsh：exec pragma 加 `description` 字段**。dsh 的 run_code 必填 description（5-10 词主动语态）专为 UI 卡片标题设计。wai 的 exec 是 freeform 没有第二参数，但**已有 `// @exec:` pragma 机制**——加一个 `description` 键成本极低，岛上 code mode 卡片标题就不用退化成代码原文。
4. **借鉴 dsh：直调拦截自纠文案**。若未来试 code_mode_only，把「unknown tool」错误换成 dsh 式自纠路由（"call `X` from inside an `exec` program instead"）；以及确认拦截发生在审批之前。
5. **models.json 加 `tool_mode` 位的准备**。wai 的 ModelInfo.tool_mode 通道已存在（protocol/openai_models.rs:299,423），models.json 全空。验证质量达标后，可仿上游对特定模型（如 GPT-5.6 系）逐模型标 CodeMode，比全局 flag 更细。**models.json 是 include_str! 编译进内核，改它必 rebuild helper**（既有记忆坑）。
6. **prompt.md 复查**：上游选择零系统提示词注入（全靠工具描述），wai 同构。按项目规则验证完成后过一遍 `wai/models-manager/prompt.md`——预期结论是**不加 code mode 专段**（避免与工具描述双源漂移），但 dsh 的两条文案值得掂量是否揉进 exec 工具描述本身：并发规约（Promise 重叠安全性）与结果经济（"only what you return comes back — curate it"，上游描述已有近似表述）。

### 第二梯队：结构性工程，按需启动

7. **V8 出进程（追平上游 host 线）**。工作量三块：wire 协议+host 二进制+客户端状态机（合计约 1.2 万行）、core 接线改造（CodeModeService 降级路径/审批闸/ToolCallSource 贯穿）、打包（build-app.sh 与 bundle 多带一个 host 二进制，包体再涨）。**对 wai 的真实收益要冷静**：单机桌面场景，远程/共享 host 无需求；收益主要是 ① 主进程不链 V8（helper 147M 的一部分可挪出）② isolate 崩溃/内存不再连坐主进程。**建议**：不主动启动，等 code mode 实际用量起来后看故障数据再决定；期间靠第一梯队的 panic 监督兜底。
8. **岛 UI 的 subcall rows**。dsh 的方案（start/settle 事件对 + 子调用复用原生工具卡渲染路径）是正确形态；wai 侧嵌套调用本就走 ToolRouter 原路，app-server 事件流里应已有对应 begin/end——岛上把 exec 卡做成可展开父行、嵌套调用挂子行。属于岛前端独立工作，等验证（第 1 条）确认 code mode 真的会被模型高频使用后再投入。

### 明确不抄

- **dsh 的执行底座**（worker_thread + intrinsic 自卫 + 敌对端消息重建）：wai 的 V8 能力饥饿边界更硬、更便宜。
- **dsh 的双语言预铺**（Python flavor/保留字并集/818 行 py-types 渲染器）：dsh 自认 shipped tree 里 Python 分支不可达。单语言起步，需要时再上移。
- **dsh 的中间值零上限 + 64MiB 外层默认**：服务于数据批处理场景；wai 是长驻桌面会话，上游的 token 截断（10k 默认 + pragma 可调）更合适，维持现状。
- **上游的 `code_mode_buffered_exec`**（yield 30s）：等实测里出现「10s yield 太吵」再说。

---

## 6. 完成记录

- **2026-08-13**：完成 dsh 与上游 codex 的 code mode 全量拆解（三路并行子代理：dsh 全链路含 9 份设计文档、上游四 crate 含 58 条提交演进史、wai 现状与差距盘点），三方对比与路线建议成文。验证方式：关键结论锚点人工复核（`~/.wai/config.toml` code_mode=true 实开于 2026-08-05；wai `features/src/lib.rs:774` CodeMode 默认关；上游 `features/src/lib.rs:913-917` code_mode_host Stable/默认开）；`cargo check -p wai-code-mode` 通过（4m16s，无警告）。同步修正过时记忆（「code mode 从没开过」→ 已实开）。

---

## 7.【2026-08-13 追加】wai 专属 code mode 设计：从 coding 工具到硅基伙伴的编排层

> 追加背景：§2-§5 的拆解确认了一件事——codex 与 dsh 的 code mode 都服务于 **coding agent**（编排 shell/文件/数据批处理，程序本身接近交付物）。wai 是常驻 macOS 的硅基伙伴：服务日常需求与长链路工作、持续了解用户。本节给出以此为纲的 wai 专属设计。

### 7.1 重新定位：一句话与三个支柱

**wai 的 code mode 是「编排层」，不是「编程层」——程序是一次性的手段，用户永远不需要看代码。**

| 支柱 | coding agent 的对应物 | wai 的形态 |
|---|---|---|
| **日常长链路的编排引擎** | 数据批处理、repo 操作 | UI 自动化循环（computer 的找→点→验→重试）、跨 app 管线（邮件×日历×文件×消息）；~10 次逐轮推理压成 1-2 次 exec |
| **隐私默认** | token 经济 | **中间值不出境**：邮箱全文/通讯录/浏览记录在 V8 cell 里就地聚合，只有 return 的结论进上下文、继而到云端网关 |
| **可结晶的执行记忆** | 无（程序即弃） | 伙伴的日常是重复的：跑通的程序沉淀为 skill/teach 回放载体，**伙伴随时间攒下确定性能力**——这是两家都没有、只对「永恒伙伴」成立的方向 |

### 7.2 设计决策 D1–D9

**D1 档位铁律：永远增量档，code_mode_only 永不全局开。** 伙伴的日常动作大头是单步（点一下、查一下、回一句），直调最快最稳；exec 只接链路任务。code_mode_only 是上游为「前沿模型 + 纯编排负载」设的（GPT-5.6 系），对 wai 的多模型网关现实（claude/grok/gemini 都要跑）和单步主导的负载都不成立。逐模型 `tool_mode` 位（models.json，改必 rebuild）留作强模型灰度通道。exec 描述写明用法阈值：**「≥3 步相互依赖的调用、需要循环/等待/重试、或中间数据量大需就地聚合时用 exec；单步动作直调」**——两家都没把阈值写这么实，wai 要写。

**D2 隐私默认是一等特性，但诚实表述。** 「中间值不进上下文」在 coding 场景是省 token，在 wai 场景是隐私边界：个人数据的原文默认不离开本机 V8 cell。exec 描述采 dsh 的 curate 文案（"ONLY what you return comes back — extract just what you need"）。诚实边界：这是**默认**不是**保证**——程序是模型写的，它可以选择 return 原文；所以审批与档位不因此放松。

**D3 审批语义：cell 内记住授权，拒绝仍中止整轮。** 编排循环里 20 次同类敏感调用（连发消息、批量删除）不能问 20 次、也绝不能问 0 次。方案：沿用现行 per-call 审批卡，新增第三选项**「本程序内不再询问」**——授权作用域 = (cell_id, 工具, 目标指纹)，cell 终止即失效、不落盘。审批卡标注来源：「来自 exec 程序：<description>」，用户知道是程序在批量干活。拒绝的裁决语义不变（既有裁决：拒绝=中止整轮）：kernel 直接终止 cell，不给程序 catch 后绕路的机会。

**D4 用户主权：夺回即停。** user_yield（真实点击/滚轮/按键 + 光标空间闸，既有机制）触发时，正在驱动 computer 的 cell **立即 terminate_execution**，不是暂停等待——已捕获日志与部分结果照常回传，岛上说明「你接管了操作，程序已停」。伙伴永远让位于本人，这条是硬规则不是程序礼仪。

**D5 过程可见：description 上卡 + progress() 上岛。** ① exec pragma（既有 `// @exec:` 机制）加 `description` 键（借 dsh 契约：5-10 词主动语态）做岛卡片标题——用户看到的是「正在整理本周会议纪要」，不是 JS 源码（源码折叠为展开详情）。② 新增全局 helper **`progress(text)`**：发 RuntimeEvent → app-server 通知 → 岛 process steps 子行，**不进模型上下文**——与 notify 恰成对偶（notify 喂模型，progress 喂人），程序自己叙述进度、零额外推理成本。③ 嵌套调用行借 dsh subcall rows 思路挂在 exec 卡下，岛已有多 circle 分段插树基建可复用。

**D6 结晶：跑通的程序是伙伴攒下的能力。** 两条既有管线对接：① evolve 蒸馏车道把「成功完成且场景重复」的 exec 程序（rollout 里有全文）候选为 skill 草稿，`metadata.origin=code_mode`，参数位由蒸馏模型抠出；② /teach 的 AX 语义手册（步骤+锚点+验证）天然是程序形态，编译为 exec 程序即获得**确定性回放载体**——回放时模型只监督异常，不重推理每一步。铁律：**结晶不豁免门控**，结晶程序再次执行仍全程过审批。

**D7 感知配套：不加 API 层，把结构化返回和编排范式喂足。** computer 的 find_elements/observe_state 返回结构化数据+稳定元素 id，typed TS 投影保证程序能 `.elements.filter(...)` 直接消费；exec 描述附三个 UI 编排范式做 few-shot：**mutate-then-verify**（改完必 observe 对 diff，呼应「observe_state 前后 diff 作生效证据」的既有结论）、**retry-with-scroll**（找不到就滚动再找，封顶 N 次）、**waitFor+settle**（轮询等界面稳定）。不新造 `ui.*` wrapper——computer 动作面已够，加层违反最小 diff 原则。

**D8 时间边界：cell 管分钟级，小时级交给后台任务。** cell+wait+store/load（既有）适合「等下载完成→解压→归档」这类分钟级守望（pragma 拉长 yield_time）；小时级/跨天的「盯着」不该锁一个 turn——那是 schedule/离屏 app_server_turn 的领地。exec 描述写明这条边界，防模型拿 cell 当 daemon。

**D9 底座：in-process V8 + 第一梯队加固，出进程继续观望。** 维持能力饥饿（no fs/net/import/console）；cherry-pick 上游四项（panic catch_unwind、图像 data:URL 收紧 `value.rs:61-66`、yield grace +1s、cell 加固四连带测试）。嵌套面里的 MCP 命名空间（如岛的 waisland EventKit 桥）默认保留（审批照走），`excluded_tool_namespaces` 留给手排。

### 7.3 与两家的关键取舍差异

| 取舍点 | codex/dsh 的选择 | wai 的选择（理由） |
|---|---|---|
| 程序的地位 | 接近交付物（coding 场景） | 一次性编排脚本，UI 上默认只见 description（用户不读代码） |
| 档位终局 | 上游押 code_mode_only（GPT-5.6 全标） | 永远增量档（单步动作主导 + 多模型网关现实） |
| 循环内审批 | 每子调用逐个问（dev 工具低频敏感） | cell 作用域「本程序内不再询问」（UI 自动化循环高频敏感） |
| 用户在场 | 无此概念（headless/终端） | user_yield 夺回即杀 cell（伙伴让位本人） |
| 程序生命周期 | 用完即弃 | 结晶入 skill/teach 回放（伙伴积累能力） |
| 进度通道 | notify 喂模型（上游）/日志流（dsh） | progress() 喂人（岛实时叙述，不进上下文） |

### 7.4 落地增量（P0→P3，每级独立可交付）

- **P0 验证与最小体验**：端到端实测已开的 code_mode（基准：apple_music 播歌 ~10 次 computer → 1-2 次 exec；同时验 claude 降级形态）；pragma 加 `description` 键（锚：`wai/code-mode/src/description.rs` pragma 解析处）；审批卡标注「来自 exec 程序」。
- **P1 可见性与主权**：`progress()` helper（globals.rs/callbacks.rs 加回调 + RuntimeEvent → app-server 事件）；岛 exec 卡（标题=description、代码可展开、嵌套调用插 process steps 树）；user_yield → terminate cell 硬接线。
- **P2 授权与加固**：审批卡「本程序内不再询问」（授权缓存 keyed by cell+工具+目标指纹，kernel 侧）；上游四项加固 cherry-pick。
- **P3 结晶**：evolve 车道接 exec 成功程序 → skill 草稿（`origin=code_mode`）；teach 手册 → exec 程序编译（独立评估后启动）。

### 7.5 明确不做

全局 code_mode_only；Node 库面（node_repl 线是另一个量级，独立立项）；多语言（Python flavor）；V8 出进程（观望，等故障数据）；中间值上限放宽到 dsh 的 64MiB 无 cap 组合（长驻会话反向取默认）。

### 7.6 追加记录

- **2026-08-13**：完成 wai 专属 code mode 设计（定位重构 + D1-D9 决策 + 与两家取舍差异 + P0-P3 落地增量）。验证方式：设计锚点均落在本文 §2-§5 已拆解实证的机制上（pragma/审批卡/user_yield/process steps/evolve skill 车道/teach 手册均为 wai 既有基建，无凭空依赖）；待 P0 实测后按规则复查 `wai/models-manager/prompt.md`。

### 7.7【2026-08-13 追加】D1 修订：CU 域 code-first 导流

> 追加背景：开发者指出 D1「永远增量档」的软肋——增量档只是**允许**模型用 exec，而模型的训练习惯就是单步调 computer：每步一整轮推理 + 一份感知 payload（AX diff/截图），时间和 token 双贵；CU 在绝大多数时刻需要 code mode。此判断成立，D1 修订如下。

**D1 原意中存活的部分**：「永远增量档」说的是**全局工具面**——shell/apply_patch/web_search 这些日常单步工具不藏进 exec、不逼弱网关模型凡事写 JS。这部分不变。**不成立的部分**：把 computer 当成「模型可以自选编排」的普通工具。CU 的经济学是独一份的（每步都背着感知 payload + 完整推理），单靠描述里一句提示，模型的单步习惯不会自我纠正——**导流需要机制，不是许愿**。

**一条硬边界先立住：感知跑不进 V8。** 程序在 isolate 里没有视觉——它不能理解截图。首次面对新界面，仍然需要模型看一眼。所以 CU 的正确循环不是「全程序化」，而是**「眼睛直调，手进程序」**：

```
看一次（模型：observe/screenshot 直调，决定做什么）
  → 编排一段（exec：动作序列 + 结构化验证循环，cell 内跑完不回模型）
     · 等 settle（双指纹稳定）→ 点击 → observe_state 对 diff 验生效
     · 找不到 → 滚动重试（封顶 N 次）
     · 元素 id 稳定 → 程序可跨步持有引用
  → 回报（return 结论 / image() 交新截图 / 中途需视觉判断则 yield 回模型）
```

wai 恰好是**结构化验证优先**的底座（AX-first + settle + diff + find_elements + 稳定元素 id + OmniParser 给无 AX 应用合成结构）——「验证」大多不需要视觉，这正是 wai 比 screenshot-first 的 sky 更适合 CU-in-code-mode 的根本原因。程序能自己消化的（等待/验证/重试/自纠），正是今天最烧轮次的部分。

**导流三级（R1→R3，按实测逐级上强度）**：

- **R1 软导流（改文案，零结构改动）**：computer 工具描述与 app_instructions 写明「**连续 ≥2 个动作必须写成一个 exec 程序**」；exec 描述把 CU 列为首选场景并附 D7 三范式 few-shot。P0 基准实测时同步测 R1 服从率。
- **R2 硬导流（handler 拦截，机制条件今天已具备）**：computer handler 入口按 `invocation.source` 判定——`ToolCallSource::Direct` 且动作属**变更类**（click/type/press_key/scroll/drag…）→ 拒绝并回自纠文案（复用 dsh 塌缩三层一致：描述里宣告过 + handler 拦 + 错误带改写示例 `write an exec program: await tools.computer({...})`）；**观察类动作（screenshot/observe_state/find_elements/inspect_element/zoom）直调放行**——模型的眼睛不被夺走。两个已验证事实让 R2 变便宜：① `ToolCallSource::{Direct, CodeMode{cell_id,..}}` 已在每个 `ToolInvocation` 上（`core/src/tools/context.rs:41-51,61`），零新增管线；② 拦截点在 handler 内部，不动 ToolExposure（四态无「仅嵌套」变体，`tools/src/tool_executor.rs:9-30`）与 spec_plan。加 config 逃生口（`computer_code_first = false`）防特定模型写不动 JS。
- **R3 模型灰度**：models.json `tool_mode` 位按模型标；或把 R2 严格度做成按模型（弱模型停在 R1）。

**不选的旁路（记录原因）**：把 computer 标 `Deferred`（从初始可见列表消失、仍在嵌套面）看似现成，但语义歪——模型可经 tool_search 捞回来继续直调，且「眼睛直调」也一起丢了。

**账要算诚实**：apple_music 现状 ~10 轮（每轮推理+感知 payload）；R2 理想态 = 1 轮观察 + 1 个 exec（9 动作+结构化验证在 cell 内跑完）≈ 2 轮，省掉 8 轮完整推理与 8 份感知 payload。**不省的**：新界面首看、程序中途需要视觉判断的点（yield 回模型）——所以是「CU 域 code-first」，不是「CU 域 model-free」。新增的失败模式也认账：模型 JS 写错会多一轮改程序（强模型小代价；claude 降级形态对写程序质量的影响列入 P0 实测项）。

**联动修订**：① R2 排进 P1（不强依赖 D3——Auto 档下多数 computer 动作不弹卡；但「连发消息」类场景会弹，D3 的 cell 内授权仍按 P2 跟上）；② 新增 P2 优化项：**cell 作用域借焦**——连续 real_click 在一个 cell 里借一次前台焦点做完再还（现状每次调用借还一次），减少前台闪烁（注：借焦面已收窄到 real_click/⌘裸键/no_key_window，此项是锦上添花非雪中送炭）。

**追加记录（2026-08-13）**：完成 D1 修订（CU 域 code-first 三级导流）。验证方式：`ToolCallSource` 双变体与 `ToolInvocation.source` 字段实读确认（`context.rs:41-51,61`）；`ToolExposure` 四态无「仅嵌套」变体实读确认（`tool_executor.rs:9-30`）——R2 的「handler 拦截而非曝光层改造」路线以此为据。

### 7.8【2026-08-13 追加】独立评审裁决与设计修订

> 追加背景：开发者要求对 §7+§7.7 设计做独立子代理评审并严格审阅其结论。评审产出 23 条 finding（含 2 条正面确认）；本节记录逐条裁决——**每条高严重度结论均经主线亲自对源码复核后才采纳**，评审引用复核结果：9/9 属实，另有 1 处严重度框架被驳回、1 处主线追加发现评审未点透。

#### 7.8.1 裁决总表

| # | 发现 | 裁决 | 动作 |
|---|---|---|---|
| A-1 | §7.7 动作白名单用了不存在的动作名（`screenshot`/`observe_state`） | **采纳**（实核 `computer.rs:186-202`：真名 `get_app_state`，无独立 screenshot 动作——截图随 get_app_state 附带） | R2 观察类白名单修正为 `get_app_state / list_apps / find_elements / inspect_element / zoom` |
| A-2 | batch 是 R2 漏网之鱼，其描述（「用 batch 省轮次"」）与 R1 正面打架 | **采纳**（实核 batch 描述原文在案） | 裁决：R2 下 Direct batch **含任一变更子步即整体入口拦截**（扫 `steps`）；batch 描述同步改写——「省轮次」使命移交 exec，直调 batch 只保留纯观察组合 |
| A-3 | **头号**：computer 给 code mode 的返回是文本团（`{tree:文本}`/`{result:文本}`、`output_schema:None`→`Promise<unknown>`），结构化 elements 埋在 `<elements_json>` 文本标签里，D7 的 `.elements.filter(...)` 是虚构 | **采纳**（实核 `computer.rs:523-525,548-550,243` 全部属实） | 新增前置工作项【**结构化返回**】：`code_mode_result` 直接携带 `elements` 数组（`render_elements_json` 产物现成）+ diff 结构化 changed 列表 + 补 `output_schema`；**排在 R2 之前**（E-1） |
| A-4 | D3 两个前提皆错：CU 拒绝=可继续的成功文本（非中止整轮）；session 级「本次会话都允许」已存在（memo=`session_id\|app\|reason`） | **采纳**（实核 `computer.rs:386` `Ok(ActionResult::Text(denied_text))`、`sensitivity.rs:103-131` memo 属实） | D3 重写（见 7.8.2） |
| A-5 | D4 通路齐全但 handle 用 `..` 丢弃 source、让位闸是 turn 级、需覆盖 cell 阻塞在 dispatch gate 的终止 | **采纳**（`..` 丢弃在首轮实读已见） | P1 实现路径按此修正 |
| A-6 | 嵌套调用「可见但不可归属」：cursor_sink 载荷无 call_id/cell_id；改 EventMsg 波及多 crate 穷尽 match（注释自证） | **采纳**（实核 `cursor_sink.rs` 载荷=`{kind,thread,action,app,ok,label}` 属实） | P1 拆子项【父链路】：优先走旁路载荷加 `cell_id`（成本低），EventMsg 扩展缓行 |
| A-7 | pragma 解析与 claude 降级形态无关（正面）；加 `description` 键=改 `description.rs` 未知键白名单；审批卡标注需 cell_id→description 注册表 | **采纳**（实核白名单拒未知键属实） | P0 补注册表小项 |
| A-8 | wait 工具无问题（正面） | 采纳 | 无 |
| A-9 | 上游 `elicitations.wait_until_clear()`（exec/wait 返回前等审批卡清空）wai 完全没有，cherry-pick 清单漏了；R2 后「审批发生在 cell 内」成常态，竞态高频 | **采纳**（实核全仓 grep=0 属实） | 列入 P1 与 R2 同批，优先级高于 P2 全部 |
| B-1 | 三个阈值互相打架：D1「≥3 步」/R1「≥2 动作」/R2 机制实拦全部单步 | **采纳** | 统一为：**CU 变更类动作一律经 exec（含单步）**——单步 exec 与直调轮次数相同（1 轮），多付 JS 包装与写错风险，换习惯矫正统一；非 CU 工具维持「≥3 步依赖链再用 exec」。逃生口 `computer_code_first=false` 保留 |
| B-2 | 「Auto 档下不弹卡」理由错：computer 不走审批档位链，唯一卡源是 sensitivity 闸（`WAI_COMPUTER_CONFIRM_DESTRUCTIVE` 门控，与档位正交） | **采纳**（实核 env 门控属实） | §7.7 措辞修正，结论（R2 不强依赖 D3）不变 |
| B-3 | 「用户永不看代码」与 D6 结晶张力：结晶入库无门，注入期恶意步骤可被固化 | **采纳** | D6 补：结晶入库需用户确认（复用 skill 草稿确认流），元数据保留来源会话链路 |
| C-1 | 提示注入威胁模型缺席；②坐标点击在无 AX 应用系统性绕闸（「看不见的拦不了」自认）③审批卡标题=模型自写 description 可撒谎 ④session 级预授权成注入放大器 | **部分采纳**：②③④属实采纳；①「模式表没有外发类」**驳回**——实核 `send/发送/publish/发布` 在表（`sensitivity.rs:47-50`），缺的是 `share/post/reply/forward/转发/回复/分享`，补词条即可，「大量外发按钮根本不触闸」的严重度框架不成立 | 新增 7.8.3 威胁模型三条缓解 |
| C-2 | prompt 膨胀零量化：增量档每轮对每个 direct 工具追加 TS 声明（computer 约翻倍），估 +2~5k tokens/轮，不用 exec 也在付 | **采纳**（机制此前已实证；数字标记为估算待实测） | P0 加实测项；「跳过 function 工具 TS 追加」**部分采纳**——TS 追加兼有「宣告该工具可嵌套」职能，盲跳会瞎掉嵌套面；先实测，压缩候选=只追加一行签名不重渲全 schema |
| C-3 | 多会话 cell 拉长跨进程前台争用窗口；cell 级借焦与 D4 精神相反 | **采纳** | 砍 P2 借焦项（见 D-1）；多会话争用记为已知边界 |
| C-4 | cell 进程生命周期语义缺席（重启/驱逐后 cell_id 死引用，上游有换代设计 wai 没有） | **采纳** | D8 补裁决：cell 不承诺跨进程存活；resume 后旧 cell_id 的 wait 应回明确 stale 文案；中断恢复策略写进 exec 描述 |
| C-5 | 账漏两笔：长 cell 每 10s yield 一轮 wait 推理；手机桥接触发 exec 时审批卡在岛上弹、手机端无回音 | **采纳** | 账面补「2 轮成立条件=cell 在一个 yield 窗口内跑完（pragma 调大 yield_time）」；手机场景 request_user_input 需超时默认拒绝（卡透传归移动线） |
| D-1 | P2 cell 借焦应砍：负收益（前台占用拉长+跨会话争用）换微收益 | **采纳** | 已砍 |
| D-2 | progress() 对 CU 是重复建设（cursor_sink 已动作级上岛） | **部分采纳**：cursor_sink 覆盖动作级属实，但 progress() 是**阶段级中文语义叙事**（「正在核对第 3 封邮件」vs `click ok`），非 CU 编排也需要 | 保留，排序让位于父链路与审批闸 |
| D-3 | teach→exec 编译需以 anchor-based 为硬约束（element_index 会话相对，naive 结晶=死索引静默腐坏） | **采纳** | P3 评估约束写死 |
| E-1~E-4 | 排序修正：结构化返回是 R2 前置；审批闸与 R2 同批；panic 监督在 R2 前（现在压旗舰负载上未加固运行时是倒置）；description 注册表挂 P0 | **采纳** | 落地序列重排（7.8.4） |

#### 7.8.2 D3 重写（含主线追加发现）

**主线追加发现（评审未点透）**：拒绝文案经 `TextToolOutput::code_mode_result` 变成 `{"result": "用户未批准…"}` **成功 resolve 给 JS 程序**——程序在结构上无法区分「用户拒绝」与「正常成功」，只能靠对中文文案做字符串匹配。这在直调语境无害（模型读文本），在 code mode 语境是硬 bug。

**D3 重写版**：
1. **现状认账**：CU 敏感闸拒绝=可继续文本（`denied_text` 文案本身合格：明说用户否决、禁止重试绕道）；「拒绝=中止整轮」是岛审批卡（shell/patch/elicitation 线）的语义，不适用于 CU 闸，原 D3 表述作废。
2. **code mode 下拒绝改为结构化错误**：`source=CodeMode` 时 denial 返回 `FunctionCallError` → JS promise reject 成 `ToolCallError`（可 catch、可判），与 §2.3 的 try/catch 契约一致。**不自动杀 cell**——用户要停手随时有接管（D4）与岛上停止手段；「deny→杀 cell」作为语义变更弃用。
3. **授权作用域落定**：cell 级授权键 = `(cell_id, app, reason 类别)`，与既有 memo_key（`app|reason`）对齐，弃用含混的「目标指纹」概念。
4. **exec 来源不继承 session 级授权**：cell 内敏感调用只认 cell 级授权（不读、不写 session memo）——正当重复任务的代价是每个新 cell 多问一次；换来的是 session 级预授权不再成为注入程序的放大器。
5. **嵌套 shell 审批被拒（那条线确实中止整轮）时**：turn 中止须同步 terminate 该 turn 关联的运行中 cell，消除「cell 饿死在 dispatch gate」的未定义态。

#### 7.8.3 威胁模型（最低限度三条）

场景：网页/邮件内容诱导模型写恶意 exec 程序批量外发/删除。叠加面：坐标点击在无 AX 应用绕过敏感闸（模块自认「看不见的拦不了」）+ 审批卡标题是模型自写的 description（可撒谎）+ D3 若做错会降低摩擦。缓解：
1. **审批卡以内核侧事实为主**：目标 app + 命中类别 + 本 cell 内第 N 次，模型的 description 降为辅助文案（防卡面撒谎）；
2. **exec 来源不继承 session 级授权**（7.8.2-4）；
3. **敏感词表补条**：`share/post/reply/forward/转发/回复/分享`（send/publish/发送/发布 已在表）。
无 AX 应用的坐标点击绕闸是既有边界（非 code mode 新增），记录在案，收紧归 CU 线。

#### 7.8.4 落地序列（重排后）

- **P0（验证与量化）**：端到端实测（apple_music 基准 + R1 文案服从率 + claude 降级形态写程序质量）；**prompt 膨胀实测**（增量档 vs 关闭态每轮 token 差）；pragma 加 `description` 键 + cell_id→description 注册表；审批卡标注「来自 exec 程序」。
- **P1（R2 及其前置，顺序即依赖）**：① **computer 结构化返回**（elements 数组进 code_mode_result + output_schema）② **panic catch_unwind 监督**（把旗舰负载压上来之前先加固）③ **elicitation 清空闸**（exec/wait 返回前等审批卡清空）④ **R2 硬导流**（handle 保留 source；变更类直调拦截含 batch 整体判定；自纠文案；`computer_code_first` 逃生口）⑤ **父链路**（cursor_sink 载荷加 cell_id）+ 岛 exec 卡（标题=description、代码可展开、子行归属）。
- **P2（授权与体验）**：D3 重写版落地（结构化拒绝错误 + cell 级授权 + 不继承 session 级 + turn 中止连带 terminate）；progress() helper；敏感词表补条；stale cell 明确文案；上游剩余加固（图像 data:URL、yield grace、cell 四连、--jitless）。
- **P3（结晶，独立评估后启动）**：evolve 车道接 exec 成功程序（入库需用户确认 + 来源会话链路）；teach→exec 编译（**anchor-based 硬约束**，禁用裸 element_index）。
- **已砍**：cell 作用域借焦（负收益）。

#### 7.8.5 追加记录

- **2026-08-13**：完成独立评审的逐条裁决（23 条：采纳 18、部分采纳 3、驳回严重度框架 1、正面确认 2 无动作）与设计修订（D3 重写、R2 白名单/batch 裁决、威胁模型、落地序列重排）。验证方式：全部高严重度 finding 由主线亲自复核源码后裁决——动作枚举/`code_mode_result`/denial 路径/敏感词表/memo_key/`wait_until_clear` grep/cursor_sink 载荷/pragma 白名单/`CONFIRM_DESTRUCTIVE` 门控共 9 处实读，9/9 与评审引用一致；评审 C-1① 经实读驳回（外发主词条在表）。主线追加发现 1 条（denial 在 code mode 下结构性不可判）。

## 8.【2026-08-14 追加】P0-P2 实施与离线测试记录

### 8.1 本次完成(按 §7.8.4 序列)

**内核 Rust 侧(全部落地)**:

| 项 | 落点 |
|---|---|
| P0 pragma `description` 键(白名单+校验+trim,空串归 None) | `wai/code-mode/src/description.rs`(exec 描述模板同步教学) |
| P0 cell_id→description 注册表(cell 结束清理) | `wai/core/src/tools/code_mode/mod.rs` + `execute_handler.rs` 注册 |
| P0 审批卡标注(经 elicitation 问题文本,岛零改动):「来自 exec 程序「X」(本程序内第 N 次)」 | `computer.rs::resolve_approval` + `sensitivity.rs::count_cell_ask` |
| P1① 结构化返回:`code_mode_result` 拆 `<elements_json>` 块出 `elements` 数组(State/Text/Multi 三路),spec 补 `output_schema` | `computer.rs::split_elements_json` + `create_computer_tool` |
| P1② isolate 线程 panic `catch_unwind` 兜底(发失败 Result,cell 不悬挂) | `wai/code-mode/src/runtime/mod.rs::spawn_runtime` |
| P1③ elicitation 清空闸:`UserInputGate`(RAII 计数)包 `request_user_input`,exec/wait 返回前 `wait_until_clear` | `core/src/state/service.rs` + `session/mod.rs` + 两 handler |
| P1④ R2 硬导流:`code_first_block` 在 dispatch 一切副作用之前拦直调变更类(batch 含变更子步整体拦),自纠文案带改写示例与逃生口;`ComputerScope` 增 `code_mode_cell`/`code_first`(手写 Eq/Ord 只比身份三元组——**快照键不分调用来源,直调观察与嵌套动作共享元素索引**) | `computer.rs` + `session_scope.rs` |
| P1④ R1 文案:code-first 生效时 computer 描述追加 CODE-FIRST 段(宣告=拦截=自纠三层同源) | `core/src/tools/spec_plan.rs::maybe_append_computer_code_first_guidance` |
| P1④ 逃生口 `[features.code_mode] computer_code_first = false`(默认 true) | `features/src/feature_configs.rs` + `core/src/config/mod.rs` |
| P1⑤ 父链路:cursor_sink step 载荷带 `cell` 字段 | `cursor_sink.rs::Ctx.cell` |
| P2 D3:CodeMode 来源拒绝改 `FunctionCallError`(JS 收结构化 ToolCallError,不再伪装成功文本);cell 级授权「本程序内不再询问」(键=cell:{id}\|app\|reason,**不继承也不写 session 级**);handle 兜底 NeedsApproval 同步 cell 化 | `computer.rs` + `sensitivity.rs` |
| P2 D4:user_yield 暂停(PAUSE_PREFIX 常量化)且来源是 cell → spawn terminate(cell) | `computer.rs::handle` + `user_yield.rs` |
| P2 progress() helper 全链路:V8 全局→RuntimeEvent::Progress→delegate 默认方法(零波及)→broker→cursor_sink `kind:progress`(不进模型上下文,exec 描述已教) | `code-mode` 四文件 + `delegate.rs` + `cursor_sink.rs` |
| P2 敏感词表补条:share/post/tweet/reply/forward/分享/转发/回复/发帖 | `sensitivity.rs` |
| P2 stale cell 文案(「不跨内核重启存活,store 已失,重新 exec」) | `code-mode/src/service.rs::missing_cell_response` |
| P2 上游加固:图像 data:URL only(拒远程 http(s))+ yield ≥10s 加 1s grace | `value.rs` + `service.rs::yield_timeout` |

**岛 Swift 侧(唯一一处,防误触发)**:overlay 端点对 `kind:progress` 安全丢弃——不加守卫时无坐标载荷会穿透到 CU 感知层(共享指示器/菜单栏状态项被非 CU 的 exec 程序点亮)。UI 渲染(exec 卡/子行/progress 行)**刻意未做**,待开发者手测周期。

### 8.2 离线测试(全程未触碰运行中的岛,未在真机驱动 UI)

- `cargo test -p wai-code-mode`:**41/41 通过**(新增 pragma×4 + progress delegate×1;6 例断言按新语义更新:图片 data:URL 测试素材、stale 文案)。
- `cargo test -p wai-core --lib`(RUST_MIN_STACK=32M):**1887 通过 / 4 例已知既存失败**(schema 夹具、realtime_prompt、MCP 插件策略×2,与改动前基线一致,零新增回归)。新增测试:code_first×7(含 batch 整体拦、快照键无视来源)、structured_return×3、sensitivity cell 隔离/计数/词表×3、UserInputGate×2。排障记录:全量首跑多出 3 例(shell_snapshot/unified_exec×2)为并行编译抢 CPU 的时序颤动(空闲单跑 3/3 过);另 1 例(user_shell proxy)是本机 Clash 环境变量 HTTP_PROXY 漏进测试子环境,unset 后即过——**两者均非回归**。
- `cargo build -p wai-app-server`:出货闭包编译通过(3m56s)。
- `swift build --product Waisland`:岛守卫编译通过(有 Linking)。
- **离线假网关探针**(A/B 两轮离屏 turn,provider=local,零真实 token):**七项端到端检查全 PASS**——CODE-FIRST 段真实到达上行、computer 带 TS 声明、exec 在场且描述含 description pragma 与 progress、关闭态无 exec 无 CODE-FIRST 残留。
- **prompt 膨胀实测(回答 §7.8 C-2)**:增量档 tools 载荷 on=60,980B / off=34,410B,**每轮 +26,570B ≈ +6.6k tokens 常量税**(bytes/4 粗估)。大头:computer +6,772B、**multi_agent_v1 +6,277B(意外大头,后续优化候选:考虑 direct_only 出嵌套面)**、exec 本体 3,802B、exec_command +1,752B、wait 1,391B。

### 8.3 边界与遗留(诚实清单)

1. **行为变更提示**:config.toml 已开 code_mode → 重打包重启后 R2 默认生效(变更类 computer 直调被拦,单步也拦)。不适应时 `[features.code_mode] computer_code_first = false` 一行退出。
2. **未做**:岛 exec 卡/子行/progress 行的 UI 渲染(P1⑤ 岛端,需手测周期);cell 加固四连+2400 行测试搬运(独立一轮,避免夜间盲搬);--jitless(低收益暂缓);P0 真机基准(apple_music ~10 次→1-2 次)需真实模型与真机,待开发者在场。
3. config schema 夹具测试的既存失败,本次 `computer_code_first` 新键会再加一行 diff(根因仍是夹具未再生,`just write-config-schema` 可再生,但既存失败按惯例不追,未动)。
4. `models-manager/prompt.md` 复查结论:**无需变更**——全文无 code mode 段(与零注入决策一致),computer 指导在 exec 程序内同样适用,导流文案全在工具描述层。
5. +6.6k tokens/轮的常量税已实测在账;若不可接受,优先砍 multi_agent_v1 的嵌套投影与压缩 TS 重渲(只留一行签名),此为下一轮候选,本次未动。

### 8.4 追加记录

- **2026-08-14**:P0 全量 + P1①-⑤(岛 UI 渲染除外)+ P2 子集(D3/D4/progress/词表/stale/data:URL/grace)实施完成;离线测试全套通过(明细见 8.2);prompt.md 复查无需变更。验证方式:两 crate 单测 + 出货闭包编译 + Waisland 编译 + 假网关 A/B 探针七项 E2E 检查 + prompt 膨胀量化。

- **2026-08-14 补记(终局验证)**:空闲机器+干净环境的 `wai-core --lib` 终局全量 = **1890 通过 / 恰好 4 例已知既存失败**(schema 夹具、realtime_prompt、MCP 插件策略×2),与改动前基线完全一致——8.2 中首跑的 1887/7 已确认含 3 例并行编译时序颤动,以此终局数字为准。

### 8.5【2026-08-14 追加】三问答复 + CU 长链路离屏基准落地(取代 apple_music 基准)

**① +6.6k tokens 是输入侧**:每轮上行请求 `tools` 数组的定义载荷(TS 声明追加+exec/wait 本体),不是模型产出;属可缓存前缀,网关吃 prompt cache 时实付低于裸值(追加是确定性的,理论可缓存)。

**② §8.3 第二块定性:95% 前端,唯一后端缺口已补**。缺口=岛收到带 `cell` 的 step 却无从知道 cell 属于哪张 exec 卡(cell_id 只在结果文本里)。已补:内核在 cell 启动时发 `kind:"cell"` 旁路消息(cell_id ↔ exec call_id + description,`cursor_sink::emit_cell` + execute_handler 触发),岛据此建索引、description 也免解析 pragma;岛端守卫扩展为 progress/cell 双 kind 安全丢弃。剩余全部是岛 SwiftUI 渲染工作(exec 卡/子行归属/progress 行),内核侧数据齐备。

**③ apple_music 基准弃用,新基准落地** `tools/cu-code-mode-bench/`(靶子 app + 假网关脚本回放,零 token 确定性可重跑,用法见其 README):

- 靶子=随跑随建的最小 `.app`(输入框+Add+计数+行列表,无敏感词标签);**坑:必须是 .app 包**——`pid_of_app` 只认 `.app/Contents/MacOS` 内进程(防 Helper 误命中的既有设计),裸 swiftc 二进制解析不到。
- 三步回放:直调 click(R2 探针)→ exec 程序(15 个嵌套 computer 调用:5 项×set_value/click/get_app_state,消费结构化 elements 做 `count: 5` 验证循环)→ 收尾。
- **首跑结果 5/5 PASS**:R2 拦截+自纠文案+逃生口在场;exec 单轮跑完整条链(墙钟 ~8s,17 个动作事件);结构化验证通过。**轮次账实测:3 个模型轮 vs 直调形态 ≈17 轮**——§7.7 的经济学命题首次被确定性证明。
- **基准顺手抓出一个结构化纯度 bug 并已修**:文本树的 `label =value` 拼接约定(`element_label` 把 AXValue 以 `=` 前缀并入 label)原样漏进 compact elements,程序拿到 `"=count: 1"` 这种脏值。修复=CompactElement 拆出独立 `value` 字段(`split_label_value` 按约定拆回),elements_json 的 fields 头与 computer output_schema 同步声明;文本树路径不动。此修对直调路径也是增益(模型读 value 不再刮 `=` 前缀)。

**追加记录(2026-08-14)**:emit_cell 父链路映射、CompactElement value 字段、基准工具三件套(`TargetApp.swift`/`bench.py`/`README.md`)完成;验证=computer 套件 71/71 通过 + 基准 5/5 PASS(输出与轮次账见上);release 重编+重打包随后完成。

## 9.【2026-08-16 追加】真实会话效率实测：code mode 上线后的量化表现

数据源：`~/.wai/sessions` 全量 rollout（432 个会话）+ 岛等价受控 A/B 探针。分析脚本为一次性排查产物，结论已固化于此。

### 9.1 首要事实校正：R2 至今零会话生效

08-14 18:18 打包后，岛进程直到 **08-16 16:13 才重启**；08-15/08-16 的会话仍跑旧内核。铁证：这些会话里 computer 直调 168 次、code-first 拦截 **0** 次。**本节全部数据反映的是「增量档」（exec 可用、模型自选），不是 R2**。

### 9.2 prompt 膨胀：rollout 数据不可用，受控探针给出岛上真值

- rollout 首请求 input 中位从 ~19.3k（08-05 前）涨到 ~36.6k（后），差 +17.3k——**但这不是 code mode 的账**：按天时间序列显示阶跃发生在 **08-02**（19.9k→33.8k），而 code_mode=true 落地的 08-05 当天**零阶跃**（34,384 vs 前日 34,299）。混淆源为模型切换与工具面/skills 增长。
- 受控 A/B（接真实岛 EventKit MCP + 同一 instructions，仅切 code_mode）：tools 载荷 **ON 76,400 B / OFF 45,224 B，Δ=+31,176 B ≈ +7,794 tokens/请求**，相对 tools+instructions 基线膨胀 **44.6%**。比 §8.2 离屏值（+6.6k）高，因岛的工具面多出 waisland MCP 等（该项单独 +4,572 B）。
- **但 95% 命中缓存**：生效期 1,666 次请求、input 合计 187.1M、cached 177.8M（首请求命中 20.5%，后续 95.8%）。tools 块位于 prompt 最前端，首请求后全程复用。**价格加权后税负 ≈ 1.68M 等效 tokens，而非 raw 的 12.98M。**

### 9.3 净账（生效期 08-10 起，58 个会话 / 1,666 次请求）

| 项 | 量 |
|---|---|
| exec 调用 | 203 次（失败 19，失败率 9%） |
| 成功程序内嵌套工具调用 | 277 次 → **省下往返 93 轮** |
| 失败浪费 | 19 轮（grok-4.6 占 17） |
| 一次往返成本 | ≈16,700 等效 tokens + **15.3s 墙钟中位** |
| 税（价格加权） | ≈1.68M 等效 tokens |
| 收益 | ≈1.55M 等效 tokens |
| **净** | **≈ −0.44M 等效 tokens（略亏）；净省往返 74 轮 ≈ 19 分钟墙钟** |

**时间上净赚（省 19 分钟），token 上略亏**——远非 raw 数字暗示的灾难，缓存是关键缓冲。

### 9.4 核心诊断：exec 被当成「单次调用的包装器」

成功程序的嵌套调用数分布：**中位 1**（113/184 个程序只调 1 次工具，59 个调 2 次，仅 12 个 ≥3 次）。只调 1 次 = 零编排收益，纯开销。典型形态：

```js
const r = await tools.exec_command({"cmd":"for c in black-c 1655-c; do ... done"}); text(...)
```

**模型把编排放在 shell 里，JS 只是传送带。** 对非 CU 任务，bash 本身就是模型更熟练的编排语言，code mode 这一层是多余的。

**按域拆开则泾渭分明**：

| 域 | 程序数 | 嵌套调用 | 均值 | 省下往返 |
|---|---|---|---|---|
| computer（CU） | 61 | 143 | **2.3/程序** | **82 轮（占总收益 88%）** |
| exec_command（shell） | 121 | 134 | 1.1/程序 | 13 轮 |

**收益 88% 来自 CU，而 CU 正是 R2 强制的域；非 CU 的 121 个程序几乎纯是开销。** 这从真实数据侧独立验证了 §7.7 的 D1 修订方向（全局增量档 + CU 域 code-first）是对的——只是它还没运行过。

### 9.5 模型分化：grok-4.6 与 code mode 完全不兼容

| 模型 | 会话 | exec | 失败 | 失败率 | 写成 Python |
|---|---|---|---|---|---|
| gpt-5.6-terra | 11 | 112 | 0 | **0%** | 0 |
| gpt-5.6-sol | 2 | 70 | 1 | 1% | 1 |
| gpt-5 | 4 | 4 | 1 | 25% | 0 |
| **grok-4.6** | 2 | **17** | **17** | **100%** | **14** |

grok-4.6 的失败是**死循环**：写 Python（`SyntaxError`）→ 改 JS 但用 `console.log`（`ReferenceError`）→ 改用 `process`（`ReferenceError`）→ 退回 Python。单会话连错 7 次、另一会话连错 10 次，全程无一次成功，白烧 17 轮 ≈ 5 分钟 + 0.32M 等效 tokens。工具描述明写「no Node, no console」且列了 `text()` helper，grok 读不进去。

### 9.6 其他观测

- **exec 墙钟极短**：中位 0.3s、P90 4.1s、最大 30.2s；仅 2% 超过 10s 触发 yield/wait 续跑。cell 长驻与 wait 续跑在真实负载里几乎用不上。
- 工具调用构成（生效期）：exec_command 819、computer 434、update_plan 216、exec 203。

### 9.7 结论与行动候选（未实施，待裁决）

1. **R2 的价值判断维持**：收益 88% 集中在 CU，方向被数据独立证实；但需重启后重测才有 R2 的真实数字。
2. **grok 系必须拦在 code mode 外**（最高优先）。现成机制：models.json 给 grok 系标 `tool_mode: Direct`（模型元数据优先于 feature）。否则 grok 用户 100% 白烧轮次。
3. **非 CU 域的 exec 是净负**：可考虑把 `exec_command` 移出嵌套面（`direct_only`，上游同款机制 wai 尚未实现），只保留 computer 等无 shell 替代品的工具在 code mode 里。此举同时砍掉 exec_command 的 +1,752 B 投影税。
4. **膨胀瘦身候选**：multi_agent_v1 单项 +6,277 B、waisland MCP +4,572 B，两项占总膨胀 35%，且都不是 CU 编排的必需品。

## 10.【2026-08-16 追加】§9 重大更正：R2 一直在生效，且把 code mode 从净亏转成净赚

**§9.1 的判断是错的，特此更正。** 开发者指出 08-14 打包后已重启过（今天 16:13 的重启是无关修复）。复查发现我用错了判据：我数了「computer 直调次数」就下结论，**却没拆开动作类型**——而 R2 只拦变更类动作，观察类（get_app_state/find_elements/inspect_element/zoom）本就该直调放行。**§9.1 的「铁证」根本不是证据。**

### 10.1 正确判据：变更类动作的去向

| | 打包前（无 R2） | **打包后（R2 生效）** |
|---|---|---|
| 变更类动作总计 | 56 次 | 69 次 |
| ├ 直调 | **48 次（86%）** | **0 次（0%）** |
| └ exec 内 | 8 次（14%） | **69 次（100%）** |
| 观察类直调 | 65 次 | 168 次（全部放行） |
| exec 程序含 computer | 6 个 | 55 个 |
| CU 编排省下往返 | 12 轮 | **70 轮** |

**变更类动作 86% 直调 → 100% 经 exec，观察类 168 次全部正常直调。** 这是 R2 的完美签名。

**为什么零拦截记录**：模型读了描述层的 CODE-FIRST 文案（R1）就直接服从了，**一次都没尝试过直调变更动作**，所以 handler 拦截（R2）作为兜底从未触发。宣告层生效 = 拦截层空转，这正是「塌缩三层一致」设计的理想结果，而非失效。

模型自发用出了 D7 设计的 **mutate-then-verify 范式**（未经任何额外提示）：

```js
const a=await tools.computer({action:"click",app:"Microsoft Edge",element_index:"43"});
text(a.result||"clicked");
await new Promise(r=>setTimeout(r,1200));
const s=await tools.computer({action:"get_app_state",app:"Microsoft Edge"});
text(s.tree||""); if(s.image_url) image(s.image_url);
```

### 10.2 净账重算（按打包边界切开）

| | 打包前（46 会话/1,028 请求） | **R2 生效（8 会话/638 请求）** |
|---|---|---|
| 缓存命中 | 94.9% | 95.1% |
| 一次往返成本 | 14,600 等效 tokens / 16.5s | 20,044 等效 tokens / 13.3s |
| 税（价格加权） | 1.12M | 0.55M |
| CU 省下 | 12 轮 ≈ 0.18M + 3 分钟 | **70 轮 ≈ 1.40M + 16 分钟** |
| **净（CU 侧）** | **−0.95M（亏）** | **+0.85M（赚）+ 省 16 分钟** |

**R2 把 code mode 从净亏 0.95M 转成净赚 0.85M 等效 tokens。** §9.3 那个「净亏 0.44M」是两个窗口混算的结果，掩盖了 R2 的真实效果；§9 其余按域拆分的结论（收益 88% 来自 CU、非 CU 域是净负、exec 被当包装器用）**在打包前窗口依然成立**，且正是 R2 要解决的问题——R2 生效后 CU 侧嵌套 computer 的程序从 6 个涨到 55 个。

### 10.3 不受影响的结论

- **grok-4.6 失败率 100%**（17/17，写 Python 死循环）——R2 生效期的 18 次失败绝大多数是它。仍需 models.json 标 `tool_mode: Direct` 拦在 code mode 外。
- **膨胀 +7,794 tokens/请求（44.6%）但 95% 命中缓存**——受控 A/B 结论不变。
- **非 CU 域（exec_command）的 exec 是净开销**——中位仅嵌套 1 次，模型把编排放在 shell 里。移出嵌套面的建议仍成立，且 R2 证实后更该做：让 code mode 专注 CU。

### 10.4 方法论教训

**判据必须落在机制的真实语义上，不能用相关量代替。** 「computer 直调次数」与 R2 是否生效**无因果关系**——R2 从设计上就允许观察类直调（§7.7「眼睛直调，手进程序」是明写的核心原则），我却拿总调用数当证据，还称之为「铁证」。正确判据从一开始就该是「变更类动作的去向」。这类错误在自己写的机制上尤其危险：熟悉感会让人跳过验证。

**追加记录（2026-08-16）**：更正 §9.1 的错误结论；按打包边界重切全部效率数字，确认 R2 生效且净收益为正。验证方式：动作类型拆分（直调 68 次观察/0 次变更 vs 打包前 48 次变更直调）、exec 程序内嵌套动作解析（修正正则漏掉的无引号键形式）、按窗口独立净账。

## 11.【2026-08-16 追加】grok 钉 Direct + 提效究竟发生在哪个域

### 11.1 grok 系钉 `tool_mode: Direct`（已落地）

**前提更正**：grok **不在 models.json 里**（该文件只有 15 个模型，全是 gpt/claude/gemini 系），它走 `model_info_from_slug` 的 fallback。往 models.json 塞 grok 条目要凭空编造 context_window 等元数据，且网关的 grok slug 会变（grok-4.6/4.5/code-fast/带 vendor 前缀），逐条枚举必漏。

**落点**：`models-manager/src/model_info.rs::model_info_from_slug`，紧挨既有的 claude 上下文窗口分支，同一模式：

```rust
let tool_mode = lower.contains("grok").then_some(ToolMode::Direct);
```

**为什么这一位管用**：`turn_context.rs:181` 是 `model_info.tool_mode.unwrap_or_else(|| …features…)`——模型元数据**优先于** feature flag，所以 `features.code_mode=true` 仍开着，但 grok 会话拿到 Direct：exec/wait 不出现在它的工具面，CODE-FIRST 段也不追加（`spec_for_model_request` 要求 tool_mode 是 CodeMode 系）。其他模型不受影响。

测试：`grok_slugs_pin_direct_tool_mode`（4 种 slug 变体）+ `non_grok_slugs_leave_tool_mode_to_features`，均通过。**注意 models.json/prompt.md 同为 `include_str!` 编译进内核，此改动同样必须 rebuild helper 才生效。**

### 11.2 提效发生在哪：CU 独占，日常侧为零

按「程序内是否出现 `tools.computer`」把 exec 程序分成 CU 与日常两类：

| | 打包前（无 R2） | **R2 生效** |
|---|---|---|
| CU 程序 | 6 个，嵌套中位 4，**省 14 轮** | 55 个，嵌套中位 2，**省 70 轮** |
| 日常程序 | 110 个，嵌套中位 1，省 13 轮 | 97 个，嵌套**均值 0.8**，**省 0 轮** |
| CU 占收益 | 52% | **100%** |

**结论：本次改动的提效 100% 发生在 CU，日常轮次一轮没省。**

日常侧的 97 个程序嵌套均值 **0.8**——不少程序连一次工具调用都没有（纯字符串/计算），有工具调用的也基本是 `const r = await tools.exec_command({...}); text(...)` 包一层。**省 0 轮**意味着这些 exec 与直接调 exec_command 的往返数完全相同，却额外付了 JS 包装的 output tokens 与一次 V8 启停——**日常域是净负，只是负得不多**。

根因在 §9.4 已诊断：**shell 本身就是编排语言**，模型把循环/条件写在 `for c in …; do … done` 里，JS 层只是传送带；而 computer 没有 shell 那样的组合能力，只能靠 JS 编排，这才是 code mode 不可替代的地方。

**行动建议（未实施）**：把 `exec_command` 移出 code mode 嵌套面，让 code mode 专注 CU。收益两头：砍掉日常域的净负，且省下 exec_command 的 TS 投影税（+1,752 B/请求）。上游有现成机制（`direct_only_tool_namespaces`），wai 尚未实现该配置位——需要补一小段 spec_plan 逻辑。风险：日常任务里偶尔的「读文件→判断→再执行」链会失去 exec 编排能力，退回多轮。建议先量化这类链在真实会话中的占比再动。

**追加记录（2026-08-16）**：grok fallback 钉 Direct 已实施并测试通过；CU/日常提效拆分完成（R2 期 CU 占 100%）。验证方式：`cargo test -p wai-models-manager` 全量通过 + tool_mode 优先级实读确认（turn_context.rs:181）。

**交付验证（2026-08-16）**：release 重编 + 重打包完成，并对**打包后的真实二进制**跑离屏 A/B 探针确认：`grok-4.6` → exec/wait 均不在工具面、computer 无 CODE-FIRST 段（Direct 生效）；`gpt-5.6-terra` → exec/wait 在场、CODE-FIRST 段在场（CodeMode 不受影响）。

## 12.【2026-08-16 追加】exec_command 移出嵌套面的可行性量化（只做分析，未改代码）

§11.2 提出「把 exec_command 移出 code mode 嵌套面」，并把风险记为「日常任务里『读文件→判断→再执行』的链会失去编排能力，退回多轮」。本节量化这个风险，**结论是该风险在真实数据里不存在**。

### 12.1 判据设计

「调了几次 exec_command」不是判据——多次调用未必有损失。真正决定损失的是**后一次调用是否依赖前一次的结果**：

| 形态 | 移出嵌套面后 | 损失 |
|---|---|---|
| ① 单次调用 | 模型直接调 exec_command | **零**（反而省掉 JS 包装） |
| ② 多次但相互独立 | 合并成一条 shell（`;`/`&&`/后台并行） | 近零（失去 per-call 输出预算与 exit_code 分离） |
| ③ 多次且有依赖链 | 退化成 N 轮往返 | **真实损失** |
| ④ 与其他工具混用 | shell 替代不了 computer 等 | **真实损失** |

依赖检测：抽出 `const X = await tools.…` 的绑定，再看后续 exec_command 的**参数区间**内是否引用了更早的绑定名。检测器经合成用例验证可正确命中变量直插与模板串两种依赖写法；它对单字母变量有假阳性（`\ba\b` 会匹配 shell 串里的 `/a`）——**方向安全**：一个过度敏感的检测器在真实数据里仍报零依赖，是更强的证据。全部多调程序另经人工逐个核对。

### 12.2 结果：268 个真实 exec 程序，零依赖链

**全域（code mode 生效期 268 个程序）**：纯 shell 170（63.4%）、纯其他工具含 CU 65（24.3%）、零工具调用的纯计算 31（11.6%）、混用 2（0.7%）。

含 exec_command 的 172 个程序分类：

| 类别 | 数量 | 占比 |
|---|---|---|
| ① 单次调用 → 零损失 | 157 | **91.3%** |
| ② 多次但相互独立 → 可合并 | 13 | 7.6% |
| ③ **多次且有依赖链 → 真实损失** | **0** | **0%** |
| ④ 混用其他工具 → 受损 | 2 | 1.2% |

**移出后需额外付出的往返 ≈ 2 轮**（且这 2 个混用程序全在 08-12，属打包前）。

那 13 个多调程序**全部是 `Promise.all([...])` 并行扇出**（人工逐个确认），不是依赖链——每次调用还各带独立的 `max_output_tokens`（如 30000×2）。合并成单条 shell 仍是 1 轮往返，只损失 per-call 的输出预算与 exit_code 分离，属可接受降级。

### 12.3 R2 生效后更干净

| | 打包前 | **R2 生效** |
|---|---|---|
| 含 exec_command 的程序 | 106 | 80 |
| 其中 1 次调用 | 93（87.7%） | **80（100%）** |
| 多次调用 | 13（全 Promise.all） | **0** |
| shell 与其他工具混用 | 2 | **0** |

**R2 生效期的 152 个 exec 程序里，shell 侧 100% 是单次包装、零混用。** 移出嵌套面在当前形态下是**纯收益、零损失**。

### 12.4 收益侧

移出 shell 家族（`exec_command` + `write_stdin`，同属 unified_exec，要走一起走）可省 TS 投影 **2,849 B/请求 ≈ 712 tokens/请求**，占当前 code mode 总膨胀（31,176 B）的 **9%**。叠加消除日常域的净负（§11.2：97 个程序省 0 轮却多付 JS 包装与 V8 启停）。

### 12.5 裁决建议

**数据支持移出**，且比预想干净得多：假设的依赖链风险为零，R2 后连并行扇出都消失了。但有两点需在动手前确认：

1. **机制缺位**：wai 没有上游的 `direct_only_tool_namespaces` 配置位，且内核工具都是 `ToolName::plain`（无 namespace），`excluded_tool_namespaces` 够不到它们（§0 既有结论）。要么补一个按工具名的排除位，要么给 `ToolExposure` 加「仅直调」变体——后者影响面更大。
2. **样本偏窄**：R2 生效期只有 8 个会话、152 个 exec 程序，且集中在演示文稿制作类任务。建议再攒一周日常使用数据复核，尤其关注是否出现「shell 读结果 → JS 判断 → computer 操作」这类跨域链（目前 0 例，但正是 code mode 该擅长的形态）。

**追加记录（2026-08-16）**：完成 exec_command 移出嵌套面的可行性量化，未改代码。验证方式：268 个真实 exec 程序全量分类 + 依赖检测器合成用例验证 + 13 个多调程序人工逐个核对 + 按打包边界分窗对比。

## 13.【2026-08-17 追加】岛 UI 父子树（D 层）—— 锚点推断被证伪，链路重构后落地

### 13.1 交接里的推断不成立，且问题比预想更根本

交接判据是「`cell.callID == AgentStep.id`，字符串直接相等即可挂」，并要求落地第一步就实测它。实测结论：**不成立**。离屏探针（自建 `WAI_CURSOR_SINK` 监听 + 假网关发一次 exec，零 token、不碰运行中的岛）同时抓两侧：

- `cell.callId = probe-exec-1`（exec 工具调用的 call_id）
- 唯一的 `commandExecution` item：`id = exec-4c41f6f8-…`，`command = /bin/zsh -lc 'echo anchor-probe'`

那条 item 是 **exec 内部嵌套的 shell 调用**（id 即 `call_nested_tool` 的 `exec-{uuid}`），不是 exec 本身。进一步全量 dump 所有通知：**含 exec JS 源码的通知 0 条**——`CodeModeExecuteHandler` 一条 `EventMsg` 都不发（grep 实证：code_mode 模块只有我加的两处 cursor_sink 旁路），外层 exec 对 app-server 客户端完全不可见。

### 13.2 真正的结构：两条链完全倒置

| | 父行（exec） | 子行（嵌套调用） |
|---|---|---|
| **实时链**（app-server 通知） | ❌ 无 | ✅ 有（`commandExecution` 等，id = `exec-{uuid}`） |
| **resume 链**（rollout） | ✅ 有（`custom_tool_call:exec`，含 JS 源码） | ❌ 无（嵌套调用不入 rollout，真实会话实证：R2 期 125 次嵌套 computer 一条未记） |

实时链**只见子不见父**，resume 链**只见父不见子**。交接里「先走静态子行更便宜」的直觉是对的，但原因更强：**对 resume 链，静态解析是唯一可能的子行来源**。

### 13.3 落地方案

**内核补三条旁路信号**（都走既有 cursor_sink，不碰 `EventMsg`——扩它要波及 6 个 crate）：

| kind | 时机 | 字段 | 用途 |
|---|---|---|---|
| `cell`（扩展） | exec 起跑 | +`source`（JS 原文） | 实时链没有别处能拿到源码，父行详情窗靠它 |
| `nested`（新） | 每次嵌套调用 | `cell` `callId` `tool` | **实测 `callId` 与 thread item id 完全相等** → 子行精确挂载，不用启发式 |
| `cellEnd`（新） | cell 终态 | `cell` `ok` | 实时链唯一的父行落定信号 |

**岛侧**：`AgentStep` 加 `parentID`；bridge 在 `cell` 到达时**合成父行**（id 取 exec 的 call_id —— 与 resume 链的 rollout call_id 同值，两条链父行 id 天然一致）、`nested` 建 callId→cell 表、两处 `stepSnapshot` 出口回填 `parentID`、`injectComputerStep` 接住 `cell`（交接坑 #1）；resume 侧 `execChildSteps` 静态解析铺子行。视图层子行缩进 14pt 并换 `└`。

**共用词表**：新增 `AppServerBridge.nestedCallTitle(_:)`，实时链的真实 item 与 resume 链的静态子行说同一句话（交接坑 #2），单测锁死。

### 13.4 JS 对象字面量解析器：从「不值得」变成「绕不开」

交接把它列为已知缺口并判断「单看收益不值」。实际卡住了：真实 R2 期的 CU 程序**主流形态就是裸键**——`tools.computer({action:"click",app:"Microsoft Edge",element_index:"43"})`。不归一，子行只能显示一整行 JS 原文。

补了最小归一化器（`normalizedLiteral`）：只做两件事——裸键补双引号、单引号串换双引号，字符串内部一律不碰；模板串（反引号）直接放弃归一、回退原文。附带收益：**悬停全文里的参数也从 `{ path: "rfd3.md" }` 变成 `rfd3.md`**（一条旧断言正是钉着这个缺陷，已按改善后的行为更新）。

### 13.5 验证

- `swift test` **211/211**；`cargo test -p wai-core --lib -- code_mode computer` **87/87**。
- 新增单测：静态子行的顺序/归属/id 派生、非 exec 不长子行、**实时父行与 resume 父行同 id 同词形**（挂载锚点漂了子行就挂空）、子行标题词表两链一致、裸键/单引号/模板串三种字面量。
- 端到端 `tools/cu-code-mode-bench/verify-tree-wiring.py`（固化进仓）：跑 CU 基准并抓四条信号，**6/6 PASS**——基准无回归、cell 带 callId 与源码、16 次嵌套全部归属到已知 cell、cell 内 CU 动作全部带 cell、cellEnd 到达。
- 一处判据自纠：初版把「所有 step 都带 cell」当通过条件，实际**直调动作（含被 code-first 拦下的那次）本就不属于任何 cell**；已改为只要求嵌套那批闭合。同时修正 `code_first_block` 的注释——它挡的是感知层副作用（雾幕/光标/让位），事件流与步骤行仍由外层 `observe` 记一笔，这与让位/硬拒绝/破坏性闸门的既有设计一致。

### 13.6 已知不对称与未做

- **progress 永远不进 resume**（cursor_sink 旁路、不入模型上下文），交接已认领，设计照此对待。
- **子行语义两链不同**：实时是「实际执行了什么」（真实状态/输出，循环 5 次就是 5 行），resume 是「程序里写了什么」（静态结构，循环只有 1 行）。这是数据源决定的，无法消除；两链的**父行**与**词表**已对齐。
- resume 子行统一 `.done`（rollout 不记嵌套成败），不伪造失败态。
- 未做：`update_plan` 的数组类参数仍压成一行（归一器能解析，但展开数组的收益不明）；子行的悬停/详情窗复用父行组件，未做子行专属输出。

**追加记录（2026-08-17）**：岛 UI 父子树落地。验证方式：锚点推断经离屏双侧探针证伪并重构 → 内核三信号 + 岛侧五处接线 + 视图缩进 → Swift 211/211、内核 87/87、端到端 6/6；release 重编+重打包完成。
