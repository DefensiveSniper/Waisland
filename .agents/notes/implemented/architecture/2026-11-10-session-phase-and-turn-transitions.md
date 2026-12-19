# Agent Note: 会话生命周期用「派生阶段 + 命名转移」表达,附全应用隐式状态机清单

Status: implemented

## Problem

应用里的生命周期大多散在若干 Bool、可选值、`Task?` 和字符串状态上,没有一处写明「现在处于哪个阶段、
从哪里能到哪里」。盘点范围是 `app-desktop/Waisland/` 全部 Swift 代码,加上内核里本项目自己加的岛内工具转发
(`island/tool/call`);上游内核的会话与轮次状态机不在范围内,见 [内核会话](../../../../docs/Architecture/kernel-session.html)。

最重的一处是 `ChatSession`:它同时承载六条交织的生命周期(卡片槽、进程与休眠、轮次与流、静默轮与收尾回调、
当轮插话与草稿、子智能体),字段在 `app-desktop` 里有两百多个写入点、分布在约三十个文件。由此带来三类问题:

- **同一事实多处归约,答案不一致。** 会话「现在在干什么」有五份各写各的归约:状态点、状态文案、工单状态、
  侧聊状态、是否空闲。其中两份是模型能读到的字符串(`ticket_list` 的 `status`、`list_sidechats` 的 `state`)。
- **一轮有三个出口,清理的集合各不相同。** 正常完成、流断、用户停止各自手写收尾。停止这条路先翻代际让流尾失效,
  于是流尾负责的「本轮回调不带进下一轮」不再成立:被停掉的定时任务轮或侧聊整理轮,会把静默标记和收尾回调留给
  用户的下一轮——下一轮的回复被记成那条任务的结果,或在用户正用着的侧聊上触发休眠。
- **阶段之间可以同时成立。** 起轮只挡「在跑」和「切换上游」,不处理休眠:被回收的前台侧聊再发一条消息,
  就成了「标着休眠却在跑」,此后回收器永远跳过它,主模型读到的状态是「休眠」,子智能体事件也没人订阅。

桥接层同样的形状:进程退出、主动停止、用户中断三条清理路径各清各的。中断给当前轮立墓碑后,压缩的终态事件被一并挡掉,
手动压缩的订阅永远留着,之后每次 `/compact` 都报「上下文压缩任务已在进行中」;内核在压缩途中崩溃时,会话一直显示忙。

## Decision

### 桥接与回复流的边界

AppServerBridge 负责线程绑定、回合身份和连接生命周期。Configuration 构造线程与回合参数，Controls 发送会话控制指令。Events 先路由上下文用量、子线程和跨轮命令，再过滤旧回合，处理压缩与当前回复。Background 维护子线程和后台命令，Interaction 处理审批与交互，Steps 负责实时和历史记录共用的展示规则。扩展共用桥接锁，等待内核响应时释放锁。

CodeModeIndex 的存活范围是线程。Cell 让出执行权后仍可跨轮等待。终态消费完整源码和描述，消息保留脚本详情。HTTP 归属和 JSON-RPC 完成事件通过调用 ID 配对，先完成的步骤可在原消息上补齐父行。回合结束清除一次性关联，保留活跃 Cell。电脑操作使用 Cell ID 直接挂接，序号在桥接实例内单调递增。内核关闭回调同时释放调度门和审批描述，覆盖等待方提前退出的情况。

SessionCenter 按启动、事件消费、消息维护和结果分发拆分。同一条流持有一份 TurnStreamState，插话回显切换回复目标，整轮文本继续累积。正常结束、失败和流中断共用 settleTurn，回合代际阻止旧任务修改后续回复。

### 会话阶段与转移

**规则:存储字段不动,每条生命周期给一个派生阶段,进出阶段只走命名转移。**

`@Published` 字段是视图绑定、`didSet` 下发与离屏快照、测试直接赋值的落点,替换它们的代价和风险都大;
派生阶段与转移函数叠在上面即可得到「唯一答案」和「唯一入口」。范本是窗口层的 `IslandTransitionState`(纯状态 + 代际)。

落在会话生命周期上的三件事:

1. **`SessionPhase` 是会话阶段的唯一归约点。** `ChatSession.phase` 按固定优先级从存储字段归约:
   等用户 > 切换上游 > 在跑 > 休眠 > 空闲。`dotState`、`isIdle`、`SurfaceState.statusLabel`、`BotCluster.status`、
   `SessionCenter.sidechatState` 都是它的 `switch` 映射,新增阶段时编译器逐处报缺。岛的自动收起与卡片放行后的收束
   也读它(`IslandViewModel.restsForAutoCollapse`)。工单的「已结束」属于登记表,
   由 `BotCluster.stage` 判定,不进会话阶段。
2. **一轮只有一个开、一个收。** `ChatSession.beginTurn(quiet:completion:)` 翻代际、置忙并登记本轮的静默标记与收尾回调;
   `endTurn()` 回到不忙并一次性交还它们,重复调用得到空值。回复流的完成、流断,用户停止,手动压缩的结束都走 `endTurn()`;
   `quietTurn` 与 `turnCompletion` 是 `private(set)`,只能随起轮参数登记(`runAgentTurn(…quiet:completion:)`)。
3. **起轮先唤醒。** `runAgentTurn` 与手动压缩在开轮前调用 `wake`,休眠的会话先接回进程与后台订阅;
   回收器在侧聊整理结束后,只在会话仍不在用户眼前时才休眠它。

桥接层同一规则的一处应用:压缩状态的清理收拢到 `takeCompactionLocked()`,停止、中断、进程退出、压缩终态四条路径共用。
中断发出后压缩订阅即结束;进程退出时手动压缩收到一条失败事件。

模型可见的字符串:工单的阶段(`needs_you/answer`、`working`、`idle` 等,由 `BotCluster.stage` 从会话阶段与登记表推出),侧聊的
「休眠 / 等用户确认 / 回答中 / 空闲 / 已关闭」,轮次结果 `completed / error / aborted`。

## Alternatives considered

- **把 `ChatSession` 的标志位换成一个存储型枚举。** 最有力的理由:非法组合从此无法表示,是教科书式的做法。
  不用,因为这些字段有 34 行 `isBusy` 写入、37 行 `pendingApproval` 写入落在快照渲染、窗口自检与测试里,
  还有 `didSet` 把姿态推给内核;整体替换要同时改三十个文件且无法分层验证。派生阶段拿到了同样的「唯一答案」,
  转移函数拿到了同样的「唯一入口」。
- **只做清单,不动代码。** 最有力的理由:零回归风险。不用,因为停止路径的泄漏是用户能直接碰到的错误行为,
  而修法正是把这条出口接到其余出口已经在用的收尾上,不引入新机制。
- **一次把清单里的全部状态机都显式化。** 最有力的理由:一致性。不用,因为多数条目只有一两个写入点、没有可达的
  非法组合,改了没有可感知的收益;动的是走得通非法组合的那些,每个都能单独验证。
- **桥接层的轮次、进程、线程也换成存储型阶段枚举。** 最有力的理由:「起轮中」「启动中」这些阶段从此有唯一的存放处。
  不用,因为 `activeTurnID` 与手动压缩共用、进程字段被三条清理路径同时读写,整体替换的回归面远大于收益;
  代际计数加一个起轮登记,已经让迟到的回调与被叫停的流程各自失效。

## Consequences

- 会话「在干什么」在界面与模型两侧给出同一个答案。合法状态下各处输出与之前逐一相同(对 64 种字段组合做过全量比对);
  只有多个阶段同时成立的组合换成了统一答案:休眠同时在跑或挂着卡片时,工单与侧聊状态报实际在做的事而不是「休眠」;
  切换上游同时挂着卡片时,状态文案显示等用户;切换上游同时在跑时,侧聊状态为「空闲」。
- 岛在选中会话挂着问答卡时不自动收起,与挂着审批卡时一致(此前只认审批卡)。
- 停掉静默轮(定时任务、通知、压缩前记忆、技能修订、侧聊整理)后,本轮回调当场执行一次,下一轮是普通轮。
  被停的定时任务 `lastResult` 记为空串,与流断时一致。
- 休眠的会话发消息即被接回;「标着休眠却在跑」不再出现。
- `/compact` 途中停止后可以再次压缩;压缩途中内核退出,会话回到空闲并显示失败原因。
- 新增一条生命周期时照此办理:先写阶段枚举与归约,再把写入收进转移函数,最后把读取点改成对阶段的 `switch`。
- 测试:`SessionPhaseTests`(阶段优先级与各处映射、收轮只交还一次、停掉的静默轮当场收尾、起轮唤醒休眠会话)。

## 清单

标注:**确认** = 沿代码静态走通了整条路径(未实跑);**可能** = 还依赖时序或内核行为。写入点为 `app-desktop` 内的行数。
清单与写入点计数来自四路并行的只读审计(Model、内核桥接缝、支撑服务、窗口与视图),其中设置页与桌面视图的条目是转述、
未二次走查。落地前逐行复核过的路径:会话五处归约、回复流三个出口与停止、五处静默轮起轮、休眠与唤醒、回收器的整理后休眠、
手动压缩、桥接层的中断与进程退出清理、岛的自动收起。其余条目动手前先照行号再走一遍。

### A. 会话与轮次(Model)

| 状态机 | 承载字段 | 写入点 | 现状 |
|---|---|---|---|
| 会话阶段 | `isBusy` `isReconfiguring` `isDormant` 两个卡片槽 | 约 120 行,17 个文件 | 已归约为 `SessionPhase` |
| 轮次与流 | `turnGeneration` `streamTask` `chunkFlushTask` `pendingChunk` `activity` | 约 70 行,12 个文件 | 开与收已收敛;流式缓冲仍由回复流自管 |
| 静默轮与收尾回调 | `quietTurn` `quietReleased` `turnCompletion` | 16 行,5 个文件 | 已随起轮登记、随收轮交还 |
| 卡片槽 | `pendingApproval` `pendingUserInput` 两个排队数组与两个收起标志 | 约 75 行,14 个文件 | 上槽、补位、撤卡、作废四个转移,卡带归属 |
| 当轮插话与草稿 | `unsentInputs` `pendingSteers` `steerReplyID` | 会话持有 | `continueAfterSettle` 接管后台唤醒和内部调度 |
| 子智能体记录与任务卡 | `SubagentRecord.state` 及旁挂字段,`dockedSubagents` `dockHideTask` | 约 25 行 | 有枚举,转移散在十处闭包里 |
| 工单生命周期 | `BotCluster` 里按工单 id 索引的运行态集合,`Ticket.ended` `lastOutcome` | 约 50 行,5 个文件 | 状态与结果是枚举;按句柄索引的集合仍隐式 |
| 主会话通知与任务队列 | `pendingMainNotices` `pendingJobIDs` `pendingWikiNotices` | 约 12 行 | 隐式 |
| 屏幕操作互斥闸 | `computerLeaseHolder`,靠状态文案的形状认领 | 2 行 | 隐式 |
| 岛的展开与自动收起 | `IslandViewModel.mode` `autoCollapseTask` `hovering` | Model 内 6 行,快照与预览直接写 38 行 | `mode` 有 `expand/collapse`;能否收起已统一读会话阶段 |
| 按住说话 | `voiceHoldWanted` `voiceInputPrefix` 加 `VoiceController.state` | 4 行 | 隐式 |
| 刷新进行中(三份) | `WikiHeldQueue` `ExternalSessionIndex` `HomeBoardModel` 各自的 loading/again | 约 20 行 | 隐式,未发现非法组合 |

### B. 内核桥接缝(AppServerBridge 及旁路)

| 状态机 | 承载字段 | 写入点 | 现状 |
|---|---|---|---|
| 进程生命周期 | `process` `stdinHandle` `stdoutHandle` `started` `pending` | 24 行 | 有进程代际;「已认领未就绪」仍只有一个 `started` |
| 线程绑定 | `threadID` `pendingResumeThreadID` `resumeWarmup`,会话侧 `isDormant` `dormantThreadID` | 22 行 | 有绑定代际;休眠线程 id 唤醒即交回桥上 |
| 轮次 | `activeTurn` `activeTurnID` `endedTurnIDs` | 15 行 | 「起轮中」由 `startingTurn` 表达 |
| 压缩 | `manualCompaction` `compactionInProgress` | 8 行 | 清理已收拢到一个入口 |
| 权限姿态(期望与已下发) | `permissionMode` `appliedPermissionMode` | 9 行 | 隐式,成功后才标已下发 |
| 计划模式 | `planMode` `lastTurnWasPlan` | 4 行 | 隐式;标志在请求成功后提交 |
| 配置与重配置事务 | `config` `sessionKey` `sessionLane`,会话侧 `isReconfiguring` `reconfigurationTask` | 12 行 | 隐式 |
| 共享记忆同步水位 | `profileBaseSeq` `profileSyncedSeq` | 5 行 | 隐式 |
| 服务端请求与岛内工具转发 | 请求 id 只存在于闭包里;内核侧 `pending_dynamic_tools` | — | 隐式,无超时 |
| Code Mode 单元索引 | `CodeModeIndex` | 桥接锁 | 终态移交源码，回合结束回收剩余关联，线程解绑释放索引 |
| 视觉定位侧车 | `ComputerUseSidecar.runState` 加 `process` `probeTask` `busy` | 11 行 | 有枚举;子进程收场走 `endLaunch` |
| 屏幕共享会话 | `ComputerSharingSession` 的 `running` `pid` `windowID` `retarget` | 9 行 | 隐式 |

### C. 支撑服务(Support / Voice)

| 状态机 | 承载字段 | 写入点 | 现状 |
|---|---|---|---|
| Embedding 服务 | `runState` `process` `probeTask` `installing` 加四个设置键与 pid 文件 | 40 行 | 有枚举;子进程收场走 `endLaunch`,启动有令牌 |
| 音频传感器 | `timer` `engine` `segmentStart` `engineKind` `engineProbeStarted` 等 | 30 行 | 隐式;探测有代际 |
| 虚拟光标浮层与窗口跟随 | `panel` 可见性、图层透明度当状态读、`fadeTimer` `last*`;`WindowFollower` 六个字段 | 46 行 | 隐式;两个出口共用 `releaseSession` |
| 定时任务 | `lastRunAt` `lastResult` `enabled` 与两种节奏字段,落 `jobs.json` | Swift 7 行,另有内核写同一文件 | 隐式;两侧读改写共用文件锁 |
| 示教录制 | `active` `tap` `handle` 与三个手势暂存 | 27 行 | 隐式 |
| 自进化自动化 | 调度器 `timer` 与两个开关键;运行器 `pending` `processes` `generation` | 约 12 行 | 运行器有代际 |
| 知识库事件流与卡片 | `reading` `readAgain` `launchRead`;事件 `kind` 字符串;卡片状态内存与落盘两份 | 约 20 行 | 隐式;字符串状态 |
| 技能库 | `meta.json` 的 `status` `disabled` 与目录位置三个维度 | Swift 8 处,Python 6 处 | 隐式,落盘 |
| AX 唤醒名单 | `list.json` 的 `verified` `wake` `source` 字符串 | 落盘 | 隐式,落盘 |
| 语音识别 | `VoiceController.state` 加 `generation`;「收尾中」藏在 listening 里 | 9 行 | 两态枚举 |
| 其余小型 | `WikiTickScheduler` `WikiInboxWatcher` `ActivityObserver` `FrameSensor` `KeychainStore` `AppshotService` `ComputerStatusItem` | 各 2–10 行 | 隐式,影响面小 |

### D. 窗口与视图(App / Presentation / Views)

| 状态机 | 承载字段 | 写入点 | 现状 |
|---|---|---|---|
| 岛的呈现与转场 | 转场状态之外还有 `desiredMode` `animationSerial` `activeTargetFrame`,两个宿主的 `isHidden`,输入框可编辑性 | 46 行,9 个文件 | 阶段本身只经 `request/complete/settle`;旁挂的三份投影靠调用顺序保持一致 |
| 桌面导航与弹层 | `DesktopNavigation` 的 `page` `settings` `newSessionProject` `homeCanvasExpanded` | 32 行,12 个文件 | 页面有枚举;两个弹层经互斥的打开方法 |
| Provider 编辑(测试、拉模型、自动保存) | `testing` `outcome` `fetching` `commitTask` `keyTask` `suppressKeySave` | 29 行,2 个文件 | 隐式;在飞任务落地前核对发起时的配置 |
| 会话区翻页与贴底 | 视图的 `pinnedToBottom` `keepAtTopID` 与分页器五个字段,存储侧 `viewportAtBottom` `windowAnchorID` `windowResetTask` | 45 行,3 个文件 | 隐式;离开底部的两处主动通知存储侧 |
| 按住 ⌥ 听写 | `optionHoldTimer` `voiceHeldByOption` | 7 行 | 归属只记在 `voiceHoldWanted` |
| 详情窗开合 | `allowsImmediateClose` `alphaValue`,呈现器 `completionTask` `animationSerial` | 16 行 | 隐式,重入有保护 |
| 弹层子窗口宿主 | `DesktopModalHost` 的 `isPresenting` `hideToken` 与挂接状态 | 14 行 | 隐式,有令牌 |
| 主窗口打开与聚焦 | `surface.isOpen`(两种含义) `isFocused` | 6 行 | 隐式 |
| 右侧面板 | 停靠栏 `reserved` `shown` 与拖拽三字段;标签 `tabs` `selectedID`;浏览器 `notice` `address` `isEditingAddress` | 约 45 行 | 隐式 |
| 首页画布与节点检查器 | 相机 `fitted` `dragStart`;`selected` `scope`;`interjecting` `draft` `note` | 约 31 行 | 隐式 |
| 记忆图谱 | `selectedID` `loadingSemanticLinks` `semanticLinks` 与视口两份 | 18 行 | 隐式;加载无令牌 |
| 设置页的在飞任务 | Embedding 草稿与测试、联网搜索草稿、会话列表与导入、MCP 列表、知识库变更与冲突处理、智能体路径探测、代理未应用标记 | 各 3–26 行 | 隐式;都是视图本地的标志位,任务不随视图取消 |
| 定时闪现与悬停逗留 | 四处「已复制」、消息行悬停、步骤悬停提示 | 各 2–6 行 | 隐式,只影响观感 |

### E. 已经显式的(不需要动)

`IslandTransitionState`、`LiveAgentRegistry.State`(单一 `apply`)、`TranscriptStreamingState`、`CompactionEvent`、
`ComposerOverlay`、`AgentStep.State`、`ApprovalRequest`/`UserInputRequest` 的一次性应答闩、`ShutdownToken`、
`VisualRecordingSession` 的代际、`EvolvePipelineRunner` 的代际、`KeychainStore.VaultProbe`、`Proactivity`、
`SessionDotState`、`SessionRole`、`PermissionMode`、`ActivationPolicyCoordinator`、
`DesktopNavigation.Page`、`BriefModel` 与 `LearnedSettingsTab` 的加载令牌、`HookInstallStatus`。

## 各条生命周期上的落地

同一条规则(存储字段不动、派生阶段或代际、进出只走命名转移)在其余生命周期上的应用。

**会话与卡片**

- **卡片槽。** 每张卡带归属 `CardOwner`:本轮(`.turn`)、同进程的子智能体(`.subagent`)、另一条会话(`.session(id)`)。
  槽上的全部动作是 `ChatSession` 的四个转移:`present`(槽空上槽,否则排队)、`advanceApproval/advanceUserInput`(撤下并补位)、
  `withdrawApproval/withdrawUserInput`(按 id 撤)、`dismissCards(_:)`(随什么作废)。停止只回绝本轮的卡;
  切换上游连同子智能体的卡一并回绝;寄放的工单卡不代答、留着补位;关会话时寄放的卡只从这条会话撤下。
  本轮的卡到来时槽里已有寄放的卡则排队。
- **当轮插话。** 用户在执行期间发送的消息绑定当前回合代际。无法插话时保留输入，未被吸收的内容和附件保留为可编辑草稿，只有用户主动提交才能再次发送。移动端收到拒绝事件。卡片和后台调度保留各自的投递规则。
- **回合结束。** `settleTurn` 统一收束步骤、审批、电脑租约和插话草稿，区分成功、失败、用户停止、超时和中断。回调一次性交还。内核已经开启的回复流优先接管，重配置和线程轮换等待后台工作完成。主会话先写入上下文，再消费通知和观察信号。
- **工单。** `TicketStage` 与 `TurnOutcome` 是带原始值的枚举;`tickets.json` 按字符串存 `lastOutcome`,
  认不出的值不影响读入。登记表读入时把开始了却没结束的一轮记成 `aborted`,并排进重启恢复名单。
- **听写。** 长按 ⌥ 的归属只记在 `voiceHoldWanted`:话筒按钮接手后松手不停它;岛收起时 `silenceVoice()` 一并撤掉意图。
- **定时任务。** 开跑时 `lastResult` 随 `lastRunAt` 一起清;岛的 `JobStore.transaction` 与内核 `JobStore::locked` 在整段读改写期间
  持同一把 `jobs.lock` 文件锁;编辑表保存已有任务时只写它管的字段。

**桥接层**

- **起轮中。** `startingTurn` 记从 `reply` 被调用到拿到轮 id 的那一轮。停止落在这段里:还没发 `turn/start` 就不发,
  已经发了就在拿到 id 后经 `sendInterrupt` 补发中断并立墓碑。中断同时结束回复流,之后到的服务端请求按无活动轮回绝。
- **进程代际。** `processGeneration` 在起进程、停进程、进程退出时递增。被叫停的启动不把子进程挂回桥上而是当场回收;
  读取回调与启动失败回滚只对自己那一代生效。
- **线程绑定代际。** `threadEpoch` 在重置、停进程、进程退出时递增;在飞的 start / resume / fork 回来时代际变了就不落 `threadID`,
  后台恢复在登记那一刻取代际。唤醒后 `dormantThreadID` 交回桥上即清空。
- **姿态。** 计划模式的 `lastTurnWasPlan` 在 `turn/start` 被内核收下之后才记;切换上游期间改的强度与权限以桥里的最新值为准。

**支撑服务**

- Embedding 服务与视觉定位侧车:探测超时经 `endLaunch` 结束子进程,等它真正退出后离开「启动中」(前者回到未运行,后者为启动失败),
  错误文案保留,可以再次启动;退出回调与迟到的探测结果只认发起它的那个子进程。Embedding 另有 `launchToken`,启动途中被停则不再拉起。
- 虚拟光标:显式隐藏与兜底淡出共用 `releaseSession()`,状态栏项与共享会话同一拍放手;每个 CU 事件都续期兜底计时。
  `WindowFollower` 存下并移除它注册的观察者。
- 被动记忆总开关立即生效:声音传感器与活动观察随开关起停;换识别语言时 `probeGeneration` 作废在飞的探测。
- 第三方技能缺 `status` 键时恒为已采纳;
  知识库卡片标题与离线摘要共用 `isProcessing` / `isDeclined` 两条口径,只剩撤回行时标题为「已撤回」。

**窗口与设置页**

- 岛记着开着的详情窗集合与第一扇打开时自己是否展开:最后一扇关闭且当时是展开的才回到展开态。
- 桌面两个弹层经 `presentSettings` / `presentNewSession` 打开,先关另一个再赋值;宿主仍只听 `didSet` 发出的通知,赋值顺序与发出时机不变。
- 会话区在点导航刻度与定位消息离开底部时通知存储侧,复位计时随之取消。
- Provider 编辑的测试与拉模型:结果只在地址、协议、Key 与发起时一致时落下,落下后直接落盘;两者互斥。
- 会话导入失败的行是重试入口;冲突处理面板区分读取失败与加载中、成功才关闭、关闭只关自己这一张,
  待确认列表随知识库事件刷新;代理「未应用」标记挂在设置卡片上;任务编辑见上。

## 仍然开着的

- **起轮响应在途的极短窗口。** `turn/start` 已发出、响应未回时停止并立刻重发:后一轮的 `turn/start` 可能先于补发的中断到达内核,
  被内核并进前一轮后一起中断。窗口是一次请求往返;起进程与恢复线程期间的长窗口不受影响。
- **Provider 测试结果与 Key。** 测试途中收起再展开那一行并只改 Key,旧结果仍可能落下(Key 的比较读的是发起测试的那个编辑器实例)。
- **两个服务的手动停止。** `stop()` 立即标为未运行且不升级到强杀,子进程不响应 SIGTERM 时端口仍被占着。
- **内核侧的文件锁随内核二进制生效**,重打包前运行中的内核仍是不加锁的读改写。
- 子智能体卡片按来源线程撤销;子智能体还有第二张卡排队时,第一张答完它就显示为在跑。

验证:`SessionPhaseTests`(卡片归属、未送达插话与回合代际)、`BridgeLifecycleTests`(起轮前被停不发 `turn/start`、重置时在飞的恢复不绑回、
中断后可再次压缩)、内核 `jobs_round_trip_with_the_island_file_format`,以及窗口层无界面自检。支撑服务、窗口与设置页的改动没有自动化覆盖。
