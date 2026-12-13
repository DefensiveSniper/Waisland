# 通知轮不再靠 NO_REPLY 静默：正文不上屏，开口走 tell_user

Status: implemented（2026-12-02，未提交，待手测）

## Problem

### 现在怎么静默

岛自己发起的回合（下称通知轮）都走 `runAgentTurn(... islandNotice: true, quiet: true)`（`SessionCenter+Turn.swift:15`）。
输入包在 `<island_notice>` 或 `<island_job>` 里，模型要「不说话」就写 `NO_REPLY`，岛读正文决定显不显示。

- 判定（`SessionCenter.swift:350-364`）：
  - `isNoReply`：去首尾空白、转大写后**以 NO_REPLY 开头**就算静默，后面再写什么都整条藏掉。
  - `isQuietNothing`：一个字没写也算静默（f050553 加的，为 Gemini 间歇回空）。
  - 写在中间或结尾（「我先查一下。\n\nNO_REPLY」）不算，整段连同 NO_REPLY 原样上屏。
  - 加了反引号或加粗的也不算。
- 流式（`SessionCenter+Turn.swift:122-149`）：正文先攒着，只要还可能是 NO_REPLY 的前缀就不上屏；
  步骤（`.step`）不攒，车道照常长出来。
- 收尾（`SessionCenter+Turn.swift:242-266`）：判成静默就把整条回复连同步骤撤掉，不响铃、不置未读、不发系统通知；
  否则按普通轮响结束音、发系统通知、弹岛。出错时回复留下并挂报错卡，响错误音。
- 读这个字符串的还有 7 处：
  - `finishJobRun` 的「静默」摘要与 `jobReportNotice`（`SessionCenter+Jobs.swift:96`、`:130`）；
  - `RunTracker.looksQuiet` 与运行卡片的结果（`Home/RunTracker.swift:235-239`、`:261`）；
  - `botTurnDidEnd`（`SessionCenter+Tickets.swift:299`）；
  - 观察信号的 silent/spoken 结局（`SessionCenter+Signals.swift:59`）；
  - 轮换交接靠「第一行 NO_REPLY，第二行起交接」（`SessionCenter+MainRotation.swift:122-139`）；
  - 重建的 `hidingIslandNotices` 与 `recentExchanges`（`Support/SessionStore.swift:618`、`:636-652`）。
- 内核里没有任何 NO_REPLY 处理，只在提示词里出现：`wai/models-manager/prompt.md:50、70、74-76`，
  `island_specs/jobs.json` 的 `jobs_add` 说明。
- 内核已有 `thread/inject_items`（`app-server-protocol/src/protocol/common.rs:589`，落到 `codex_thread.rs:404`
  `inject_response_items` → `inject_no_new_turn`）：只把条目记进历史、不起轮。岛没用过。

### 通知轮的来源

| 来源 | 入口 | 现在要模型做什么 | 本机记录（10-22 至 12-02） |
|---|---|---|---|
| 定时任务一次运行 `<island_job>` | `SessionCenter+Jobs.swift:49`，角色说明 `:14-21` | 最后一条回复给主会话，没事回 NO_REPLY | 376 轮 |
| 任务结果 `<job_report>` | `SessionCenter+Jobs.swift:110` → `postToMain` | 转告用户或 NO_REPLY | 完成 91、没跑成 20 |
| 知识库通知 | `SessionCenter+Wiki.swift:81` 并进 `flushMainNotices` | 说一句或 NO_REPLY | 108 |
| 工单汇报、检查、交还、进度 | `SessionCenter+Tickets.swift:213、274、323、356、361` | 汇报多半要转告；检查没事回 NO_REPLY | 汇报 15、检查 1 |
| 子智能体完成或失败 | `SessionCenter+Background.swift:74、91` | 消费 mailbox 回执，说或 NO_REPLY | 3 |
| 观察信号（只读轮） | `SessionCenter+Signals.swift:57` | 说一两句或 NO_REPLY | 10 |
| 压缩前记忆 `memory_flush` | `SessionCenter+Sessions.swift:136` | 写 remember、wiki_submit，回 NO_REPLY | 9 |
| 技能修订 `skill_revise` | `SessionCenter+SkillRevision.swift:46` | 改或不改，回 NO_REPLY | 9 |
| 主会话收尾 `main_rotate` | `SessionCenter+MainRotation.swift:38` | remember，第一行 NO_REPLY 后写交接 | 19 |
| 新线程交接 `main_handoff` | `SessionCenter+MainRotation.swift:83` | 只回 NO_REPLY | 15 |
| 侧聊收尾 `sidechat_wrapup` | `SessionCenter+SidechatMemory.swift:111`，12-01（a9f5e811）起在后台 fork 分身里跑 | 说明语（`:158`）和 `prompt.md:70` 仍写「回 NO_REPLY」，但分身的回复没人读，这句不决定任何显示 | 97（12-01 前在侧聊自己的线程里跑 90 轮，之后 7 轮） |

所有轮共 3408 轮，通知轮占 820 轮。统计脚本按 `task_started` 到 `task_complete` 切轮，正文取这一轮全部 `agent_message`。

### 出错的证据

1. **先说一句再写 NO_REPLY，判不出来。** 共 21 轮，其中定时任务 19 轮（18 轮是 deepseek-v4.1-flash，1 轮 gemini-4-neon），
   另外主会话 1 轮、旧版侧聊收尾 1 轮。
   - 典型正文：「我先查看今天的剩余日程和待办事项，再检查新收到的 Gmail 邮件。\n\nNO_REPLY」。
   - 后果：91 条完成的 `<job_report>` 里有 18 条（20%）的「结果」就是这句开场白。主会话为它们白跑了 18 轮：
     15 轮回 NO_REPLY，1 轮空，2 轮对用户开了口。首页运行卡和任务表的「结果」也显示这句开场白。
   - 主会话 1 次（11-12，旧 ww 时期）把「组件库已完成。我读一下最终回执尾部……\n\nNO_REPLY」原样显示给用户。
2. **交接是嵌在正文里的格式。** `main_rotate` 19 轮，17 轮照格式写，2 轮请求没到模型。它能用，但和 NO_REPLY 是同一种「读正文约定」。
3. **有的通知轮只是为了让模型知道一件事。** `main_handoff` 15/15 静默，知识库只含「已收下」的批次 14 轮里 13 轮静默，
   这两种轮除了写 NO_REPLY 什么都不做。`memory_flush` 9/9、`skill_revise` 9/9 也全静默，但它们有真实的写入。
4. **「没跑成」的任务结果在上游故障时添乱。** 20 条 `outcome="failed"` 里，主会话那一轮有 18 轮自己也没调到模型
   （同一次故障；按这一轮有没有 `token_count` 推断）。按现在的代码，这样的轮会在主会话留报错卡并响错误音。
   到了模型的 2 轮都对用户开了口。
5. **静默轮的车道先出现再消失。** 步骤不缓冲（`SessionCenter+Turn.swift:180`），轮结束才整条撤（`:262-266`）。
   rollout 里量不出用户看到过几次，没有统计。
6. **重建与实时口径不一。** `hidingIslandNotices` 只看紧跟通知的那一条助手消息是不是 NO_REPLY；
   一个字没说但调过工具的通知轮，重建时会多出一条只有步骤的消息（实时是撤掉的）。本机记录里主会话没出现过这种情况。
7. 空回复里大多数不是模型选择沉默：定时任务的 71 轮空回复中 50 轮请求没到模型、8 轮被中止，
   模型真的零输出只有 7 轮，干了活一句不说 5 轮。错误事件不进 rollout，这部分只能按有没有 `token_count` 推断。
8. 「该说话却静默」从 rollout 里判断不出来，没有统计。
9. 失败时用户看到什么：除定时任务外，通知轮报错都把回复留下、挂报错卡、响错误音、发系统通知；
   定时任务报错不响铃，只在首页留报错卡并投 `<job_report outcome="failed">`；侧聊收尾报错什么都不显示，过一阵再试。

## 方案

- 通知轮的正文**一律不上屏**，岛不再读正文判断显示与否。
- 要对用户说话只有一条路：调用工具 `tell_user`。不调用就是静默，这是默认结果。
- 只需要模型知道、不需要它当场做事的通知不起轮，只进模型上下文。
- 本机记录里出错的写法（先说一句再写 NO_REPLY、写一半）在新做法下都不会上屏，也不会再被当成结果转给主会话。
- `main_rotate` 的交接仍取这一轮最后一段正文，但只当数据交给新线程，不决定显示。

### 1. 通知怎么分

| 类别 | 来源 | 做法 |
|---|---|---|
| 只进上下文，不起轮 | `main_handoff`；只含「已收下」的知识库批次 | 见 4 |
| 并进压缩，不再是通知轮 | `memory_flush` | 内核每次压缩主会话前先跑一次记忆整理（见 5） |
| 起轮，只干活 | `skill_revise`、`main_rotate` | 正文不上屏，说明里不提开口 |
| 不在会话里起轮 | `sidechat_wrapup`（后台 fork 分身） | 机制不动，只删掉说明语里的 NO_REPLY |
| 不通知主会话 | 定时任务没跑成 | 只在首页报错卡上提示（现有），不起轮、不进主会话上下文 |
| 起轮，可能开口 | 完成的 `<job_report>`、工单四种通知、其余知识库通知、子智能体完成或失败、观察信号 | 正文不上屏，开口用 `tell_user` |

定时任务的运行轮按「起轮，可能开口」处理：任务调 `tell_user` 才有结果；任务开着「上报」就交给主会话，关着就只记在首页（见 7）。

### 2. 内核：`tell_user`

- 新 feature `IslandNotify`，规格放 `wai/core/src/tools/handlers/island_specs/notify.json`，只有一个工具：

  ```json
  {
    "name": "tell_user",
    "approval": "read_only",
    "description": "把一段话交给用户。岛发起的后台轮（输入以带 body=\"hidden\" 的 <island_notice> 或 <island_job> 开头）里，你写的正文用户看不到；只有调用这个工具，话才会送到用户面前。值得说的一次说完，不值得打扰就不要调用，直接结束这一轮。定时任务运行中调用时，内容交给主会话，由它转告用户。普通对话里直接写回复，不用这个工具。",
    "input_schema": {
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "text": { "type": "string", "description": "给用户看的完整一段话，可以用 Markdown" }
      },
      "required": ["text"]
    }
  }
  ```

- 内核里直接返回，不转发岛：主会话、侧聊返回「已显示给用户」，定时任务返回「已记下这次的结果」（按 `Caller.lane`）。
  岛从 `mcpToolCall` item 里读参数。
- `read_only`：任何权限档都不弹审批卡；观察信号轮带 `readOnlyTools`，只读工具不被
  `mcp_tool_call.rs:1166` 拒掉，信号轮照样能开口。
- `IslandToolHandler` 为它返回 `ToolExposure::DirectModelOnly`：不进 code mode 的 `exec`，
  rollout 里总是顶层 `function_call`，重建按名字就能找到。
- 开给 main、side、job 三个车道（`AppServerBridge.islandToolFeatures`）。bot 不给，bot 开口靠 `ticket_report`。
- 工具常驻工具表，不按轮增删，提示缓存不受影响。侧聊收尾分身的工具表与侧聊一致，
  `allowed_in_wrapup`（`island_common.rs:67`）不放它，派发时拒掉。
- 普通轮里模型调了也照常显示，不在内核拦。不论哪种轮，`tell_user` 都显示成一段正文，从不出步骤行（实时与重建同一条规则）。
  普通轮的正文由内核整段改写，`tell_user` 的话在这一轮结束时接在回复末尾。

### 3. 岛：通知轮怎么显示

- `runAgentTurn` 去掉 `quiet` 参数：现有调用方 `quiet` 与 `islandNotice` 总是一起为 true，
  合成一个 `islandNotice`。`ChatSession.quietTurn` 与 `quietReleased` 换成 `noticeTurn`，随 `beginTurn` 登记。
- 通知轮的回复照常进 transcript，带 `ChatMessage.pendingNotice = true`；会话区不画带这个标记的消息。
- `token`、`replaceText`、`segmentSealed` 在通知轮里一律丢掉，不写进回复。删掉 `holding` 那套缓冲。
- 步骤照常 `upsertStep` 到这条回复上，但它不可见，所以车道不会先出现再消失。
- `AgentEvent` 加 `.tellUser(String)`：
  - `AppServerBridge` 遇到 `mcpToolCall`、server 是岛工具、tool 是 `tell_user` 的 item，不出步骤行；
    item 完成且状态不是失败时发 `.tellUser(text)`。
  - `SessionCenter` 收到后把它作为一段封板正文接进回复（多次调用之间空一行），清掉 `pendingNotice`，记 `chat.noticeSpoke = true`。
  - 回复从这一刻起可见，车道里有这一轮已经做过的步骤；之后的步骤照常长在下面。
- 这条回复在下面四种情况下变为可见（清 `pendingNotice`），之后不再撤：
  1. 调用 `tell_user`（上面）。
  2. 弹审批卡或询问卡：卡片要有上下文，回复带着已做的步骤显示出来，回执照常挂在上面。正文仍然丢掉。
  3. 报错：按现有规则挂报错卡。
  4. 本轮转成普通轮（后台命令报告注入），正文从这一刻起上屏。
- 通知轮进行中用户发消息：照现有规则排到这一轮之后（`sendWhileBusy` 对通知轮不插话），这一轮结束后照常发出。
- 后台命令的 `<exec_report>`（`2026-12-02-background-exec-wake.md`）注入了这一轮（岛收到 `.execReport`）：
  余下部分转成普通轮（`noticeTurn` 置 false），在当前位置插起因行，模型接着干的活照常显示。
  这一轮已经调过 `tell_user` 的，那条回复留着，接着的活写进一条新回复（正文由内核整段改写，不能和 `tell_user` 的段混写）。
- 收尾：
  - 回复没变为可见：撤掉这条回复（连同步骤），不响铃、不置未读、不发系统通知。
  - 调用过 `tell_user` 或已转成普通轮：按普通轮响结束音，系统通知的摘要用 `tell_user` 的文字（没有就用正文），前台弹岛，后台置未读。
  - 只因卡片或报错变为可见：不另响结束音（卡片和报错已各自响过）。
- 本轮回调 `TurnCompletion` 改成带三样：`told`（这一轮 `tell_user` 的文字，按顺序）、`lastSegment`（最后一段正文）、`error`。
- `couldBeNoReply`、`isNoReply`、`isQuietNothing` 从实时链删掉。

### 4. 只进上下文、不起轮的通知

- **交接**（`deliverMainHandoff`，`SessionCenter+MainRotation.swift:77`）不再起一轮，也不往零回合的新线程里写：
  - `MainThreadHistory.pendingHandoff` 照旧存在 UserDefaults。主会话下一次 `turn/start`（用户的第一句话或下一条通知轮）
    把它放进 `additionalContext["main_handoff"]`，开发者消息，与 `memory_update` 同一条路（`AppServerBridge.reply(inputItems:)` 里拼 `additionalContext` 那段）。
  - 这一轮正常结束才清 `pendingHandoff` 与 `expectsNewThread`；报错重试的那一轮照样带上。
  - 新线程 id 照旧在 `.turnStarted` 里持久化。用户开口前退出 App，重启后交接还在，下一轮照样带上。
- **只含「已收下」的知识库批次**（`drainWikiNotices`，`SessionCenter+Wiki.swift:81`）走 `thread/inject_items`
  （`app-server-protocol/src/protocol/common.rs:589` → `codex_thread.rs:404` `inject_response_items`）：
  - 主会话空闲、不在重配置、已经有线程时才投；还没线程就排着，等第一轮建出线程。与通知轮都有积压时先投它再起轮。
  - 条目是一条 `developer` 角色消息，正文包在 `<island_notice kind="wiki">` 里。`is_user_turn_boundary`（`history.rs:730`）
    不把开发者消息算成一轮，报错卡重试的 `thread/rollback` 不会数错。
  - 重建只认 `user_message` 事件生成用户气泡，开发者消息不上屏。
  - 批次里有别的状态就照旧整批并进通知轮。

### 5. 压缩前记忆并进内核压缩

岛不再在八成时另起 `memory_flush` 轮；内核每次压缩主会话之前，先在同一处跑一次记忆整理，整理完接着压缩。
记忆写进的是文件（`remember` 进共享画像，`wiki_submit` 进知识库收件箱），这一步的正文没有任何用处，也不需要任何回复约定。

- **在哪里跑**：三种压缩实现（`compact.rs` 的 `run_compact_task_inner_impl`、`compact_remote.rs:188`、`compact_remote_v2.rs:200`）
  都在发出 `ContextCompaction` 条目开始事件之后、发压缩请求之前，调用同一个新函数 `run_pre_compact_memory_pass`。
  轮前压缩、轮中压缩、手动压缩（`thread/compact/start`）都经过这里。整理期间界面照旧显示「正在压缩」。
- **什么时候跑**：主会话车道（`WAI_ISLAND_LANE` 为 `main`），并且线程的记忆模式开着（`/memories` 开关，
  岛经 `thread/memoryMode/set` 设置）。其他车道直接压缩。
- **怎么跑**：
  - 请求用本轮的 `built_tools`（`session/turn.rs:1089`）给出的完整工具表和同一份 base instructions，输入是当前历史后面
    接一条开发者消息。工具表和前缀与本轮一致，长历史能吃到提示缓存。
  - 开发者消息：「上下文马上要压缩成摘要。趁细节还在，把还没记下、值得长期留着的写下来：用户的偏好、习惯、身份、边界用 remember；
    查证过的事实、决策与原因、问题根因、工具的真实限制用 wiki_submit。不要复述对话，不记一次性的琐事；没有可记的就什么都不调用。
    这一步只能用 remember、recall、wiki_submit。」
  - 模型返回工具调用就执行，结果接回输入再请求，直到某次返回里没有工具调用，最多 6 次。
    remember、recall 直接调 `island_memory` 组的处理函数；wiki_submit 是岛的 MCP 工具（模型看到的是 `mcp__waisland` 命名空间），
    直接经会话的 MCP 连接调 `waisland` 服务。都不经工具路由，因此不发 `mcpToolCall` 事件，岛上不出步骤行。
    白名单外的工具不执行，回给模型「压缩前整理只能直接调用 remember、recall、wiki_submit」。
  - 这几次请求的输入输出只在这个函数里，不记进会话历史、不写 rollout、不发任何条目事件。压缩照旧只对原来的历史做。
    写下的记忆通过画像同步（`memory_update`）照常回到之后的轮次里。
  - 整理这一步报错或被中断：跳过它，照常压缩；中断按压缩原有规则处理。
- **岛这边删掉**：`flushMemoryBeforeCompact`（`SessionCenter+Sessions.swift:136`）、`continueAfterSettle` 里对它的调用
  （`SessionCenter.swift:281`）、`ChatSession.memoryFlushArmed` 以及它在 `SessionCenter+Turn.swift:218`、
  `SessionCenter+MainRotation.swift:71` 的置位。
- `wai/models-manager/prompt.md:77` 讲 `memory_flush` 的那一条删掉。

### 6. 各来源的说明语

所有通知轮的包裹加属性 `body="hidden"`，放在已有属性之后（`AppServerBridge.reply(inputItems:)` 对观察信号的前缀匹配不变）。
它告诉模型正文没人看。

- `flushMainNotices`（`SessionCenter+Sessions.swift:116`）：
  「这是岛投递给主会话的后台通知，不是用户发言。这一轮你写的正文用户看不到。值得对用户说的，用 tell_user 一次说完；
  不值得打扰就直接结束。」
- `skill_revise`：「任务还没做完」与「没有可改的」两条都改成「直接结束这一轮」。
- `main_rotate`：第 2 步改成「交接写在这一轮的最后一段正文里，只写交接，不写别的话」。
  回调取 `lastSegment` 作交接；空就算没收尾成功，照旧 `mainRotateRetry` 后再试。删掉 `handoff(from:)`。
- `main_handoff`：删「只回复 NO_REPLY」，改成下一轮的附加上下文（见 4）。
- `sidechat_wrapup`：只是文字清理，机制不动。末句「做完只回复 NO_REPLY」改成「做完结束这一轮即可。」
- 工单检查（`SessionCenter+Tickets.swift:613、616`）：「还在正常等待就只回复 NO_REPLY」改成「还在正常等待就什么都不用做」。
  工单汇报、交还、进度三种不提 NO_REPLY，不改。
- 定时任务角色说明 `jobRole`（`SessionCenter+Jobs.swift:14`）的第二条改成：
  「这一轮的正文没人看。有值得告诉用户的结果，用 tell_user 写清结果和用户可能要做的下一步，它会交给主会话转告（这条任务关了上报时只记在首页）；
  没有就不调用，直接结束。任务说明里要你回复、告诉用户或『一句话说清』的内容，一律写进 tell_user。」
- 本机已存的 5 条任务的 prompt 都写着 NO_REPLY：逐条改写成新说法（没事就不调 tell_user、直接结束；要说的话写进 tell_user），
  改之前备份 `~/.wai/jobs/`。
- `jobReportNotice`：
  - 完成：`told` 为空返回 nil；不为空时结果用 `told` 拼成的文字，末句改成
    「这是任务会话的输出，不是用户发言。值得告诉用户就用 tell_user 以你自己的话简短转告；用户不需要知道就直接结束。」
  - 没跑成：不再生成通知。`finishJobRun` 只记失败结果，首页报错卡照旧（不响铃，重试仍在卡上）；`jobReportNotice` 的 failed 分支删掉。
- 内置「主动检查」`proactiveCheckPrompt`（`Support/JobStore.swift:380`）：「没有就只回复 NO_REPLY」改成
  「有就用 tell_user 一句话说清并给出你能做的下一步；没有就直接结束」。旧默认提示词与原地换新的那段代码删掉。
- `AbleSciTools.swift:49` 让模型写进任务 prompt 的话：「waiting 或 unknown 回 NO_REPLY」改成「waiting 或 unknown 就直接结束」。
- 离屏快照的示例任务（`Support/SnapshotRenderer+Runs.swift:58、86`）同样改成用 tell_user 开口。
- `jobs.json` 的 `jobs_add` 说明：「什么情况才开口（其余回 NO_REPLY）」改成「什么情况才开口（开口用 tell_user，其余直接结束）」。
- 主会话角色说明 `mainRole`（`AppServerBridge.swift:356`）：两处 NO_REPLY 改成「这类通知轮里你写的正文用户看不到，
  要对用户说话用 tell_user；没有值得告诉用户的就直接结束」。
- `wai/models-manager/prompt.md`：
  - 50 行：「reply `NO_REPLY`」改成「just end the turn」。
  - 70 行：「reply `NO_REPLY`」改成「end the turn」。
  - 74 行：任务结果改成「call `tell_user` with the result, or end the turn without it when there is nothing worth telling」；
    补一句：a job with `report` off keeps its result on the home timeline only。`jobs_add` 的说明里写明 `report` 参数（见 7）。
  - 75 行：整条改成：notice 轮的正文用户看不到，要对用户说话调 `tell_user`，否则直接结束；岛不显示也不出声。

### 7. 任务结果要不要上报

每条定时任务多一个「上报」开关。打开（缺省）时结果交给主会话，由它用自己的话转告；关掉时结果只记在首页。

- **数据**：`ScheduledJob`（`Support/JobStore.swift:5`）加字段 `report: Bool`，缺这个字段读成 true，已有任务行为不变。
  内核 `island_jobs.rs` 里的同名结构同步加这个字段，否则内核改写 `jobs.json` 时会把它丢掉。
- **工具**：`jobs_add`、`jobs_update` 加布尔参数 `report`，缺省 true；`jobs_list` 每条带上它。
  `jobs_add` 说明补一句：用户说「不用告诉我」「只记一下就行」时传 `report: false`。
- **设置页**（`Views/JobsSettingsPage.swift` 的 `JobEditor`）：「任务说明」上面加一行 `field("上报")`，
  里面是一个开关（`WaiSwitchStyle`），右边一行灰字：打开时写「结果交给主会话转告」，关掉时写「结果只记在首页」。
  任务列表的行（`JobRow`）上，关掉上报的任务加一个「不上报」小标签。
- **投递**（`finishJobRun`）：
  - 上报打开：`told` 不为空就 `postToMain`（见 6 的 `jobReportNotice`）。
  - 上报关掉：只记 `lastResult`，首页运行卡显示 `told`；不起轮、不响铃、不发系统通知。
  - 没跑成两种都一样，只在首页报错卡上提示。

### 8. 读结果的地方

- `finishJobRun`：有 `error` 记失败；`told` 为空记「静默」；否则取 `told` 第一行（照旧摘掉开头的 ⚠️）。
- `RunTracker`：运行卡片的结果用 `told`；删 `looksQuiet`，运行中不再拿任务正文判断「在写回复」。
- 观察信号：`told` 为空记 `silent`，否则 `spoken` 并开始等用户接话。
- `botTurnDidEnd`：bot 的通知轮只有技能修订，`wasNotice` 时不改汇报、不打扰主会话，不看回复内容。

### 9. 重建

- 任何轮里，名为 `tell_user` 的 `function_call` 都不出步骤行，`arguments.text` 作为一段封板正文接进回复，钉下当时的步骤水位。
- `SessionStore.transcript(of:)` 按轮处理。这一轮首条用户消息是 `<island_notice>` 或 `<island_job>` 包裹时：
  - `agent_message` 不进回复正文；
  - 这一轮既没有 `tell_user`，也没有询问卡回执，整轮连同步骤不出现；只有询问卡回执时，回复带步骤与回执、没有正文；
  - 轮内出现以 `<exec_report` 开头的用户角色 `message`（后台命令报告注入，它不产生 `user_message` 事件，
    `hook_runtime.rs:538` 只记 response item），从那里起按普通轮重建。
- 不做旧记录兼容：所有 `<island_notice>`、`<island_job>` 包裹的轮（新旧一样）都按上面的规则重建，没调过 `tell_user` 的整轮不出现。
  `hidingIslandNotices` 只去掉包裹那条用户消息，`recentExchanges` 跳过通知轮的回复，代码里不再出现 NO_REPLY。
- 「已收下」记进历史的开发者消息与交接的附加上下文都不生成气泡（见 4）。压缩前记忆整理不写 rollout，重建里不存在。

### 10. 文档

- `docs/Architecture/information-flow.html`：通知轮改成正文不上屏加 `tell_user`；通知分类；交接走附加上下文、「已收下」走 `thread/inject_items`；
  压缩前记忆整理挪进内核压缩。
  改完按原路径重新发布 information-flow 的 artifact。
- `docs/Architecture/tool-surface.html` 加 `tell_user`。
- 有 NO_REPLY 字样的另外几篇同步：`overall.html`、`memory-and-evolve.html`、`observation-signal-pipeline.html`、
  `ablesci-mcp-tools.html`；记忆文档改 `_src/memory-doc/` 的源，再跑 `build.py`。

## 验收

- 主会话空闲时来一批只有「已收下」的知识库通知：不起轮，会话区没有变化。接着问「知识库刚收了什么」，模型答得出来。
- 定时任务的模型只写「我先查看……」就结束：首页运行卡结果是「静默」，任务表 `lastResult` 是「静默」，主会话不起轮。
- 定时任务调了 `tell_user`、开着上报：主会话起一轮。
  - 主会话调 `tell_user`：会话区出现这段话，车道里是这一轮做过的步骤，响结束音，后台时置未读。
  - 主会话不调：会话区什么都不留，不响。
- 定时任务关掉上报并调了 `tell_user`：首页运行卡显示这段话，主会话不起轮、不响铃。
- 对主会话说「每天 9 点查一下 X，不用告诉我」：新任务的上报是关的，设置页里开关关着，列表行带「不上报」。
- 定时任务没跑成：首页有报错卡，点重试照旧；主会话不起轮，会话区没有任何变化，也不出报错卡。
- 主会话上下文到压缩线：压缩标记出现，压缩前模型调了 `remember` 或 `wiki_submit`（画像历史与知识库收件箱里有新条目），
  会话区除压缩标记外没有别的变化，rollout 里没有这几次调用；八成时不再起任何轮。
- 手动压缩主会话：同样先整理再压缩。`/memories` 关掉后压缩不再整理；侧聊压缩不整理。
- 通知轮里调了要审批的工具：审批卡弹出时回复带着已做的步骤一起出现；答完这一轮结束后回复和回执都留着。
- 通知轮进行中后台命令结束：插一行起因，模型接着干的活照常显示。
- 观察信号轮调 `tell_user`：不弹审批卡，话显示出来，结局记 `spoken`。
- 通知轮进行中用户发消息：消息排在这一轮之后，这一轮结束后照常发出并回答。
- 主会话静置轮换：收尾轮不出现在会话区；新线程不另起交接轮；新线程第一次回答用户时知道交接内容。
- 重启后重建：通知轮只显示 `tell_user` 的文字；旧记录里的通知轮没调过 `tell_user`，整轮不出现。
- `grep -rn NO_REPLY app-desktop wai Tests docs` 没有结果；`~/.wai/jobs/jobs.json` 里也没有。

## 这次不做

- 后台命令跑完叫醒会话（见 `2026-12-02-background-exec-wake.md`）。
- 通知轮报错时的显示，仍按现有报错卡。
- 任务结果不经会话转告、直接上屏。
- 侧聊、bot 压缩前的记忆整理。
