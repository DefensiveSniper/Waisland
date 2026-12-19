# Agent Note: 工单制的私人 bot 集群

Status: implemented

## Problem

一个只做路由的主会话用起来不省心:它没有 shell、改文件、操作屏幕的工具,再小的事也要交给执行会话;
交出去的事又靠主会话转述、等通知、问进度,追问要绕回主会话再转一遍。执行会话的状态跟着进程走
(在跑、空闲、休眠、已关),看不出「这件事现在在等谁」;一轮的结果只是最后一条回复的前 1500 字,
主会话得自己猜它是做完了、卡住了还是在等人。应用重启时正在跑的一轮记成中止,要有人想起来再发一遍。

执行侧参照 DeepSeek Harness 团队的 dsh-superagent 原型(来源、评估、工单、派工、汇报,核心原则是
「尽量少占用人的注意力」)做成工单制。

## Decision

一句话:**主会话带完整工具,小事自己做;值得交出去的事开一张工单,每张工单配一个 bot。**
工单是持久的工作单元,bot 是执行它的独立会话。工单的状态只回答一个问题:它在等谁。

```
你 ──> 主会话(完整工具) ──ticket_open──> 工单 ×N ── 每张一个 bot(独立线程、独立目录)
 ^          ^                              │
 │          └── 结构化汇报、交还、检查提醒 ──┤
 └── 直接在工单里说话(追问直达 bot) ───────┘
```

### 概念

| 概念 | 定义 | 规则 |
|---|---|---|
| 工单 | 一件交出去的事 | 只由主会话 `ticket_open` 创建。状态自己定义,独立于 bot 的线程驻留状态。open → ended,有人再对它说话就回到 open |
| bot | 执行一张工单的会话 | [共享守护进程](2026-12-08-shared-app-server-daemon.md)中的一条根线程,一张工单一个;1 小时没被唤醒就休眠,休眠对模型与界面不可见 |
| 汇报 | bot 用 `ticket_report` 写下的状态 | `progress` 进展、`waiting` 等后续、`ready` 做完、`blocked` 受阻、`failed` 失败、`dropped` 无需处理 |
| 阶段 | 工单此刻在等谁 | 由汇报、卡片、轮次推出,见下表;不落盘 |
| 输入 | 发给工单的消息 | 空闲时开启后续回合，运行期间只向当前轮插话 |
| 交还 | bot 用 `ticket_handback` 把超出本工单的请求还给主会话 | 每条请求交还一次,工单本身照常继续 |

没有搬过来的:策略版本、名单、准入表、授权复核。它们解决的是多人团队里「谁可以让它干活」,这里只有你一个人。
来源、触发、评估沿用现有入口:你的话、定时任务的结果、观察信号、知识库通知都进主会话,由主会话决定自己做、开工单还是不理。

### 阶段

自上而下,第一条命中的生效:

| 阶段 | 条件 | 界面文案 |
|---|---|---|
| `ended` | 工单已结束 | 已完成、无需处理、已停止 |
| `needs_you/answer` | bot 身上挂着审批卡或提问卡 | 等你回答 |
| `needs_you/blocked`、`needs_you/failed` | 最新汇报是 `blocked` 或 `failed`,之后你没对它说过话 | 受阻、失败 |
| `working` | 一轮在跑 | 进行中 |
| `working/queued` | 首轮尚未启动 | 排队中 |
| `idle` | 其余 | 等后续 |

### 结束与续做

- `ready` 结束工单,结果记为已完成;`dropped` 结束工单,结果记为无需处理。
- 一轮结束却没有汇报:岛替它记一条 `waiting`,摘要取最后一条回复;一轮出错记 `failed`。
- 主会话 `ticket_end` 或你在界面上结束工单:中止在跑的一轮,结果记为已停止(或由主会话标为已完成)。
- 已结束的工单保留线程与目录。你在工单里再说一句,或主会话 `ticket_send`,它就接上原来的上下文继续,不用新开。

### 追问直达

你点开一张工单直接说话,消息进这张工单的 bot,不经主会话转述。这一轮结束时主会话收到的汇报里写明
「这一轮是用户直接在工单里说的」和你说的那句话,主会话只需知情,不再转发。
`blocked` 或 `failed` 的工单收到你的话就离开 `needs_you`。

### 目录

`ticket_open` 传了 `cwd`(项目、要整理的文件夹)就在那里干活;不传就给它一个自己的空目录
`~/.wai/tickets/work/<工单 id>`,适合调研、写报告这类产出新文件的事。权限档沿用开单时主会话的档位。

### 重启恢复

工单登记表 `~/.wai/tickets/tickets.json`(`BotCluster`)。应用启动后的第一个分钟节拍,上一轮在一天之内被退出打断、且没结束的工单
自动起新的一轮,开头是一段恢复说明:先看目录里已经做了什么、哪些对外动作已经做过,再接着做,不要重复对外动作;
恢复任务由工单 ID 互斥，在内核确认回合开始后移除恢复标记。打断前已经汇报 `ready` 或 `dropped` 的工单直接记为结束,不再恢复。
旧登记表 `~/.wai/workers/workers.json` 在第一次读入时转成工单并删除。

### 主会话的工具面

主会话与侧聊一样带完整内核工具(shell、`apply_patch`、`computer`、code mode、子智能体、外部连接器、岛内 MCP 全量),
另加工单工具组。每轮照常带执行环境。

| 工具 | 参数(加粗必填) | 返回 |
|---|---|---|
| `ticket_open` | **title**、**task**、cwd、model、effort | ticket、directory、stage;同目录同标题且不在跑的工单直接续做,返回 `claimed: true` |
| `ticket_send` | **ticket**、message、mode(`follow_up` 缺省、`steer` 插话、`progress` 问进度) | disposition(`started`、`resumed`、`steered`)、stage |
| `ticket_read` | **ticket**、from、limit | 条目列表、汇报历史、next、has_more |
| `ticket_list` | ticket、include_ended | 每张工单的标题、阶段、最新汇报、是否正被你看着、未读条数 |
| `ticket_end` | **ticket**、outcome(`stopped` 缺省、`completed`) | stage、结束结果 |

没有等待工具:汇报自己送到主会话,主会话不轮询。

### bot 的工具面

与侧聊相同的完整工具,另加两个:

| 工具 | 参数 | 作用 |
|---|---|---|
| `ticket_report` | **state**、**summary** | 写一条汇报;`ready` 与 `dropped` 结束工单 |
| `ticket_handback` | **request**、**reason** | 把超出本工单的请求交还主会话 |

需要你拍板的事仍用 `request_user_input`:卡片挂到你正看着的会话上,同时出现在首页「需要你」。

内核按组开关:`features.island_tickets`(主会话)、`features.island_bot`(bot)。两组都只有定义与审批档,
执行经 `island/tool/call` 交给岛;岛按调用方校验,工单工具只认主会话,`ticket_report` 与 `ticket_handback` 只认 bot 自己的工单。
工单调用方通过线程配置 `island_lane` 区分主会话与 bot。

### 岛内工具在内核里的约定

岛内工具分组写成内核原生工具(`core/src/tools/handlers/island_*`,定义在 `app-desktop/tools/runtime/island_specs/*.json`),每组一个 `Feature`,
桌面桥按线程配置启用工具。下表列出与工单分工有关的工具组，完整定义见[工具面](../../../../docs/Architecture/tool-surface.html)。

| 开关 | 工具 | 主会话 | 侧聊 | bot |
|---|---|---|---|---|
| `features.island_memory` | `remember`、`recall`、`memory_history`、`wiki_status`、`wiki_withdraw` | 开 | 开 | 开 |
| `features.island_skills` | `teach_mode`、`save_skill`、`note_skill_run`、`skill_revise` | 开 | 开 | 开 |
| `features.island_jobs` | `jobs_*` 5 个 | 开 | 开 | 关 |
| `features.island_sidechats` | `list_sidechats`、`read_sidechat`、`read_session_reference` | 开 | 仅前两项 | 关 |
| `features.island_session_memory` | `session_memory_*` 3 个 | 关 | 开 | 开 |
| `features.island_tickets` | `ticket_open`、`ticket_send`、`ticket_read`、`ticket_list`、`ticket_end` | 开 | 关 | 关 |
| `features.island_bot` | `ticket_report`、`ticket_handback` | 关 | 关 | 开 |

- 文件与脚本类(记忆、技能、定时任务增删改查、会话记忆)由内核直接读写岛的文件、调岛的脚本;
  岛拉起内核时经环境变量传 `WAI_ISLAND_TOOLS_DIR`、`WAI_EVOLVE_PORT`。
- 状态在岛内存里的(侧聊查阅、`jobs_run`、工单两组)在内核里只有定义与审批档,执行经 app-server 的
  服务端→客户端请求 `island/tool/call` 交给岛,这一轮被中止时请求随之作废。
- 这些工具执行时发 `mcpToolCall` 条目(server 记为 `waisland`),审批走 MCP 审批路径,每个工具在定义处标档
  (只读、写入不破坏、破坏性);岛上的步骤行、审批卡、历史回放与外部 MCP 工具同一套。
- 岛内 MCP 留给 `ax_wake_*`、知识库三件套、日历提醒与科研通,每个会话的地址都出全量;`/mcp/wiki` 给外部智能体。

### 只读轮

观察信号投给主会话的那一轮是只读轮(`turn/start.readOnlyTools`)。主会话带完整工具后,内核在只读轮里
不挂 shell、`apply_patch`、`computer` 与子智能体工具,没有只读注解的岛内工具与 MCP 工具照旧被回绝。

### 送到主会话的通知

通知轮正文不上屏。主会话通过 `tell_user` 转告值得用户关注的结果。

| 通知 | 何时 | 内容 |
|---|---|---|
| `<ticket_report>` | 一轮结束 | 工单、这一轮最后一条非进展汇报的状态、用时、摘要前 1500 字;`progress` 只记在工单上不投;被你中止的一轮状态记 `aborted` |
| `<ticket_handback>` | bot 交还了一条请求 | 请求原文与理由,主会话决定自己做、另开工单还是不理 |
| `<ticket_check>` | 一轮 10 分钟没动静,或每跑满 30 分钟 | 最近三步;主会话决定问进度、纠偏、结束还是继续等 |
| `<ticket_progress>` | bot 回答了问进度 | 回答原文 |

主会话 `ticket_end` 叫停的那一轮不再回投通知。

### 界面

- 侧边栏主会话下面列未结束的工单,每行是标题和阶段文案;点开就是这张工单的会话,直接说话。
- 输入框上方的任务卡、首页画布、首页「需要你」与「刚完成」的数据源都是工单登记表;`needs_you` 阶段的工单进「需要你」。
- 审批卡与提问卡的卡头写「来自工单「标题」」。

## Alternatives considered

- **主会话保持纯路由,只把执行侧做扎实。** 理由:主会话永远不会被一件长活占住,参照的原型就是这样。
  不用:一句话能办完的事也要开单、等汇报,是日常使用里最常见的打断;主会话带上工具后长活照样可以开单。
- **固定几个常驻 bot,按职责分活。** 理由:每个 bot 能积累自己的记忆和习惯。不用:要先替用户决定分几类、
  每类配什么工具,一件事跨两类时又要协调;一事一 bot 没有这个分类问题,上下文也只属于这一件事。
- **保留「关闭」这个进程动作,让主会话决定何时收进程。** 理由:主会话最清楚事情是否还有后续。
  不用:进程是否活着不是工单的事实,1 小时休眠已经回收内存;主会话只需要说「这件事结束了」。
- **bot 没写汇报时按最后一条回复猜状态。** 理由:省一次工具调用。不用:从自由文本猜「做完了」还是「在等人」
  正是现在主会话汇报不准的原因;没汇报就如实记成 `waiting`。

## Consequences

- Swift 单测(`TicketTests`):阶段判定表;汇报 `ready` 在一轮收尾时结束工单、再说话重新打开;没写汇报的一轮代记 `waiting`;
  插话失败向调用方报错;被打断的一轮进恢复名单;旧登记表迁移;各角色的岛内工具组。
- 内核单测:工单与汇报两组工具各随自己的开关出现;每个工具都标了审批档;只读轮没有执行类工具。
- 冒烟脚本 `tools/ticket-smoke.py`:开单、插话、读记录、汇报结束、结束后再发(续做)、主会话结束工单。
- 岛内手测:主会话直接跑一条命令;同时开两张工单并行;点开一张工单追问,回主会话确认它知情;
  让 bot 撞一个审批,确认卡出现在正看着的会话与「需要你」;一轮在跑时退出应用再打开,确认工单自动接着做。
