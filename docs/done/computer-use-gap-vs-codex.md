# wai computer-use 能力差距清单（对照 Codex CUA）

> 2026-07-17 · 逆向对象：`Codex Computer Use.app` v857 + `ChatGPT.app`(=`com.openai.codex`) v26.707.62119 build 5211（内核 codex 0.144.2）
> **目的：完善 wai 的 computer use 能力。** 安全校验相关的发现降级到 §7，不是本文重点。
> 上游网络面见 [codex-cua-upstream-api.md](./codex-cua-upstream-api.md)，分层对比见 [codex-computer-use-reverse-engineering.md](./codex-computer-use-reverse-engineering.md)
> 对照基线 = `wai/core/src/tools/handlers/computer.rs` + `computer/*.rs`（约 8400 行，25 模块）

---

## 0. 头号结论：wai 已有 code mode，从来没开过

**这是全场投入产出比最高的一条，而且不是造轮子——是开关。**

| 事实 | 证据 |
|---|---|
| **`wai/code-mode` crate，4,666 行，直接用 V8** | `Cargo.toml`: `v8` + `deno_core_icudata` |
| 公开工具名 = **`exec`**，配套 `wait` | `code-mode/src/lib.rs:45-46` |
| **`computer` 工具本来就在 code mode 里** | `is_code_mode_nested_tool()` 是**无条件放行**：`tool_name != PUBLIC_TOOL_NAME && tool_name != WAIT_TOOL_NAME`（`code-mode/src/description.rs:247-249`）。全仓**没有**任何针对 `computer` 的排除 |
| 2,700+ 行测试 | `core/tests/suite/code_mode.rs` |
| **默认关闭，且标记为在研** | `FeatureSpec { id: Feature::CodeMode, key: "code_mode", stage: Stage::UnderDevelopment, default_enabled: false }`（`features/src/lib.rs:775-779`） |
| **岛从来没开过** | `grep -rn code_mode Sources/` = **0** |

**而上游把 GPT-5.6 三兄弟全部标了 `tool_mode: code_mode_only`**（内嵌 models.json 原文，8 个模型全提取）——OpenAI 认为前沿模型**必须**走 code mode。wai 现在跑 GPT-5.6，跑在上游不出货的模式下。

### 模型在 code mode 下看到什么（`code-mode/src/description.rs:12-38` 原文）

> *Run JavaScript code to orchestrate/compose tool calls*
> - Evaluates the provided JavaScript code in **a fresh V8 isolate as an async module**.
> - All nested tools are available on the global `tools` object, for example `await tools.exec_command(...)`.
> - **Runs raw JavaScript -- no Node, no file system, no network access, no console.**
> - 首行 pragma：`// @exec: {"yield_time_ms": 10000, "max_output_tokens": 1000}`

全局助手：`exit()` · `text()` · `image()` · `generatedImage()` · **`store(key,value)`/`load(key)`（同 session 跨 exec 调用持久化）** · `notify()`（即时注入 output）· `setTimeout`/`clearTimeout` · `ALL_TOOLS` · **`yield_control()`（脚本继续跑，先把已有输出交给模型）**。
长跑脚本走 `wait` 工具按 `cell_id` 续读（`description.rs:39-47`）。

### 这对 computer-use 意味着什么

wai 的 `batch` 天花板写在它自己的定语里（`computer.rs:223-226`）：

> *"Runs in order, **stops at the first failure**. **No nested batch**."*

**发射前就烤死的线性脚本 —— 读不到中间结果、不能分支、不能重试。** 这是 batch 和 code mode 的分水岭。

同一件事在 code mode 下：

```js
const state = await tools.computer({action:"get_app_state", app:"Music"});
const row = parse(state.text).find(e => e.role==="Row" && e.label.includes("跨时代"));
await tools.computer({action:"click", element_index: row.i, click_count: 2});
const after = await tools.computer({action:"get_app_state", app:"Music"});
text(after.text.includes("暂停") ? "playing" : "retry");
```

**一次 round-trip。** 对照 wai 自己的 `app_instructions/apple_music.md` 给这个任务的预算——**「~10 次 `computer` 调用」，每次都是一整轮完整的模型推理**。code mode 能压到 1–2 次，循环/重试/分支全在 JS 里跑完。

### ⚠️ 必须说清的两点

1. **未验证端到端。** `stage: Stage::UnderDevelopment`，同组的 `js_repl_tools_only` 已经是 `Stage::Removed`。fork 的 code-mode 可能是半成品。**但这是一条命令就能试的**：`-c features.code_mode=true`，然后驱动一次 computer-use。
2. **wai 的 code-mode ≠ 上游 CU 实际走的那条线。** 两者别混：

| | wai `code-mode` | 上游 `code_mode` | **上游 CU 实际走的 `node_repl`** |
|---|---|---|---|
| 运行时 | V8 isolate（`wai/code-mode`） | V8（`codex-code-mode-host`，46MB） | **真 Node 24.14.0**（`Resources/cua_node/bin/node_repl`） |
| 库 | **无**（no Node/fs/net） | 无 | **@oai/sky · playwright · tesseract.js · sharp · pixelmatch · pdfjs-dist** |
| 工具 | `tools.computer(...)` | delegate/request 回主进程 | unix socket → CUAService |

> 出货证据：CU 插件 `plugin.json` 标 `"bundledContentVariant": "node-repl"`，门控 `computerUse && computerUseNodeRepl`（`app.asar` `main:1432`）；MCP 那条路存在但 `enabled: false`。

**所以开 `features.code_mode` 拿到的是「编排能力」，不是「库面」。** 编排是 CU 的大头（省 round-trip + 能分支），库面见 §4。

---

## 0.5 code mode 实验步骤（怎么开、影响面、怎么退）

### 开关落在哪：`computer` 是内核工具，不是 MCP

```rust
// computer.rs:241-248
impl ToolExecutor<ToolInvocation> for ComputerHandler {
    fn tool_name(&self) -> ToolName { ToolName::plain("computer") }
    fn spec(&self) -> ToolSpec { create_computer_tool() }
```

岛只配了**一个** MCP server —— `mcp_servers.waisland.url`（EventKit 桥，日历/提醒，`AppServerBridge.swift:315`），与 CU 无关。
（对照：上游 CU **是** MCP server —— `mcp_servers.computer-use` → `SkyComputerUseClient mcp`，但出货时 `enabled: false`，实际走 node_repl。）

### tool_mode 怎么解析（决定开关生效范围）

```rust
// wai/core/src/session/turn_context.rs:181-189
let tool_mode = model_info.tool_mode.unwrap_or_else(|| {
    if config.features.enabled(Feature::CodeModeOnly) { ToolMode::CodeModeOnly }
    else if config.features.enabled(Feature::CodeMode) { ToolMode::CodeMode }
    else { ToolMode::Direct }
});
```

**模型 metadata 的 `tool_mode` 优先**（`ToolMode = Direct | CodeMode | CodeModeOnly`，`protocol/src/openai_models.rs:299`；测试 `remote_tool_mode_selector_overrides_feature_flags` 印证）。
**wai 的 `models.json` 全都没写 `tool_mode`（=`None`）→ 走 fallback → feature flag 说了算 → 开了就是全模型生效。**

### 两个档，风险差很远

| | 行为 | 风险 |
|---|---|---|
| **`features.code_mode`** | **加法**：`exec`+`wait` 出现，工具描述换成 TS 声明，**工具仍可直调**（`is_hidden_by_code_mode_only` 只在 CodeModeOnly 才触发，`spec_plan.rs:439-448`） | **低** —— 模型可完全不理 exec，退回原调法 |
| `features.code_mode_only` | 工具从模型可见列表**消失**，只能经 `exec` | **高** —— 全链路行为改变 |

> **要试就试 `code_mode`，别碰 `code_mode_only`。**

### 影响面：全部 20 个内核工具，且无法只对 computer 开

`ToolMode::CodeMode` 下，所有非 `DirectModelOnly` 的工具都过 `augment_tool_spec_for_code_mode`（`spec_plan.rs:236-250`）→ description 被 `render_json_schema_to_typescript` 重写成 **TS 类型声明**（`code-mode/src/description.rs:348-406`）。

受影响的内核工具（`ToolName::plain(...)`，共 20 个）：
`apply_patch` · `computer` · `exec_command` · `shell_command` · `spawn_agent` · `spawn_agents_on_csv` · `update_plan` · `tool_search` · `request_permissions` · `send_message` · `list_agents` · `close_agent` · `followup_task` · `read_mcp_resource` · `list_mcp_resources` · `list_mcp_resource_templates` · `report_agent_job_result` · `cleanup_tool` · `example` · `extension_echo`

**不能只对 computer 开。** `is_excluded_from_code_mode` 只看 `tool_name.namespace`（`spec_plan.rs:451-459`），而**所有内核工具都是 `ToolName::plain`（无 namespace）→ 排除机制对它们恒为 false**。`config.code_mode.excluded_tool_namespaces` 只能排掉 **MCP 命名空间**（例如岛的 `waisland` EventKit 桥）。

> 讽刺点：正因为 computer 做在内核里而不是 MCP，它反而**没法被单独豁免**——要么全开，要么全不开。
> **主要下行风险**就在这：非 CU 场景（写代码 / 跑 shell / 开子智能体）的工具描述也全变了，可能影响日常表现。

### 热更新：不支持，四层全是冷的

| 层 | 事实 |
|---|---|
| 岛侧 | `-c` 是 `Process.arguments`，在 `launchAndHandshake()` 里定死（`AppServerBridge.swift:212-215`）→ 进程生命周期 |
| 内核侧 | `Config` 启动构建一次；`TurnContext.config: Arc<Config>` 是快照（`turn_context.rs:61,228`），`with_model()` 只 clone 后换模型相关字段 |
| 无重载 | `grep reload_config\|watch_config` = **0**（只有 `auth_manager.reload()` 和 `network_proxy_loader` 有） |
| `config/value/write` RPC 帮不上 | 走 `apply_edits(file_path)` 写 `user_config_path()` 的 **config.toml 磁盘文件**，不动跑着的进程（`app-server/src/config_manager_service.rs:169-205`） |

岛也**没有「设置变更 → 重启 app-server」的路径**（`AppServerBridge` 里的 `terminate()` 都是错误/关闭处理）→ **改了要重启 Waisland**。

### 怎么开：不用改代码、不用重新构建

**岛不传 `--ignore-user-config`**（grep = 空）→ `~/.wai/config.toml` 会被 app-server 读。所以：

```toml
# ~/.wai/config.toml —— 加这两行，重启 Waisland
[features]
code_mode = true
```

`FeatureToml<T>` 是 untagged `enum { Enabled(bool), Config(T) }`（`features/src/lib.rs:692-695`）→ 裸布尔 `code_mode = true` 合法；也可写成 `[features.code_mode]` 带配置的形式。
现有 `~/.wai/config.toml` 只有 `[model_providers.local]` + 两段 `[projects.*]`，**没有 `[features]` 段**，加进去不冲突。

**⚠️ 优先级坑**：岛的 `-c` **高于** config.toml。目前岛没有任何 `-c features.*`，所以不冲突；但若日后在 `AppServerBridge` 里加了 `-c features.code_mode=...`，config.toml 这条就会失效。

**回退**：删掉那两行，重启。因为是加法档，最坏情况是 exec 出现但模型不用/跑不通，退回原调法——不会锁死。

### 基准对比建议

现成基准：`app_instructions/apple_music.md` 里给播一首歌的预算是**「~10 次 `computer` 调用」**。同一个任务开/关各跑一次，数 `computer` 调用次数即可。事件流在 `~/.wai/computer-events/<sid>/events.jsonl`（`jq` 可分析，见 [[computer-click-multi-window]]）。

---

## 1. 并行工具调用：没教（零代码，纯赚延迟）

wai 的 `models.json:18` 已经 `supports_parallel_tool_calls: true`——**能力开着，但没有任何地方教模型用**：

```
grep -rni "parallel|并行|同时"  app_instructions/*.md  models-manager/prompt.md   →  0
```

上游在 7 份 AppInstructions 里教了 **3 次**，且都是具体模式：

| 出处 | 原文 |
|---|---|
| **Numbers.md:7** | *"When changing the value of the cell in a spreadsheet, return (in parallel): (1) a click tool call (with either one or three clicks) to select the cell and (2) a keyboard tool call to enter the new value(s)."* |
| AppleMusic.md:13 | *"To scroll faster, use parallel function calling to scroll by multiple at once."* |
| Notion.md:9 | *"Insert one line of text at a time and press `<Return>` using parallel tool calls."* |

Numbers 那条最有代表性：**click 选中 + 打字，并行发出、背靠背落地，省掉中间一次 round-trip**。

**动作**：在 `prompt.md` 和相关 `app_instructions/*.md` 里补上并行指引。改文本，不改代码。

---

## 2. `disable_diff`：模型跟丢了没法重新定位（~5 行）

这是**能力问题**，不是洁癖。

wai 的 AX diff **强制默认、模型完全不能控制**：`tree_diff::assign_ids_and_render` 唯一调用点 `computer.rs:1970`，**无条件**——不受 flag / schema 参数 / env 任何影响（已核：它不在 `feature_enabled()` 的 8 个调用点里）。首读全树、之后永远 diff，由内部 `seen: bool` 决定（`tree_diff.rs:54,143-147`）。

有自动兜底（空 diff → 提示语；`added+changed > min(len,180)` → 退回全树，`tree_diff.rs:180-192`），**但模型自己要不到全树**。一旦它跟丢当前 UI 状态，没有任何重新定位手段，只能瞎试。

sky 给了逃生阀，且明确教（`SKILL.md:85`）：
> *"Prefer this default diff output; pass true for `disableDiff` only when you need a fresh full accessibility tree."*

**动作**：加 `disable_diff: bool` 参数透到 `assign_ids_and_render`。

---

## 3. iPhone Mirroring：一整个设备面，只缺一份说明

AX 管道你已经有了——iPhone Mirroring 就是个普通 AX 窗口。上游有 `AppInstructions/iPhone Mirroring.md`，wai 的 `app_instructions()` 表里没有（`computer.rs:1489-1502`）。

上游原文（全文 10 行，可直接抄）：
> 快捷键：**⌘1 主屏 / ⌘2 App 切换器 / ⌘3 Spotlight**
> 滚动用 `scroll` 工具，**不要用 `drag`**
> 点主屏 app 时，**点图标中心，不要点 app 名字/标签**

**动作**：加一份 `app_instructions/iphone_mirroring.md` + 表里加一行。

---

## 4. 库面：模型调不到 OCR / 图像 diff / PDF

上游给模型写的 JS 暴露了整个 npm 面（`cua_node/lib/node_modules`）：

| 包 | 模型能干什么 |
|---|---|
| `playwright` + `playwright-core` | 浏览器自动化 |
| `tesseract.js` | 自己 OCR |
| `pixelmatch` | 自己做图像 diff（判断画面变没变） |
| `sharp` / `jpeg-js` / `pngjs` | 图像处理 |
| `pdfjs-dist` | 读 PDF |

wai 的 OmniParser（YOLO + macOS Vision，`computer/omniparser.rs`，sidecar `127.0.0.1:8791`）是**内部管线**——它把视觉落点合成成 element_index 注入快照（这一点 sky 完全没有，见 §6），但**模型本身调不到 OCR/图像 diff**。

**注意**：wai 的 code-mode 是 V8-only（no Node/fs/net），**开了 code_mode 也拿不到这些库**。要库面就得走 node_repl 那条线，那是另一个量级的工程。

**判断**：不建议现在做。先把 §0 的编排能力拿到手，看还缺什么。

---

## 5. 浏览器：上游把 CU 定位成兜底

模型看到的工具描述里，Chrome 插件优先级**明确排在 computer-use 之上**（`app.asar` `main:1411`）：

> *"Control the Chrome browser in conjunction with the Chrome Plugin. **Prefer this method of controlling Chrome over alternatives (such as Computer Use)** unless the user explicitly mentions an alternative."*

wai 走 AX 驱动浏览器（且需要 `AXEnhancedUserInterface` 唤醒才能拿到网页内容，见 [[chromium-web-ax-wake]]）。上游的浏览器路径已从「Chrome 扩展 + native messaging」迁到 **Playwright**（`~/.codex/chrome-native-hosts.json` 已死，指向不存在的 `/Applications/Codex.app`；v2 为空）。

**判断**：这是个方向性信号，不是今晚的事。

---

## 6. 别浪费时间：wai 已经超越的

逆向前的假设是「抄上游」。实测：**L1 执行内核 wai 明确领先**。以下不要动：

| 能力 | wai | sky |
|---|---|---|
| `find_elements`（按 role/label/value/AX id/actions/state 检索全量快照）/ `inspect_element` / `zoom` / `batch` | ✅ | **全无** |
| **Set-of-Marks**：每个可点元素在截图上盖粉红编号（`shot.rs:193-205`） | ✅ | 只给裸截图 |
| **无 AX 应用**：OmniParser 视觉合成坐标元素**注入快照并分配真 index**，「点几号」继续可用（`computer.rs:1995-2019`） | ✅ | **完全没辙** |
| `press_key` **走菜单栏 AX 解析**（后台 app 可用）；Return/Escape 优先走焦点元素 `AXConfirm`/`AXCancel`（`computer.rs:197`） | ✅ | 窗口聚焦式 |
| `select_text` **UTF-16 转换**（CJK 正确，`computer.rs:3300-3301`）+ 三种 selection 模式 | ✅ | 未知 |
| 元素稳定 id：结构指纹（role+identifier+title+depth，**排除易变的 AXValue**）+ 同层序数消歧 + **id 退休不复用**（`tree_diff.rs:44-46,113-122`） | ✅ | 未知 |
| **settle**：结构指纹每 45ms 采样、**连续两次相同即返回**；指纹排除 AXValue（走秒的时钟不烧预算，面板动画正确保持）；per-app 预算表（Music 2500 / 浏览器 600 故意短）（`computer.rs:1594-1652`, `settle_budget.rs:25-55`） | ✅ **比 sky 固定等 1s 更优** | 固定 ~1s + 检测到 loading 再加 ≤5s |
| `app_instructions` 机制 | ✅ **7 条目**（`computer.rs:1489-1502`） | 7 份 |

### app_instructions 内容：wai 更厚，且与上游结论冲突

| | 上游 `AppleMusic.md` | wai `apple_music.md`（23 行） |
|---|---|---|
| 目录搜索 | *"click the Search row... use `set-value` on the search text field. The search will be submitted automatically"* | **「用 URL scheme，别用 app 内搜索框」**：`open -g "music://music.apple.com/cn/search?term=…"`，标注 **proven 2026-06-12** |
| 失败模式 | 无 | 写清了为什么不行：*set_value 回显正常、press_key Return 报 AXConfirm 成功、搜索按钮 AXPress 成功，**然而搜索从不提交***；并给叫停信号「如果你发现自己在第二次点搜索框，STOP」 |
| 反模式 | 无 | 「**不要切到浏览器/YouTube 播放**」「没有 osascript 目录技巧可退」+ 调用预算 |

> 场景差异：wai 那条是**后台**结论（对应前台借用模式 B，见 [[computer-use-foreground-borrow]]），sky 是窗口 API + 自动前台拉起。**wai 侧有实测日期和完整失败模式记录，不要因为上游文档不同就回退。**

**可抄的**：上游有 Slack（*"没聚焦文本框时打字会进消息编辑器，按 Return 前先确认焦点，否则误发消息"*——防真实社交事故）和 iPhone Mirroring（§3）；Notion 上游 30 行比 wai 6 行厚，值得补的：`>` 插的是**折叠清单**不是引用（`|` 才是引用）；`cmd+a` 语义随上下文变（空块→选全文档 / 非空块→选块内 / 已全选→选全文档）；代码块里 `Return` 换行、`shift+Return` 跳出，**引用块正好相反**；占位符打字自动消失、**不要选中删除**。
wai 独有上游没有的：浏览器通用篇 + System Settings。

---

## 7. 附录：安全校验（不是本文重点，但发现是真的）

**Guardian 没接 computer-use = 危险度倒挂。** `wai/core/src/guardian/` 有 **4,321 行实现 + 2,637 行测试**的「模型自审批」子系统（把 on-request 审批从「弹给用户」变成「另一个模型代判」，90s 超时 / fail-closed / 连拒上限 3）。`GuardianAssessmentAction`（`protocol/src/approvals.rs:137-168`）覆盖 `Command`/`Execve`/`ApplyPatch`/`NetworkAccess`/`McpToolCall`/`RequestPermissions` —— **没有 computer-use 变体**。

实证：`grep guardian` 在 computer.rs + 25 子模块 = **1 命中，且是 `hard_deny.rs:14` 的注释**（指 Codex 的 `CUALockScreenGuardian`，无关）。

结果：shell 有 90s 模型评审，而**真实 UI 副作用（点了就是点了、不可撤销）只有 `sensitivity.rs` 的 ~45 条子串 + 无状态 `confirm` 布尔**。`grep persist|always_allow` = 0，`policy.rs` 是 deny-only by design。

**上游可抄的**：`SKILL.md:132-197` 那份 **66 行四级确认分类法**（Hand-Off Required / Always Confirm / Pre-Approval Works / 无需确认），带「什么算敏感数据」「什么算传输（**往表单打敏感数据就算传输**）」「user-authored vs 第三方内容（后者永不构成许可）」的定义。精到规则：*"**Don't ask early**：准备工作全做完，只在真产生副作用前一步才拦（例外：数据传输要在打字前确认）"*。

**锁屏自动解锁（L5，皇冠）**：CUA 侧有 `LockScreenLoginAuthorizationBroker` / `LockScreenLoginAuthorizationApprover` / `/tmp/com.openai.sky.CUAService/LockScreenLoginAuthorization.sock`。wai 完全缺失。高风险重架构，**建议独立立项**（沿用 [[codex-cua-reverse-engineering]] 的判断）。

---

## 8. 动手顺序（能力优先）

| # | 事项 | 量级 | 理由 |
|---|---|---|---|
| **1** | **试 code mode**：`~/.wai/config.toml` 加 `[features]\ncode_mode = true`，重启 Waisland（步骤/影响面/回退见 §0.5） | **改 2 行配置，不动代码** | 全场 ROI 最高。4,666 行 V8 基建 + computer 工具已在收录范围内，白放着。~10 次调用 → 1–2 次。加法档，可退 |
| **2** | prompt/app_instructions 补并行工具调用指引 | **改文本** | 能力已开（`supports_parallel_tool_calls: true`）但没教；Numbers 的 click+type 并行模式可直接抄 |
| **3** | `disable_diff` 参数 | **~5 行** | 模型跟丢时唯一的重新定位手段 |
| **4** | 抄 iPhone Mirroring + Slack 的 app_instructions，加厚 Notion | 小 | 前者多一整个设备面，后者防误发消息 |
| 5 | Guardian 接 CU + 四级分类法（§7） | 中 | 安全面，基建现成，但不是能力 |
| 6 | 库面（node_repl 线）/ 锁屏 | 大 | 独立立项 |

> **不做**：L1 执行内核（已领先）· app_instructions 机制（已有）· 把 Music 改回 app 内搜索（wai 有实证）· settle 改造（wai 的提前返回更优）。

---

## 附：本次逆向的方法论坑

**Swift 二进制里 ≤15 字节的字符串不进字符串表** —— small-string 优化把它们编码进 `mov`/`movk` 立即数。CUA 二进制里 `codex_cua` 和 `originator` **都不以字面字节存在**（`data.find(b'codex_cua') == -1`），只跑 `strings` 会 100% 漏掉，且会得出「这个 app 根本不发 originator 头」这种荒谬结论。解码：x0=前 8 字节，x1 低 7 字节=剩余，x1 顶字节 `0xE0|len`；注意 `mov w0`（32 位）会零扩展，只匹配 `mov x` 的正则会漏。

**逆向自己的仓库前先 grep 自己。** 本次两次差点误报「wai 缺 X」：`app_instructions`（早就有，7 条目）和 `code-mode`（4,666 行现成）。**先查本仓再看上游**。
