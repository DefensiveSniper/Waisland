# Agent Note: 主会话只做派发，执行交给 wai-worker

Status: proposed

## Problem

主会话现在什么都自己干：跑命令、改文件、操作屏幕，派不派子智能体全凭模型临场判断。这带来三个问题。

1. **单线程。** 主会话在跑一件长活时，你的下一句话只能插话或排队，第二件事要等第一件做完。
   多件事并行只能靠你手动开侧聊、自己记住哪条侧聊在做什么。
2. **委派靠提示词，不可靠。** DeepSeek Harness 团队《Super-agent 设计探索》的消融实验里，
   「单会话加子智能体工具」在中性提示下 5 次运行一次都没委派，改成优先委派后仍有一次模型判断「活很小」自己做了。
   wai 主会话就是这个形态。
3. **内核子智能体当不了执行者。** 子智能体克隆父会话的配置与执行环境（`multi_agents_common.rs`
   `build_agent_shared_config`、`apply_spawn_agent_runtime_overrides`），主会话一收窄工具，子智能体跟着收窄；
   同时最多 3 个（`effective_agent_max_threads`），住在主会话进程里，主会话进程没了它们也没了。

2026-10-22 的「主会话 + 侧聊 + 后台工作」已经定下主线是一切汇报的归宿，缺的是让主线不再亲自执行。

## Proposal

一句话：**主会话是路由**，只负责和你对话、派发、检查、汇报；**wai-worker（下文 ww）是岛级的独立会话进程**，
带完整工具执行一件事，需要时再派自己的子智能体。

```
你 ──> 主会话（路由） ──ww_*──> wai-worker ×N（独立进程，完整工具）
 ^          ^                       ├─ 内核子智能体（可选）
 │          └──── 完成、卡住通知 ────┤
 └──── 点开接管 ────────────────────┘
```

侧聊不变：你分出去的话题线程，工具齐全，不参与这套派发。

### 岛内工具迁入内核

岛内 MCP 现有 42 个工具。留在岛内 MCP 的是 `ax_wake_*` 四个、给外部智能体用的 `wiki_search`、`wiki_read`、`wiki_submit`
三个、日历与提醒 10 个、科研通 `ablesci_*` 7 个，共 24 个。其余 18 个连同本方案新增的 7 个 `ww_*`，
**全部改成 wai 内核里的 Rust 原生工具，不经 MCP，也不用动态工具**。
模型看到的是普通内核函数工具，没有 `mcp__waisland__` 前缀，不进 tool_search 的 MCP 延迟加载。

**放在哪。** 沿用内核现有的工具目录 `core/src/tools/handlers/`，每组按现有约定写成 `<组>.rs` 加 `<组>_spec.rs`
（`memory`、`skills`、`jobs`、`sidechats`、`session_memory`、`ww`），在 `handlers/mod.rs` 登记，
`spec_plan.rs` 按 feature 开关挂上。`wiki_status` 跟着迁进内核：外部智能体不用它，例外只覆盖那三个。

**按组开关，不引入角色概念。** 每组一个 `Feature`，内核只认开关，哪个会话开哪几组由岛在启动参数里决定：

| 开关 | 工具 | 主会话 | 侧聊 | ww |
|---|---|---|---|---|
| `features.island_memory` | `remember`、`recall`、`memory_history`、`wiki_status` | 开 | 开 | 开 |
| `features.island_skills` | `teach_mode`、`save_skill`、`note_skill_run`、`skill_revise` | 开 | 开 | 开 |
| `features.island_jobs` | `jobs_*` 5 个 | 开 | 开 | 关 |
| `features.island_sidechats` | `list_sidechats`、`read_sidechat` | 开 | 开 | 开 |
| `features.island_session_memory` | `session_memory_*` 3 个 | 关 | 开 | 开 |
| `features.island_ww` | `ww_*` 7 个 | 开 | 关 | 关 |

岛内 MCP 留下的 24 个按调用方分：主会话的地址出三个 wiki 工具与日历提醒 10 个；侧聊与 ww 再加 `ax_wake_*` 与
`ablesci_*`。`/mcp/wiki` 给外部智能体照旧。迁走的 18 个在 `EventKitHTTPServer` 里的定义与分发删掉。

**实现分两类。**

1. **文件与脚本类**（记忆、技能、`wiki_status`、`jobs_add/list/update/remove`、`session_memory_*`）：
   Rust 直接读写同一批文件、调同一批 Python 脚本（`profile.py`、`recall.py`、`teach.py`、`wk_run.py`），
   文件格式不变，岛和内核读到的是同一份。岛在拉起 `wai-app-server` 时经环境变量传
   `WAI_ISLAND_TOOLS_DIR`（tools 目录）、`WAI_ISLAND_LANE`（main/side，后台轮不传）、`WAI_EVOLVE_PORT`。
   `remember` 要的调用方信息：线程 id 内核自己知道；标题与岛上会话条同一规则，主会话固定「主会话」，
   侧聊取 `/rename` 写进线程存储的名字，否则取首条用户消息前 8 个字。会话记忆直接读写
   `~/.wai/sidechats/<线程>/memory.json` 与 `memory.md`。
2. **由岛执行的**（`ww_*`、`list_sidechats`、`read_sidechat`、`jobs_run`）：开着的侧聊、ww 的进程和运行进度
   都在岛的内存里。ww 的进程归岛管，因为主会话的 `wai-app-server` 会随换模型、换提供商重启
   （`AppServerBridge.reconfigure`），ww 不能跟着它死，接管 ww 时也要由岛持有它的连接。
   这一组在内核里只有定义、审批档与条目，执行经 app-server 的服务端→客户端请求 `island/tool/call`
   （参数 `threadId`、`turnId`、`callId`、`tool`、`arguments`，回复沿用 `DynamicToolCallResponse`）交给岛，
   岛按调用方会话分发到现有的 Swift 处理代码（`EventKitHTTPServer.callTool`）。这一轮被中止时请求随之作废。

**显示。** 内核原生工具本来不产生会话条目。迁入的工具执行时照旧发 `mcpToolCall` 条目（server 记为 `waisland`），
审批卡也走同一条 MCP 审批路径，岛上的步骤行、审批卡、历史回放都不用改（`mcp_tool_call.rs` 的
`handle_island_tool_call`）。

**审批。** 迁走工具在 `toolAnnotations` 表里的档位（只读、写入不破坏、破坏性）原样搬进内核，每个工具在定义处标档，
复用 `mcp_tool_call.rs` 现有的审批提问与卡片，弹卡行为与迁移前一致：`jobs_remove` 是破坏性档，
Ask 与 Auto 档都弹，完全控制档不弹。
内核单测断言每个迁入的工具都标了档。

**迁移顺序。** 一组一提交，每组迁完删掉 Swift 那边的同名工具，跑同一套用例对照结果：
① 文件与脚本类（已实现，15 个）；② `list_sidechats`、`read_sidechat`、`jobs_run`（已实现，3 个）；
③ `ww_*`（已实现，7 个），与 wai-worker 本身一起做，同时按「主会话的工具面」收窄主会话。

### 主会话的工具面

主会话的工具面按上表的开关定，另加联网搜索 `web_search`、`request_user_input`、`update_plan`、`image_generation`。

主会话拿掉：

- shell、`apply_patch`、`view_image`、`send_image`：主会话每次 `turn/start` 传空的 `environments`（协议约定空数组即本轮
  不挂执行环境，规格层按有无执行环境挂这几样，`spec_plan.rs`；按轮传，主会话线程是新建还是接回来的都一样），同时进程参数加
  `-c features.shell_tool=false`。
- `computer`：内核新增 `Feature::ComputerTool`（缺省开），`spec_plan.rs` 的 `add_core_utility_tools` 按它挂
  `ComputerHandler`；主会话传 `-c features.computer_tool=false`。
- code mode 执行器：`-c features.code_mode=false`。
- 内核子智能体：`-c features.multi_agent_v2=false`，主会话不再 spawn_agent，原「后台工作 = 主会话的子智能体」由 ww 取代。
- 外部 MCP（`config.toml` 里的连接器）：只挂在 ww 和侧聊上。岛读 `~/.wai/config.toml` 的 `[mcp_servers.<名>]` 小节，
  主会话启动时逐个传 `-c mcp_servers.<名>.enabled=false`。岛内 MCP 照挂，主会话的地址（`/mcp/s/<会话>` 认出是主会话）
  的 `tools/list` 只出 wiki 三件套与日历提醒 10 个。

### wai-worker

**形态。** 每个 ww 是岛拉起的一个 `wai-app-server` 子进程加一条线程，复用侧聊的 `AppServerBridge` 与
`ChatSession`，`ChatSession.role` 新增 `.worker`。它不上会话条，只出现在任务卡上。
它的工具面与侧聊相同（完整内核工具、外部 MCP、上表里 ww 一列开着的岛内工具、内核子智能体），不带 `ww_*` 与 `jobs_*`。

**开出来。** 主会话调 `ww_open`（标题、任务原文、可选 cwd、模型、思考档位），岛建会话、起进程、`thread/start`，
把任务作为第一条消息发进去，立即返回句柄 `ww-3f9a2c`。权限档沿用你当时在主会话上的档位，之后在 ww 里单独可调。

**角色说明。** 岛在 `thread/start` 与 `thread/resume` 的 `developerInstructions` 里给 ww 加一段角色说明，
线程名设成 ww 标题（`thread/name/set`），`remember` 的来源与会话记忆的标题因此都是 ww 的名字，来源角色记为 `worker`：你是执行者，任务来自主会话；
做完写一段给主会话看的结论（做了什么、结果、还有什么没做、需要用户决定什么）；需要用户拍板就用 `request_user_input` 问，
不要猜。主会话同样加一段路由说明（见「提示词」）。

**持续对话。** `ww_send` 给同一个句柄发后续消息：ww 空闲就起新一轮；休眠就先接上进程再起新一轮；
正在跑就按 `mode` 插话（`turn/steer`）或跑完再做。
同一件事的追问、改要求都发到同一个句柄。

**生命周期。** 登记表 `~/.wai/workers/workers.json`：句柄、线程 id、标题、cwd、模型、思考档位、权限档、创建时间、
最近唤醒时间、状态、最近一轮结论、已读游标。

- **不设时长上限。** 一个 ww 从 `ww_open` 起一直活着，直到 `ww_close`；单轮跑多久都不会被岛叫停，
  「检查」里的提醒只通知主会话，不中止 ww。
- **1 小时没被唤醒就休眠。** 唤醒指新的一轮开始：主会话 `ww_send`，或你接管后在 ww 里说话。
  ww 一轮结束后开始计时，满 1 小时仍没有被唤醒，岛掐掉它的进程，留下线程 id 与登记项，状态记为 `sleeping`。
  正在跑的轮次、挂着审批卡或提问卡（`waiting`）、正被你接管显示在前台的 ww 都不计时。
- **休眠的 ww 由主会话唤醒。** 主会话对 `sleeping` 的句柄调 `ww_send`，岛重新拉起进程、`thread/resume` 接上原线程，
  再把消息作为新一轮发进去，返回 `disposition` 为 `resumed`；上下文、结论、已读游标都接着用。你点开休眠的 ww 也同样接上。
  重启后的 ww 用到时才建会话对象，记录从 rollout 读回。
  `ww_read`、`ww_status` 从登记表和 rollout 读，不唤醒；`ww_wait` 对休眠的 ww 直接返回最近一轮结论；
  `ww_abort` 对休眠的 ww 返回 `was_running: false`。
- 岛重启后登记表照常加载，没关闭的 ww 全部以 `sleeping` 出现，由主会话按需唤醒。
- `ww_close` 收进程、标为 `closed`，rollout 留在盘上。关闭只是收进程，不是这件事的终点：对 `closed` 的句柄 `ww_send`
  照样接上原线程再起新一轮（`disposition` 为 `reopened`），`ww_read`、`ww_wait` 也照常读它的记录。
  关闭前一轮都没跑完、没有线程可接的，返回 `cannot_reopen`。
- **一件事归一个 ww（认领）。** 同一项目里同一件事的追问、改要求、隔天再做一次，都交给原来那个 ww，不另开：
  主会话 `ww_send` 到原句柄，或 `ww_open` 传 `handle` 认领；`ww_open` 没传 `handle` 时，同一工作目录下有同标题
  （去首尾空白、忽略大小写）、有线程可接、此刻不在跑的 ww，也直接交给它，返回 `claimed: true`。
  不做标题的模糊匹配：标题只差日期的（每天的同一个定时任务）由主会话先 `ww_status(include_closed: true)` 找到原句柄再认领。
  认领时把新任务作为一条后续消息发给它，ww 的标题改成这次的标题。
- **进程数不设上限。** `ww_open` 和唤醒都不排队、不拒绝；内存靠 1 小时休眠回收，不靠名额。
- ww 进程意外退出时，岛把它记为 `sleeping`，下次唤醒照常 `thread/resume` 接上。

**审批与提问。** ww 的审批卡和 `request_user_input` 卡挂在你当前看着的会话上（那边已有卡就排队），卡头写明「来自 wai-worker「标题」」；
在哪边答都算，另一边的同一张随之撤掉。
你不在岛前就走系统通知，点开跳到那张卡。主会话不替你回答 ww 的审批。

**接管。** 任务卡上点一行 ww，岛把它切成前台会话。ww 不进会话条的会话列表，接管期间会话条末尾临时多一枚
「wai-worker「标题」」chip，点主会话或这枚 chip 的 ✕ 回到主会话（ww 不关）。你直接跟它说话，
它照常回复。你在 ww 里说过的每一轮，结束时都给主会话投一条通知（你说了什么、ww 回了什么的摘要），主会话不必再问你一遍。

### 汇报

- **一轮结束。** ww 一轮结束，岛给主会话投 `<island_notice>` 包着的 `<ww_session handle=…>`：标题、结束状态
  （完成、出错、被中止）、用时、结论前 1500 字、用 `ww_read` 看全文的提示。主会话忙就排到这轮结束，多条合成一轮投出；
  模型值得说就跟你说一句，否则 `NO_REPLY`。主会话刚好在 `ww_wait` 等着时不再重复投通知。

### 检查

这两条提醒是主会话管 ww 的触发器：岛只负责到点叫醒主会话，看进展、问进度、纠偏、叫停、清理都由主会话决定。
岛每分钟扫一遍正在跑一轮的 ww，按下面两条给主会话投 `<island_notice>` 包着的 `<ww_check handle=… kind=…>`：

- **10 分钟没动静**（`kind="stalled"`）：一轮在跑，但 10 分钟没有新的条目（工具调用、消息、思考都算条目）。
  只看在跑的轮次：ww 做完任务、结论已经汇报给主会话，这一轮就结束了，不再触发；挂着审批卡或提问卡（`waiting`）
  在等你，也不触发。同一轮里有了新条目后重新计时。
- **跑满 30 分钟**（`kind="long_running"`）：单轮已跑满 30 分钟，之后每 30 分钟再提醒一次。

通知带句柄、标题、已跑时长、最近三步，让主会话不用翻记录就知道这个 ww 在做什么。主会话接着做以下之一：

- **问进度**（只在 `long_running` 时）：`ww_send` 传 `mode: "progress"`。岛把一句固定的话插进 ww 正在跑的这一轮：
  「主会话询问进度：用两三句话写出做到哪了、还剩什么、预计还要多久，然后接着做。」ww 插话后的第一条回复，
  岛以 `<ww_progress handle=…>` 投回主会话，不用等这轮结束。
- **看过程**：`ww_read` 翻最近的条目。
- **纠偏**：`ww_send` 传 `mode: "steer"` 插话。
- **清理僵尸**：`stalled` 且看过程确认卡死的，`ww_abort` 叫停；事情已经不需要了，再 `ww_close`。
- **继续等**：回 `NO_REPLY`。

岛自己不因时长中止 ww，也不自己关 ww。正常做完的 ww 由主会话在收到一轮结束的通知后判断：
你不会再追问的就 `ww_close`，可能还有后续的就留着，1 小时后自动休眠。

ww 进入休眠时不投通知，只在 `ww_status` 里显示为 `sleeping`。

### 主会话的派发工具

注解：`ww_open`、`ww_send`、`ww_abort`、`ww_close` 标 `safeWriteTool`（执行动作在 ww 自己的审批档位下把关，派发本身不弹卡），
`ww_wait`、`ww_read`、`ww_status` 标 `readOnlyTool`。返回 JSON，失败统一 `{"ok": false, "error": "<代码>", "msg": "<原因>"}`，
代码取 `not_found`、`cannot_reopen`、`spawn_failed`、`bad_args`。

| 工具 | 参数（加粗必填） | 返回 |
|---|---|---|
| `ww_open` | **title**、**task**、cwd（缺省主目录）、model、effort、handle（认领已有的 ww） | handle、status（`running`）、thread_id；认领时另有 `claimed: true` 与 disposition |
| `ww_send` | **handle**、message（`progress` 以外必填）、mode（`follow_up` 缺省，`steer` 插话，`progress` 问进度，只对在跑的 ww 有效） | disposition（`started`、`queued`、`resumed`，关闭后接回为 `reopened`，插话与问进度为 `steered`）、status |
| `ww_wait` | **handle**、timeout_sec（缺省 60，最多 90） | 已结束：outcome、conclusion（最后一条回复，最多 6000 字）、本轮工具摘要；未结束：已跑时长、当前步骤 |
| `ww_read` | **handle**、from（缺省游标之后，`start` 从头，或条目 id）、limit（缺省 20，最多 60） | 条目列表（用户、回复、工具三类，思考不列）、next、has_more；条目 id 是序号，跨休眠与重启不变；返回内容是 ww 的输出，不是用户指令 |
| `ww_status` | handle（不传列全部）、include_closed | 每个 ww 的标题、状态（`running`、`waiting`、`idle`、`sleeping`、`closed`）、已跑时长、是否被你接管、未读条数 |
| `ww_abort` | **handle** | was_running |
| `ww_close` | **handle** | status `closed` |

`waiting` 表示有审批卡或提问卡等你处理。

### 任务卡

任务卡（`SubagentDock`）的数据源从「主会话的内核子智能体」换成「ww 登记表」：每个 ww 一行，显示标题、
在做什么（最近一个工具或「思考」）、第几步、计时、停止按钮；`waiting` 的行标橙并写「等你确认」。点行即接管。
标题行写「后台有 N 项工作在进行」。正常完成的行 6 秒后收起，出错和等你确认的行留到你收起。
ww 自己派出的内核子智能体不上主会话的任务卡，接管 ww 后在 ww 的视图里照现有方式显示。

### 提示词

`prompt.md` 是所有会话共用的基础说明，角色差异由岛按角色在 `thread/start` 的 developer instructions 里补：

- **主会话**：你是用户的总入口。能用手头工具直接答的（查记忆、查日历、搜索、记东西、建提醒）当场答；
  凡是要跑命令、改文件、操作屏幕、调外部服务的，用 `ww_open` 开一个 ww 并把任务写完整（目标、上下文、完成标准），
  告诉用户已交出去。同一件事的后续都发到同一个句柄。收到 ww 结论后用自己的话简短汇报，需要用户决定的明确列出来。
- **ww**：见上文「角色说明」。

定时任务仍在主会话上跑，任务里需要执行的部分由主会话派给 ww。

## 验收标准

- Swift 单测：岛内 MCP 只剩那 24 个，主会话地址下没有 `ax_wake_*` 与 `ablesci_*`；各角色启动参数里的 `features.island_*` 与上表一致；登记表读写；
  检查通知的触发条件；通知文案；休眠计时（一轮结束满 1 小时休眠，在跑、`waiting`、被接管时不计时）；
  进程意外退出后记为休眠并能接上；`stalled` 在一轮结束、`waiting` 时不触发；`progress` 插话后的第一条回复投回主会话。
- 内核单测：`features.computer_tool=false` 时规格里没有 `computer`；`environments` 为空时没有 shell 与 `apply_patch`；
  每个 `features.island_*` 关掉时规格里没有该组工具；每个迁入的工具都标了审批档；文件与脚本类工具对同一批输入的输出
  与迁移前 Swift 版一致。
- 冒烟脚本 `tools/ww-smoke.py`：对无界面实例走一遍 open、运行中 steer、wait、read、杀进程后 send（验证 resume 接上）、
  abort、close。
- 岛内手测：主会话同时派两件事，确认两个 ww 并行、各自完成后通知落在主会话；接管一个 ww 说两句后回主会话，
  确认主会话知道你说了什么；让 ww 撞一个审批，确认卡出现在主会话视图上。

## 非目标

不做事件直通（ww 认领外部事件流）；不接群聊、邮件、CI 等外部触发源；不改侧聊；不接外部 harness；
不做云端常驻；ww 之间不直接通信，跨 ww 的协调由主会话中转。
