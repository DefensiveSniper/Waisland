# Agent Note: 主会话 + 侧聊:把并行多会话改成一个私人智能体

Status: implemented

## Problem

Waisland 现在是「N 个对等会话并行」:每个会话一个 `wai-app-server` 子进程、一条线程、一份
transcript,会话之间没有任何关系。新建会话等于换一个陌生人说话;后台会话闲置 15 分钟
就整个掐断;没有人发言时内核永远沉默;唯一的后台工作(evolve 固结、知识库合并回合)
不面向用户,也不向任何会话汇报。

Muse、dots、Grok Bot、OpenClaw 这一代「私人智能体」的共同形态是另一种东西:

- **一条持久的主线**:用户和它的关系就是一段不结束的对话,偏好、跨项目的上下文都住在这里。
- **按话题分出去的侧线**:大项目不把中间细节塞进主线,但共享同一份记忆。
- **后台工作把结果带回主线**:子智能体、定时任务在别处跑,完成后以摘要形式出现在主线,
  需要裁决时才打断人。
- **主动性可调**:它会先开口,但只在值得的时候;用户能把主动性关掉或调高。

现有多会话骨架(每会话一个 bridge 子进程、会话条、未读点、通知跳转、空闲回收)是可复用
的地基,但它把「主线 / 侧线 / 后台」三种东西当成同一种对等会话,缺的是**关系与归宿**。

约束:以当前内核为基准,不对外发行,功能优先于安全加固;内核里上游遗留的休眠半边顺手
收窄。全程无排期时长,只分阶段。

## 竞品机制对照

只摘和本提案直接相关的机制,来源见文末「参考」。

| 机制 | Muse(Meta) | dots(OpenAI) | Grok Bot(xAI) | OpenClaw(开源) | 本提案借什么 |
|---|---|---|---|---|---|
| 主线 | 一条长对话,不是一问一答;Muse 可连发多条、可被打断 | 一个「primary dot」,可命名定制 | 像同事一样发消息,桌面/手机续聊 | `agent:<id>:main`,所有 DM 汇入,心跳唤醒它、后台向它汇报 | **固定线程 id 的主会话**,永不回收,所有主动消息的归宿 |
| 侧线 | side chat:按话题分出,共享记忆,不隔离连接的账号 | specialist dots(多 dot 协作,后续开放) | 多 bot 共享 thread、群聊里互相派活 | 群/房间会话默认 per-group,主线「看着」它们但不吸收 transcript | **侧聊 = 用户发起的独立线程**,共享 `~/.wai` 记忆,主会话用 `list_sidechats` / `read_sidechat` 按需读侧聊原文 |
| 后台 | 关掉 app 也继续;完成后**自己判断值不值得浮出** | always-on;定时扫描按请求里的节奏跑 | 每个 bot 一台云电脑;停滞时会追问 | 子智能体 `subagent:<uuid>`,结果 announce 回请求者;通知按会话合并,不是一条一唤醒 | **子智能体 + 定时任务都汇报进主会话**,`NO_REPLY` 约定静默 |
| 定时 | 「计划稍后检查」要落成真任务 | 任务进 ChatGPT 任务调度器,**可看它给自己写的 prompt、可编辑** | 例程(routine)可排期 | **心跳已退役,改成 job**:schedule + prompt + scratch + session + delivery | job 作为唯一定时原语,设置页可见可编辑 |
| 主动性 | 三档可调;只在「有意义的新东西或需要你」时通知 | 主动标记重要邮件/航班延误 | 学会何时该问、何时自己做 | activeHours、`idleOnly`、`no_change` 抑制 | **主动性档位 + 静默时段 + 抑制约定** |
| 记忆 | 记忆文件可读可改 | 坐在所有 chat/project 之上 | 记住写作风格与边界处理 | `MEMORY.md` + 每日笔记,压缩前先 flush | 复用内核 memories 写管线与 evolve 画像,无新存储 |
| 审批 | 只在难撤销的动作前问;审批卡是确定性控件 | 可草拟不发送 | 完成或需审批时才回到用户 | exec approvals 三档 | 复用现有四种审批卡;后台工作的审批**转到主会话弹卡** |
| 教学 | — | — | **看你做一遍→存成例程,纠正会被吸收** | skills(`SKILL.md`) | 已有 `/teach` + 技能用过之后的会话内修订,叠加「定时跑一条技能」即例程 |
| 目标 | Goals tab:长期工作与计划 | 围绕用户设的 goal 持续推进 | — | — | 内核 `ext/goal` 已有 create/update/get_goal 与 `thread/goal/*`,岛补一个面 |

两条和直觉相反、值得单独记住的事实:

1. **OpenClaw 自己已经把「心跳文件」退役**,统一成带 schedule/prompt/scratch/delivery 的 job。
   本提案不做 `HEARTBEAT.md` 轮询,直接做 job。
2. Muse 的 side chat 和 OpenClaw 的 sub-agent 都叫「side」,但前者是**用户对着说话的对话**,
   后者是**模型派出去的工人**。两者在本提案里是两类对象,不混用。

## Decision

### 0. 一句话

岛(mockup 方案 A「会话条常驻」)只剩**一条主会话**(持久、不可回收、所有主动消息的归宿)+ **若干侧聊**(用户按话题分出的
独立线程,共享记忆,可休眠)+ **后台工作**(主会话派出的子智能体和定时 job,不占会话条,
结果汇报进主会话)。进程拓扑沿用「每条用户可见线程一个 bridge 子进程」,只有主会话进程
额外宿主子智能体与 job 轮。

### 1. 三类对象

| | 主会话 | 侧聊 | 后台工作(子智能体 / job) |
|---|---|---|---|
| 谁创建 | 首次启动自动建一次,此后永远 resume | 用户(`/side`、会话条「+」、主会话里拖出) | 主会话的模型(spawn_agent)/ 调度器(到点) |
| 可见性 | 永远在会话条最左固定位 | 会话条 chip | **不占 chip**;在主会话 transcript 里以折叠条呈现 |
| 线程 | 固定 thread id,持久化在设置 | 各自 thread,`thread/list` 可枚举 | 子智能体:主会话进程内的子线程;job:对主会话线程发 `turn/start` |
| 进程 | 一个长寿 `wai-app-server` | 各自子进程(现有 bridge 不变) | 子智能体住在主会话进程;job 不另起进程 |
| 生命周期 | 不回收、不关闭;只有设置页「重置主会话」 | 空闲回收 → **休眠**(进程掐断、chip 变灰留在条上),点即 resume;关闭即离开会话条,rollout 留在盘上 | 子智能体终态即关;job 按 schedule 反复 |
| 记忆 | 开 | 开(与主会话共用 `~/.wai` 的 memories / evolve 画像) | 子智能体继承;job 在主会话线程内,天然共用 |
| 汇报去向 | — | 不主动汇报;主会话按需用 `read_sidechat` 读原文 | 终态回执 / job 产出进主会话 |
| 审批 | 主会话弹卡 | 本侧聊弹卡 | **转主会话弹卡**(卡上标来源) |
| 上下文 | 内核 inline auto-compact 原地压缩,永不重开 | 同 | 子智能体独立上下文;job 轮在主会话上下文里 |

### 2. 进程拓扑

```
Waisland.app
 ├─ 主会话 ── AppServerBridge ── wai-app-server(pid M,长寿)
 │                                 ├─ 主线程(固定 id)
 │                                 ├─ 子智能体线程 ×k(multi_agent_v2 自动回执进主线程 mailbox)
 │                                 └─ job 轮(岛调度器到点 turn/start)
 ├─ 侧聊 A ── AppServerBridge ── wai-app-server(pid A)   ← 休眠时进程不在,chip 留着
 └─ 侧聊 B ── AppServerBridge ── wai-app-server(pid B)
```

为什么不是「全部线程进一个进程」:内核的 mailbox / `AgentControl` 只在**子智能体→父**这条路上
被需要,而子智能体本来就必须和主线程同进程(共享 `SessionId`)。主会话读侧聊走岛内工具
(岛直接读侧聊的 transcript),不需要内核 mailbox,所以侧聊保持独立进程、bridge 零改动。2026-07-24 选每会话一进程的
理由(故障隔离)在新结构下仍然成立:一个侧聊进程崩掉不带走主会话。

**MCP per-session 的代价(坑 X)必须有名字**:内核的 MCP 连接是每会话一套,本机配置里有
`uvx workspace-mcp`、`npx oracle` 这类重进程,N 条线程 = N 套。缓解分两层:

- 已生效:侧聊数量上限沿用 `maxParallelSessions`(主会话不计入);休眠即掐进程。侧聊与主会话一样起
  `~/.wai/config.toml` 里的全部 MCP 服务器(2026-10-25 用户裁定:侧聊里看不到外部工具比多占内存更糟,
  原先「侧聊不起重 MCP」的开关已删)。
- 后续候选:内核侧让同进程线程共享 `McpConnectionManager`,子智能体不再各起一套。

### 3. 主会话

- **固定 id**:`SettingsStore` 新键 `island.mainThreadID`。启动时 `beginResume(id)`(3–4ms,UI 不等);
  id 不存在或 rollout 丢失才 `thread/start` 并写回。
- **免回收**:`reapIdleSessions` / `makeSession` 的驱逐循环跳过 `role == .main`;`closeSession`
  对主会话是 no-op;`shutdownAllSessions` 仍关它的进程(退出 app)。
- **`/new` 的语义变了**:在主会话上 `/new` = 新建一个侧聊并切过去,主线永不清空。要「重开主线」
  走设置 ▸ 会话 ▸「重置主会话」:清掉固定 id,下一轮 `thread/start` 新 id 写回设置;旧线程原样留在
  `~/.wai/sessions`,会话列表可恢复,记忆管线照常处理。
- **接什么**:用户输入;子智能体回执(`multi_agent_v2`);job 产出;后台工作的
  审批卡。岛投递的通知与任务轮只进模型上下文,不落用户气泡,会话里只出现模型的回复(2026-10-26 起,
  此前是带来源标签的灰气泡)。
- **身份口径**:`wai/models-manager/prompt.md` 补一节「你有一条主会话、若干侧聊、后台工作」,说明
  job 轮必须以 `NO_REPLY` 收尾表示无事,`send_message`/`followup_task` 的用法,以及侧聊里不替
  主会话做决定。

### 4. 侧聊

- `ChatSession` 新增 `role: SessionRole`(`.main` / `.side`),默认路径仍是 `makeSession`,只多
  一个角色标记和 chip 排序(主会话固定第 0 位,`⌘1` 永远是它,侧聊从 `⌘2` 起)。
- **创建**:`/side <话题>`(SlashCommand 新 native 动作)、会话条末尾「+」、以及主会话里对一条
  消息「分到侧聊」(把该消息作为侧聊首条输入,`thread/fork` 不用——fork 会复制整份主线 rollout,
  与「不污染」目标相反)。
- **休眠而非消失**:空闲回收仍掐进程,但 `ChatSession` 留在 `chatSessions`,`dotState` 新增 `.dormant`
  (灰、无动效);点 chip 时 `beginResume`。这是和现状唯一的行为差异:现状是回收即从条上消失。
- **主会话读侧聊**:岛内 MCP 两件套,后端 `IslandViewModel+SidechatTools.swift`。`list_sidechats` 列出
  岛上的侧聊(含休眠:线程 id、标题、状态、最近活动、消息数),`include_closed=true` 时从
  `~/.wai/sessions` 补最近关闭的岛会话(排除主会话与 `source.subagent` 的子智能体线程);
  `read_sidechat` 按线程 id(开着的也认标题)读原文,默认最近 30 条、可按 `start` 翻页,单条 6000 字、
  总 30000 字封顶,头部写明总条数与翻页参数。开着的读内存 transcript,关闭的解析 rollout。
  两者都是只读注解,不弹审批卡。侧聊没有归档操作,也不向主会话投摘要。
- **共享记忆与侧聊会话记忆**:两条车道共享并维护同一份画像(带来源、时间与改动链,变化按增量同步给每个会话),
  侧聊另有只属于自己的会话记忆,聊完由同一个助手在对话间隙整理。见
  [共享记忆的增量同步与侧聊会话记忆](2026-10-26-shared-memory-sync-and-sidechat-memory.md)。

### 5. 后台工作

#### 5.1 子智能体

- 打开 `features.multi_agent_v2`(当前 `multi_agent` 开、`multi_agent_v2` 关)。V2 的差别是子线程
  一进终态**自动**给父 mailbox 发回执,父空闲则被叫醒起一轮;V1 要父主动 `wait_agent`。
  工具面(`spawn_agent` / `wait_agent` / `send_message` / `followup_task` / `list_agents` /
  `close_agent`)已在内核。
- 岛侧:主会话的 bridge 现在只认一条 `threadID`;子线程事件(同一 stdio、不同 `thread_id`)
  收进一个 `backgroundWork: [BackgroundWorkItem]`(id、标题、状态、最后一条进度),在主会话
  transcript 里以**折叠条**呈现(「⚙ 2 项后台工作」,展开看列表,可停止)。不渲染子线程正文。
- **审批**:子线程的审批请求带自己的 `thread_id`,岛把它们当主会话的待审批卡弹出,卡上加
  「来自后台工作:<标题>」。kernel-session §9.1 只写了 `codex_delegate` 路径会把审批路由回父;`AgentControl` 派生的线程
  是否也路由未实测,岛侧按 `threadId` 自行归并,两种情况都能弹卡。

#### 5.2 定时任务(job)

到点的跑法已由 [定时任务各自开会话跑](2026-11-17-jobs-run-in-their-own-session.md) 取代:每次运行开新会话,结果按需交给主会话。下面的调度、落盘与工具仍然有效。

内核**没有调度器**:`agent_jobs` 是 CSV 扇出工具,`HookEvent` 只有 `AfterAgent`,扩展侧的
`try_start_turn_if_idle` 是 `pub(crate)`,只被 `ext/goal` 用。

- **v1 调度器在岛侧**:`JobScheduler`,与 `EvolveAutomationScheduler` / `WikiTickScheduler` 同形
  (AppDelegate 定时器驱动)。内核是岛的子进程,岛不在内核也不在,所以「岛侧调度」没有可用性损失。
- **job 落盘** `~/.wai/jobs/jobs.json`:`id` / `title` / `schedule`(cron 表达式或 `every: 30m`)/
  `prompt` / `scratch`(上次运行留给下次的短笔记,进 prompt)/ `active_hours` / `enabled` /
  `last_run` / `last_result`。
- **到点**:对主会话线程发 `turn/start`,输入 = `⏱ job:<title>` 前缀 + prompt + scratch;主会话在忙
  则按内核规则 steer 进当前轮(不排队、不另起),这和 OpenClaw「cron 独立 lane」不同,代价是
  job 可能插进用户正在进行的对话——用「主会话忙则延后到空闲」的岛侧守卫规避,只延后不丢。
- **抑制**:模型回复以 `NO_REPLY` 开头 → 不入 transcript、不通知、只更新 `last_result`;否则正文入
  主会话并走通知。
- **模型管理 job**:岛的 loopback MCP(`EventKitHTTPServer` 同一台 server)加 `jobs_add` /
  `jobs_list` / `jobs_update` / `jobs_remove` / `jobs_run`,主会话模型按用户一句话建任务。
  设置页展示同一份 `jobs.json`,**可看可改模型给自己写的 prompt**(dots 的做法)。
- **默认 job**:「主动检查」,`every: 30m`,prompt = 看 skysight rollup 的最近活动、EventKit 日程、
  上次 scratch,判断有没有值得说的;默认 **disabled**,由设置页「主动性」档位打开:
  关 / 低(只在需要裁决时开口)/ 高(开主动检查)。
- 内核侧调度扩展(`ext/jobs`,挂 `on_thread_idle` + `try_start_turn_if_idle`)暂不做,
  仅当岛侧实现证明不够(例如要在主会话忙时并行跑 job 轮)再做。

#### 5.3 目标与例程(复用,不新做)

- 目标:`ext/goal` 的 `create_goal` / `update_goal` / `get_goal` + `thread/goal/*` RPC + token 预算
  续航 steering 已在;岛补一个「目标」列表面(读 `thread/goal/get`),放在设置 ▸ 会话与任务。
- 例程:Grok 的「看你做一遍→例程」= 本仓库已交付的 `/teach` + 技能用过之后的会话内修订;「定时跑一条技能」
  = job 的 prompt 引用技能名。不另造「例程」对象。

### 6. 主动性与投递

| 来源 | 进主会话的形态 | 通知 |
|---|---|---|
| job 产出(非 `NO_REPLY`) | 气泡,标签 ⏱ 任务名 | `NotificationManager` 在岛折叠或 app 非活动时发;点击展开主会话 |
| 子智能体终态 | 后台条内状态翻绿 + 一条回执气泡(⚙) | 同上 |
| 后台审批 | 主会话审批卡(标来源) | 走现有 approval 通知 |
| goal 预算/完成 | 内核 `thread/goal/updated` → 气泡 | 同 job |

抑制三件套:`NO_REPLY` 约定、主动性档位、静默时段(`active_hours`,设置页一行)。折叠胶囊左翼
状态文案以主会话为准;点列 = 侧聊数 + 后台工作数。

### 7. 岛 UI(mockup:`.agents/mockups/main-session-sidechats.html`)

- **折叠胶囊**:左翼「WAI · 主会话状态」,右翼眼睛;点列第 0 粒固定为主会话。
- **展开**:标题栏下会话条,第 0 位固定 chip「主会话」(不可关闭),其后侧聊 chips(含灰色休眠),
  末尾「+」;主会话 transcript 内后台工作折叠条贴在最新一轮下方;通知与任务轮不上屏,只留模型的回复。
- **设置 ▸ 会话与任务**(由现「会话」页改):主会话(重置 / 记忆开关)、侧聊列表(切换 / 关闭)、
  任务列表(开关 / schedule / prompt 可编辑 / 上次结果)、主动性档位、静默时段。

### 8. 改动面

**内核(最小)**

| 改动 | 性质 |
|---|---|
| `features.multi_agent_v2 = true`(岛 `-c` 注入) | 配置;需验证 V2 回执→父 mailbox→父被叫醒整条链 |
| `models-manager/prompt.md` 三类对象口径 + jobs 工具 + `NO_REPLY` 约定 | 提示词;改完 rebuild |
| 子智能体审批是否路由回父(§5.1) | 验证项;若不路由,岛侧按 `thread_id` 归并即可,不改内核 |
| 同进程线程共享 MCP 连接 | 已做(子智能体继承父的 McpConnectionManager) |
| `ext/jobs` 内核调度 | 后续候选 |

**岛**

| 文件 | 改什么 |
|---|---|
| `Model/ChatSession.swift` | `role`、`.dormant` 状态、`backgroundWork` |
| `Model/IslandViewModel+Sessions.swift` | 主会话固定 id 与 resume、免回收、`/new`→侧聊、休眠而非移除 |
| `Model/IslandViewModel+Slash.swift` · `Model/SlashCommand.swift` | `/side`、`/jobs` |
| `Model/AppServerBridge.swift` | 子线程事件按 `thread_id` 分流到 `backgroundWork`;后台审批转发 |
| `Model/EventKitHTTPServer.swift` | loopback MCP 加 `jobs_*` 五个工具与 `list_sidechats` / `read_sidechat` |
| `Support/JobScheduler.swift`(新)· `Support/JobStore.swift`(新) | 调度与 `jobs.json` |
| `Support/SettingsStore.swift` | `island.mainThreadID`、主动性档位、静默时段 |
| `Views/SessionStrip.swift` | 固定首位 chip、休眠态、「+」 |
| `Views/Transcript/*` | 后台工作折叠条 |
| `Views/SessionsSettingsTab.swift` | 改「会话与任务」 |
| `Support/NotificationManager.swift` | 主动消息通知类型与跳转 |
| `App/AppDelegate.swift` | 挂 `JobScheduler` 定时器 |
| `docs/Architecture/overall.md` §10 / §13 | 落地时同步「多会话」一节与取舍表 |

### 9. 内核遗留清理

详单与判据(出货闭包 / 门控能否点亮 / 用户 config 是否点亮)在
`docs/wai-directory-pruning-inventory.md`,本节只记**本提案引起的方向变化**和当前候选,不另立清单。
`cargo tree -p wai-app-server` 实测闭包外只有 `agent-graph-store`、`evolve`、`utils/cargo-bin`、
`utils/sleep-inhibitor`、`test-binary-support`,前三者是用户原生或刻意保留;所以剩下的都是
「活 crate 的休眠半边」,只能收窄不能整删,行数按符号量,不按词搜。

| 对象 | 规模(code 行) | 判据状态 | 本提案下的方向 |
|---|---:|---|---|
| Multi-agent(`core/src/agent/` + `multi_agents*` + `agent_jobs`) | ~5,200 | 闭包内;`multi_agent` 已开 | **从删候选翻成依赖**(§5.1);只删 `agent_jobs` CSV 扇出两件(与 job 同名易混) |
| `ext/goal` | 独立 crate | 闭包内;`goals` 开关 | **翻成依赖**(§5.3) |
| Realtime 语音 | 0 | 已不存在(只剩 1 个测试夹具引用) | inventory D-2 该条目过时,待更正 |
| 代码 Review(`tasks/review.rs` + `session/review.rs` + `review_format.rs`) | ~540 + 1,200 测试 | 闭包内;岛不发 `Op::Review` | 删,抢占语义 `Replaced` 只剩 compact 一个用户 |
| Guardian(`core/src/guardian/` + `codex_delegate` + `ext/guardian`) | ~4,200 | 闭包内;`guardian_approval` 关 | 删候选;`codex_delegate` 是 review 与 guardian 共用,两者一起走 |
| `core-plugins` 插件市场 | ~21,700 | 已删(inventory §25) | 连同两个插件工具、`plugin` / `utils/plugins` 一起整删 |
| connectors / apps 链 | ~2,500 | 闭包内;`apps` 关 | 删候选 |
| `rollout-trace` | ~12,000 | 闭包内;纯 opt-in | 删候选(session-mining 不读它) |
| `network-proxy` | ~11,100 | 闭包内;仅权限档配 network 才起 | 保留,按 §2 第二层缓解时再评 |
| `login` 残留 | ~5,700 | 闭包内;`CodexAuth` 64 处、`AuthManager` 26 处 | 不能整删,api-key 路径活;只删 ChatGPT token/JWT 半边 |
| `collaboration-mode-templates` | 2 | 空壳 | 删 |
| `ToolEnvironmentMode::Multiple` 穿线 | 37 处 / 15 文件 | 恒不可达(inventory §18.5) | 删 |

执行时每刀一篇 `simplification` 笔记,与功能分期解耦,可并行。

### 10. 落地范围

已落地(岛侧,`app-desktop/Waisland`):`ChatSession.role` 与休眠态、`island.mainThreadID` 持久化与启动 resume、
主会话免回收与 `/new`→侧聊、`/side`、`NO_REPLY` 静默轮
(正文先攒着,能断定不是 NO_REPLY 才上屏,是则整轮撤掉)、bridge 的子线程事件通道与「⚙ 后台工作」汇总气泡、
后台审批 / `request_user_input` / MCP elicitation 全部转主会话弹卡(卡头带「⚙ 工作名」,排队不丢)、
`features.multi_agent_v2=true` 注入、`JobStore` / `JobScheduler` /
`runJob`、loopback MCP 的 `jobs_*` 五件套、岛内通知与任务轮不上屏(`runAgentTurn(islandNotice: true)` 只落回复气泡;
原先的 `ChatMessage.sourceTag` 来源标签已删)、胶囊第 0 粒点固定主会话、设置 ▸ 会话与任务(主会话目标设/清、活跃侧聊切换/关闭、主动性档位、
静默时段、任务列表与编辑、重置主会话)、`/goal clear`、`prompt.md` 的「Your conversations」一节。

已落地(内核,`wai/core`):同进程派生的子智能体共用父会话的 `McpConnectionManager`
(`CodexSpawnArgs.inherited_mcp_connection_manager`,`thread_manager::spawn_thread_with_source` 对
`SessionSource::SubAgent` + `parent_thread_id` 查父线程取 Arc);`SessionServices.owns_mcp_connections=false`
的会话跳过 MCP 启动、刷新与关闭。侧聊仍是独立进程,不在此列,各起一套 MCP。

内核事实:`multi_agent_v2` 的子线程终态回执只排进父 mailbox(`trigger_turn=false`),不叫醒父;岛在子线程
完成时给主会话投一条「⚙ 已完成」通知起轮,这一轮顺带消费排队的回执,主会话因此会自己回一句。

不做(有意):内核侧调度器 `ext/jobs`——内核是岛的子进程,岛不在它也不在,放内核不多一分可用性,反而要再造
一套 job 存储与投递;v1 调度器留在岛侧。内核自发的本线程轮(扩展的空闲工作)bridge 不渲染。
`AgentControl` 派生线程的审批是否经内核路由回父未实测——岛侧按 `threadId` 自行归并,两种情况都能弹卡。

恢复链与实时链同形:`SessionStore.transcript` 解析时经 `hidingIslandNotices` 去掉 `<island_job …>` / `<island_notice>`
包裹的那条用户消息,紧跟的回复是 NO_REPLY 也一并去掉;resume 与设置页会话详情共用这份结果。通知轮的回复在轮次视图里
是孤立回复,只显示「WAI」一节。
内核没有第三种发言身份,岛投递的轮只能以用户身份起,这是约定不是 bug。

主会话的上下文与记忆(2026-10-22 补):内核在占用到模型有效窗口九成时自动压缩(只留初始上下文+用户消息
+摘要,rollout 完整)。岛在占用到八成时先起一轮静默 `<island_notice kind="memory_flush">`,让模型把值得长记而
未记的写进 `remember` / `wiki_submit` 再回 NO_REPLY(`flushMemoryBeforeCompact`,判据来自 thread/tokenUsage/updated
的 `last.totalTokens` 与 `modelContextWindow`,每个压缩周期一次,占用回落到半窗再武装;开关
`island.memoryFlushBeforeCompact`)。内核 memories 写管线在每条根线程起轮时跑,但 SQL 永远排除当前线程,所以主会话
的 rollout 只会被侧聊/后台会话的起轮认领;岛早已对所有会话传 `memories.min_rollout_idle_hours=0`(记忆传感器开关,
默认开),6 小时空闲门槛本就不生效,无需再改内核。

回答中发送(2026-10-23 补):岛去掉了 send/runAgentTurn 的 isBusy 守卫,改两条车道。默认**插话**:
`turn/steer` 带当前 turn id(`AppServerBridge.steer`,内核拒绝映射成 `SteerRefusal.noActiveTurn/notSteerable`),
接受后立刻落用户气泡 + 占位回复(`registerSteer`),但流式目标**不立刻切**——内核只在下一次模型请求前吸走插话,
之前到的 item/completed 仍属上一段;吸走时内核会回显一个 `userMessage` item(初始输入也回显一个),bridge 发
`.userMessage(text)`,岛按原文认出是哪条插话(`applySteer`)再封旧气泡、把占位变成流式目标。多条插话共用一个占位
(内核并进同一次请求)。**排队**:等审批/提问、静默轮、内核拒绝时进 `queuedInputs`,输入框上方成条、点回输入框改、
✕ 撤;轮结束时 `dispatchQueuedInput` 逐条起轮,优先于通知/任务/flush;停止不自动发。轮结束或被停时还没吸走的插话
撤气泡回队首,不丢(`requeueUnappliedSteers`)。发送按钮:回答中有字=发,没字=停。内核事实:`turn.rs` 在模型回复后
查 `has_pending_input`,有就再发一次请求,所以轮尾插话也会被答;插话轮的占位在 Echo 桩下永远等不到回显,
轮结束自动转排队——离屏只验了排队车道,插话车道待真机。

顺带修的渲染层 bug:Apple CommonMark 解析器的侧翼规则把紧贴中文标点的 `**` 当普通字符
(`**「主动检查」**`、`**结论:**` 整段带星漏出);`MarkdownInline.attributed` 先把 `**…**` 配对换成私用区哨兵、
解析后补 strong 再剥哨兵,代码段内不动。

## Alternatives considered

- **全部线程进同一个内核进程(单脑)** — 最强论据:mailbox 原生打通主会话与侧聊、`thread/list`
  一处枚举、一套 state/MCP 看起来能共享。否掉的理由:MCP 连接是 per-session 的,同进程省不下
  那 N 套;一个进程崩掉等于主会话和所有侧聊同时断;bridge 要重写成按 `thread_id` 分发
  (2026-07-24 已量化过这笔改动)。主会话读侧聊由岛直接读 transcript,不值得为它搬进程。
- **侧聊做成内核子智能体(`spawn_agent`)** — 最强论据:树结构内核原生、终态自动回执、`list_agents`
  免费拿到列表。否掉的理由:子智能体的生命周期绑在主会话进程上,主会话进程一崩侧聊全掉;
  用户对着说话的对话应当有自己的 rollout、resume、权限姿态和模型姿态,这些正是现有 `ChatSession`
  已经提供的;把「用户对话」和「模型派的工人」混成一类会让审批归属与 UI 契约都变模糊。
- **保留对等多会话,只加定时任务** — 最强论据:零迁移,现有骨架一行不动。否掉的理由:主动消息
  没有归宿(投到哪个会话?),15 分钟掐断与「持久关系」直接冲突,没有主线就没有「它记得我们
  聊到哪」的体验,这是四家产品的共同底座。
- **调度器放内核(`ext/jobs` 先行)** — 最强论据:job 轮与用户轮可以在不同 lane 并行(OpenClaw 的做法),
  岛侧 steer 进当前轮的尴尬就不存在。否掉的理由:内核是岛的子进程,岛不在时内核也不在,
  可用性上没有收益;岛已有两个同形调度器可照抄;`try_start_turn_if_idle` 是 `pub(crate)`,要开
  扩展 API。暂不做。
- **`HEARTBEAT.md` 心跳轮询** — 最强论据:实现最简单,一个文件一个定时器。否掉的理由:OpenClaw
  自己已把它退役成 job;心跳没有 per-job 的 scratch、delivery、启停,设置页也无法逐条展示与编辑。
- **主会话每次启动新线程、靠记忆桥接连续性** — 最强论据:上下文永远干净,不依赖长线程压缩质量。
  否掉的理由:失去「同一段对话」的连续感,Muse 把主线定义成一条不结束的对话;内核 inline
  auto-compact 已能原地控窗,压缩前 memories 写管线会把要紧的东西落下来。
- **侧聊回收即从条上消失(现状)** — 最强论据:条上永远干净,现有行为。否掉的理由:侧聊的价值在
  「这个话题还在」,消失了用户要去 `/resume` 翻列表;休眠 chip 一眼可见、点即恢复,进程照样掐。

## Consequences

- 收益:岛有了一条不结束的主线与可休眠的侧聊;后台工作与定时任务都有归宿;主动性由用户三档控制,
  静默靠 `NO_REPLY` 约定而非额外模型调用。进程拓扑与 bridge 事件契约基本不变,改动集中在会话管理面与设置页。
- 代价:定时 job 在主会话忙时只能延后不能并行;侧聊数量上限(`maxParallelSessions`)只数活跃的,休眠 chip 会
  累积到用户关闭为止;`NO_REPLY` 约定靠模型自觉,弱模型可能每轮说废话(主动性默认「低」、内置主动检查默认关)。
- 兼容:旧 rollout 照常 `/resume` 成侧聊;首次启动没有 `island.mainThreadID` 时主会话从第一轮新建并写回。
- 验证:`swift build --product Waisland` 通过;`WAI_SELFCHECK=1` 全过(回收/关闭侧聊的高度预期已按休眠语义改);
  `WAI_SNAPSHOT_ONLY=multi-session,settings-sessions` 出图核对了固定首位 chip、休眠空心点、「会话与任务」页。
  内核链路(子智能体回执、后台审批、job 轮)未经真机对话实测,等重打包后由用户手测。
- 桌面主窗口给主会话、侧聊、工单多一个界面,语义不变,见 [桌面外壳](../../proposed/architecture/2026-11-04-desktop-shell.md)。

## 参考

- Muse:[How We Designed Muse](https://introducing.muse.ai/) · [muse-cli(第三方)](https://github.com/nikships/muse-cli) · [Complete Muse Guide](https://mavgpt.ai/resources/complete-muse-ai-guide-2026)
- dots:[TechCrunch 发布报道](https://techcrunch.com/2026/09/29/openai-launches-dots-its-bubbly-agentic-avatar/) · [Engadget](https://www.engadget.com/2272230/dots-are-openais-new-personal-agents-and-soon-youll-be-able-to-control-several-of-them/) · [MindStudio 使用指南](https://www.mindstudio.ai/blog/chatgpt-dots-how-to-use)(官方页 openai.com/index/introducing-dots 抓取被拒,未直接引用)
- Grok Bot:[VentureBeat](https://venturebeat.com/orchestration/spacexais-grok-bot-turns-agents-into-persistent-digital-coworkers-that-can-operate-your-apps-for-120-per-month) · [Interesting Engineering](https://interestingengineering.com/ai-robotics/xai-grok-bot-computer-agent)
- OpenClaw 官方文档:[Architecture](https://docs.openclaw.ai/concepts/architecture) · [Session](https://docs.openclaw.ai/concepts/session) · [The main session](https://docs.openclaw.ai/concepts/main-session) · [Subagents](https://docs.openclaw.ai/tools/subagents) · [Heartbeat(已退役→jobs)](https://docs.openclaw.ai/gateway/heartbeat) · [Command queue](https://docs.openclaw.ai/concepts/queue) · [GitHub](https://github.com/openclaw/openclaw)
- 本仓库:`docs/done/multi-session-plan.md`(2026-07-24 每会话一进程的裁决)· `docs/Architecture/kernel-session.md` §5 / §9(输入队列、子智能体、mailbox)· `docs/wai-directory-pruning-inventory.md`(裁剪判据)· [技能快速路径](../../implemented/architecture/2026-10-20-skill-fastpath-from-success-trace.md)
