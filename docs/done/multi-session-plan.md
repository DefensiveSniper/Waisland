# Waisland 多会话并行：规划与实施记录

- 状态：done
- 立项日期：2026-07-24
- 改动日期：2026-09-01

## 终态摘要

- 多会话并行 P0–P4 主体已交付（每会话一个 bridge 子进程、会话条+胶囊点、提醒、空闲回收、用量归因），细节见下方原始规划与 §7 分期表。
- 空闲会话处理提供**两档**（设置 ▸ 通用 ▸ 运行 ▸「空闲会话」）：
  - **自动收起**（默认）：后台闲置超阈值（5/10/15/30 分钟）→ `reapIdleSessions` 整个关掉会话；选此档时才显示「收起时长」行。
  - **不挂起**：定时回收不跑（AppDelegate 定时器处按 `island.idleSuspendEnabled` 逐 tick 放行，改档即时生效）；仅在新建会话超出并行上限时由 `makeSession` 回收最久未动的空闲会话（该驱逐逻辑一直存在，此档只是关掉定时线）。
- 已否证的死路：空闲「挂起/唤醒」中间态（2026-07-28 用户拍板删除，回收即关闭）。
- 遗留：steer 追加说明、RSS 实测校准上限默认值、断线自愈打磨（均按需）。

## 过程日志

- 2026-08-31：新增空闲会话档位开关。`SettingsStore` 增 `island.idleSuspendEnabled`（默认 true）；`AppDelegate` 回收定时器按该键放行；设置页「空闲会话收起」拆为「空闲会话」档位下拉（自动收起/不挂起）+ 条件显示的「收起时长」行。验证：`swift build --product Waisland` 通过；`WAI_SNAPSHOT_DIR` 离屏出图两档（默认档显示时长行、`-island.idleSuspendEnabled NO` 参数域覆盖档隐藏时长行）均符合预期。

---

> 目的：把岛从「一次只能跑一个会话」升级为「N 个会话并行各自跑 turn、随时切换、后台会话有完整提醒」。
> 依据：2026-07-24 两路全量调查——内核侧（`wai/app-server`、`app-server-protocol`、`core` 并发模型）+ 岛端（`Sources/Waisland` 全部单会话状态、UI 形态、提醒设施）。所有 `文件:行号` 均按当日工作区核对。
>
> **状态（2026-07-24 收尾）：P0–P4 主体全部落地并 commit**，本文档 = 原始规划 + 逐期实施状态（§7 分期表内标注）。
> - `9f9e355` 多会话并行（P0–P2：ChatSession 架构 / 并行骨架 / 会话条+胶囊点+未读蓝点）+ 双会话读取层死锁修复（FileHandle.bytes 全局 IOActor 互饿，§8.0）
> - `db32fab` P3 提醒（通知会话身份/点击跳转/后台音效闸）+ 声音设置页重排
> - `e9d834e` P4 空闲会话挂起/唤醒 + submit 挂起守卫（自审缺陷修复）
> - `3ff3a5a` P4 用量按会话归因；`e3862eb` 文档同步
> - 剩余按需项：steer 追加说明（见 §7 P4 行的风险注记）、RSS 实测校准上限默认值、断线自愈打磨
>
> **2026-07-28 修订（用户拍板）**：空闲会话**直接掐断**，不再「挂起」。到点即关掉整个会话——停子进程、
> 移出 `chatSessions`、释放 transcript，chip 与 pill 点随之静默消失；历史可从 `/resume` 恢复。
> 挂起/唤醒那一层整体删除（见 §4.1、§5 护栏、§7 P4 行）；唯一豁免是有未发草稿的会话不回收。

---

## 0. 一句话

**内核原生支持单进程多 thread 并行 turn，瓶颈全在岛端。** 推荐路线 = **每会话一个 AppServerBridge 实例（各自子进程）**：bridge 现有实现零重写、故障天然隔离、每会话可用不同 provider；UI 上加「会话条 + pill 状态点」，提醒复用已就绪的 NotificationManager/SoundPlayer、补上「会话身份 + 点击跳转」。分 P0–P4 五期，P0 是纯重构（行为不变），并行能力在 P1 落地。

---

## 1. 事实底座（调查结论）

### 1.1 内核：单进程多 thread 并行 = 原生支持

| 事实 | 证据 |
|---|---|
| 两层 per-ThreadId 注册表，无全局锁 | `core/src/thread_manager.rs:201`（`HashMap<ThreadId, Arc<CodexThread>>`）+ `app-server/src/thread_state.rs:277` |
| `turn/start` 按 thread_id 做序列化 key，**不同 thread 各自 `tokio::spawn` 并发**（有单测直证） | `message_processor.rs:842-851`、`common.rs:765-769`、`request_serialization.rs:232,275` |
| 无全局「单活动 turn」限制（`running_turn_count` 仅优雅重启用） | `lib.rs:227-249` |
| **所有 turn/item 级事件、审批请求都带 thread_id**（审批另带 turn_id+item_id） | `v2/turn.rs:356-393`、`v2/item.rs:1066-1279`、`v2/thread.rs:1315-1371` |
| **model/effort/cwd/权限可逐 turn 覆盖**——同进程两 thread 可跑不同模型 | `turn_processor.rs:409-428,481-628`、`core/src/codex_thread.rs:126-141` |
| 但 baseURL/apiKey/wire 协议**仍是进程级**（启动参数+env 定死） | 岛端 `AppServerBridge.Config` 注释 55-56，无对应 per-turn 参数 |
| 同一 thread 的第二个 `turn/start` = **被 steer 折叠进当前 turn**，不排队不拒绝 | `session/handlers.rs:232-290`、`session/session.rs:37` |
| 每 thread 独立事件监听任务；`turn/interrupt` 按 threadId+turnId 精确定位 | `thread_lifecycle.rs:276`、`turn_processor.rs:1178-1202` |
| stdio 单管道天然多路复用（JSON-RPC id + 载荷 thread_id 区分），读循环不被 turn 阻塞 | `transport/stdio.rs:29-98`、`lib.rs:921-937` |

### 1.2 内核三坑（架构选型的关键输入）

- **X · MCP 连接是 per-session 的**（`state/service.rs:42`、`session/session.rs:1148-1176`）：N 个并发 thread = N 套 MCP server 子进程。**单进程多路复用省不掉这份开销**——这直接削弱了「共用一个 app-server 进程」的收益。
- **Y · computer-use 物理争用**：数据层已按 `{session_id, thread_id, turn_id}` 分键隔离（`computer/session_store.rs:6-9`），但两个 thread 同时驱动**同一个 app** 的 AX 动作会交错；且岛端有前台借用模式（foreground borrow）会动真焦点。→ 岛端必须加互斥闸。
- **Z · 进程级共享服务**：auth / models_manager / state_db 全 thread 共用（`service.rs:56-83`），一次登录态刷新影响所有 thread；SQLite 高并发写需关注锁等待。

### 1.3 岛端：单会话收窄点全景

**AppServerBridge（一实例 = 一子进程 = 一条 thread）**：`threadID:80`、`activeTurn:102`（注释明写 only one at a time）、`pendingResumeThreadID:83`（重配置跨进程恢复线程用）、`endedTurnIDs:110`（防串台墓碑）、`turnTextAssembler:112`、`usageByThread:117`（唯一已带 thread 维度的字段）。审批不走 delegate 而是流事件：`.approval(req)` 带 `onDecision` 闭包 yield 进 activeTurn 流（:702-727），**无 UI 监听时默认拒绝（:730）**。`reconfigure(with:):127` 已实现「shutdownAndWait → 新进程 → resume 原 thread」完整机制。

**IslandViewModel（1152 行）**：会话作用域状态 = `transcript:76`、`isBusy:71`、`pendingApproval:90`、`pendingUserInput:93`、`pendingSkillRevision`、`activity`、`attachments`、`streamTask`、`turnGeneration`、80ms token 缓冲、`agent:148`（唯一 bridge 持有点）。全局 UI 状态 = `mode:69`、hovering、composerOverlay、slash、notch 几何、`voice`。**会话切换是替换语义**：`importSession:718` = `if isBusy { cancel() }` → `resumeThread` → `messages = transcript.map{...}` 整体替换。

**UI 形态**：展开固定 680pt（`Layout.swift:12`）、pill 左翼 170 / 右翼 30（`:8-9`）、右翼 PixelEye 睁眼 = 现有唯一 pill 状态位。岛主体无任何 tab/多栏结构（设置窗内有 `.segmented` 先例）。

**提醒设施已就绪**：NotificationManager **已真实发通知**（done/approval/userInput/error 四类，门控 = master + per-event + `!NSApp.isActive`），SoundPlayer 五音效已接流循环。缺的只是**会话身份**（通知不知道来自哪个会话、点击不能跳转）与 Dock badge。

**全局单例需定归属**：`voice`（onTranscript 硬绑当前会话 submit）、`UsageTracker`（全局累计不分会话）、`EventKitHTTPServer.island`（skill revision 卡弹给谁）。

---

## 2. 架构选型：每会话一进程 vs 单进程多路复用

> 需求边界（用户 2026-07-24 拍板）：**多 Provider 维度不是需求**——实际使用只会出现「同 Provider 不同 model」的场景（内核 per-turn model 覆盖两条路线都满足）；**故障隔离是硬需求**。

| 维度 | **B · 每会话一个 bridge（各自子进程）★推荐** | A · 单进程多 thread 复用 |
|---|---|---|
| **故障隔离（硬需求）** | ✅ 一进程死 = 一会话断线（可 resume），其余照跑 | ❌ 进程死 = **全部会话同时死**（现 EOF 处理即丢上下文，:472-477） |
| 岛端改动面 | bridge **零重写**（单 thread 假设变成 per-instance 正确） | bridge 事件分发按 threadId 重写 + 全部单值状态表化 + 测试重写 |
| 内核改动 | 零 | 零 |
| 同 Provider 不同 model | ✅（config 进程级，各会话各配） | ✅（per-turn model 覆盖）——此维度不构成区分 |
| 资源开销 | N × app-server RSS + N × MCP 套件 | 1 × app-server RSS + **仍然 N × MCP 套件**（坑 X）——省的只有进程镜像本身 |
| 先例 | 后台任务已验证（`app_server_turn.py` 每模块隔离进程，稳定运行） | 无 |

**决策：B。** 故障隔离是硬需求，A 在这一条上直接出局；且 A 的核心收益（省内存）被「MCP per-session」坑 X 大幅抵消，代价还是重写 bridge。符合最小 diff 原则。A 留作远期优化，大概率永远不需要。（per-session provider 是 B 的顺带能力而非目标，不为它做任何 UI/设置面。）

**护栏**（B 的资源代价管控）：
- **并发会话上限**：默认 3，设置可调 1–5。超限新建时提示「先关闭/挂起一个」。
- **空闲进程回收**：会话空闲 N 分钟（默认 15）→ ~~shutdown 子进程、置 `suspended` 态、threadId 留存，切回自动 resume~~ → **2026-07-28 改为直接关掉整个会话**（进程 + 会话对象 + transcript 一起释放，chip 消失），要回去走 `/resume` 从盘上恢复。挂起态不再存在。
- P1 前实测单 helper 运行 RSS（`footprint`/`ps`），据此定上限默认值。

---

## 3. 岛端目标架构

### 3.1 抽取 `ChatSession`（状态搬家）

新建 `@MainActor final class ChatSession: ObservableObject, Identifiable`，从 IslandViewModel 整体搬入会话作用域状态：

```
ChatSession（每会话一份）                      IslandViewModel（保留，全局协调）
├─ id: UUID（岛端标识）                        ├─ sessions: [ChatSession]
├─ bridge: AppServerBridge（独立子进程）        ├─ activeSession: ChatSession（前台）
├─ transcript / messages                      ├─ mode（collapsed/expanded）
├─ isBusy / activity / statusLabel            ├─ hovering / autoCollapseTask
├─ input 草稿 / attachments                    ├─ composerOverlay / slash 面板
├─ pendingApproval / pendingUserInput         ├─ settingsSection / notch 几何
│    / pendingSkillRevision                   ├─ voice（绑 activeSession）
├─ streamTask / turnGeneration                └─ 会话上限 / 回收调度
│    / pendingChunk / chunkFlushTask
├─ permissionMode / planMode
├─ title（ThreadTitleStore）/ unread
├─ usage（per-session 累计）
└─ lifecycle: idle｜running｜awaitingUser
             ｜suspended｜disconnected
```

**生命周期状态机**：`idle →(submit) running →(审批/提问) awaitingUser → running →(done) idle`；`disconnected`（EOF）在用户切回时自动 resume 复活。~~`suspended`~~ 已于 2026-07-28 取消——空闲到点直接关掉会话（见 §4.1），要回去从 `/resume` 恢复。

**事件消费**是关键改动：`runAgentTurn` 的 `for await event in bridge.reply(...)` 循环搬进 ChatSession，**后台会话的流照常消费**——token 写进各自 transcript、审批挂各自 `pendingApproval`（不再触发 bridge :730 的「无监听默认拒绝」）。无视图观察的 `@Published` 更新近乎免费，前台切换时才一次性渲染（即现有 `importSession` 的整体替换路径，性能有先例）。

### 3.2 切换语义：从「替换」改为「重绑」

- `importSession`/`resumeSession` 删掉 `if isBusy { cancel() }`——切换只是 `activeSession = other`，**不打断任何在飞 turn**。
- 会话选择器（SessionPickerView）的 resume 改为「恢复到**新会话槽**」；满员时提示。
- 关闭 tab = `bridge.shutdown()`，thread 留盘（`~/.wai/sessions/`），随时可再恢复；不自动 archive。
- App 重启后只开一个空会话（现行为），其余按需从选择器恢复——不自动拉起 N 个进程。

### 3.3 设置语义

composer 工具栏的模型/effort/协议选择器 = **作用于当前会话**（`activeSession.bridge.reconfigure`，机制现成）；UserDefaults 里的选择 = **新会话的模板**。设置窗「会话」tab 加一节：并发上限、空闲回收时长、后台提示音开关。

### 3.4 文件拆分（借机执行 ≤1000 行规则）

IslandViewModel 已 1152 行。拆为：`ChatSession.swift`（会话状态+流循环）、`IslandViewModel.swift`（全局协调+UI 状态，瘦身后 <600）、slash/语音等已有归属不动。

---

## 4. UI 显示

> 落地方式（用户 2026-07-24 拍板）：**功能层先行实现；本节新 UI（会话条、pill 点列）先出可视化设计稿（`docs/mockups/multi-session.html`）等用户拍板后再落地**。唯一例外是 §4.4 未读蓝点——用户已直接指定样式，随功能一起实现。

### 4.1 展开态：会话条（NotchTitleBar 下一行）【待拍板】

```
┌────────────────────────── 680pt ──────────────────────────┐
│  ◤WAI  思考中…                        ♪  ＋  ⚙            │  ← NotchTitleBar（现有）
│  ●修权限面板 ✕│○查竞品 ✕│◉重构评审 ✕│ ＋                   │  ← 会话条（新增，~28pt 高）
│  ┌──────────────────────────────────────────────────┐     │
│  │  transcript（仅前台会话）                          │     │
│  └──────────────────────────────────────────────────┘     │
│  [ composer：输入路由到前台会话 ]                           │
└───────────────────────────────────────────────────────────┘
```

- chip = 状态点 + 标题（`ThreadTitleStore` 正式名 / 首条摘要截断 ~8 字）+ hover 显 ✕。状态点：**◉ 跑动（呼吸动效）｜● 完成未读（实心强调色）｜● 待审批/提问（橙、慢闪）｜○ 空闲｜● 断线（红）**。
- ≤5 个 chip 680pt 放得下（每个 ~110pt）；上限本就 ≤5，不做滚动。
- 点 chip 切换（重绑 transcript + composer）；`＋` 新建；仅 1 个会话时会话条**整行隐藏**——单会话体验与今天完全一致。
- **空闲会话直接掐断（2026-07-28 修订，用户拍板）**：原设计是「空闲达阈值 → 挂起（进程回收、会话留在岛上显示描边点）」；实际体验是空闲会话的 chip 一直占着位。改为**空闲到点整个会话关掉**——子进程终止、会话移出 `chatSessions`、transcript 连同内存一并释放，chip 与 pill 点列同时静默消失，会话条只剩一个会话时整行收起。历史 rollout 在盘上，随时可从 `/resume` 恢复。**挂起/唤醒那一层（`isSuspended`/`suspendedThreadID`/`wakeIfSuspended`/描边点/submit 挂起守卫）随之整体删除**——回收即关闭，没有中间态。唯一豁免：**有未发草稿的会话不回收**（草稿只在内存，关掉找不回；transcript 有盘上 rollout 兜底）。
- 圆点样式复用设置页 `Circle().fill(stateColor)` 状态灯先例（ComputerUseSettingsTab）。

### 4.2 折叠态：pill 状态点列【待拍板】

左翼（170pt）：`PixelLogo + 前台会话 statusLabel`（不变）+ 尾部追加**后台会话点列**（≤4 点、每点 5pt，共 ~26pt，状态文案相应截短）。点的色/动效同 chip。右翼 PixelEye 语义改为「**任一**会话 busy 即睁眼」。点击 pill 展开（不变）；后台会话有待审批时，点列橙闪即使不展开也可见——这是折叠态的核心提醒位。

### 4.3 层级关系

会话条管「切换」，pill 点列管「扫一眼」，系统通知管「人不在时拉回来」（§6）。设置窗「会话」tab 列表不变，仍是全量历史库；活动会话在列表里加「活动中」徽标。

### 4.4 会话列表未读标记【已拍板，随功能实现】

- **样式**：蓝色小点，出现在 `/resume` 岛内选择器（SessionPickerView）每行行首、设置「会话」tab（SessionsSettingsTab）卡片上；已读不显示点。
- **未读定义**：`lastActivityAt > lastViewedAt`。查看即已读——导入/恢复/切换到该会话、或在设置里打开 transcript 查看 sheet 时打点。
- **存储**：新增 `SessionReadMarks`（threadId → lastViewedAt），岛端本地持久化（UserDefaults 或 `~/.wai/` 旁路小文件，不动内核 state 库）；首次上线时存量会话默认已读（避免全列表爆蓝点）。
- **与并行会话的衔接**：后台会话完成 turn → rollout `lastActivityAt` 更新 → 列表自然转未读；切到该会话即消点。P2 的 chip 未读点与此共用同一数据源。

---

## 5. 并行处理细节

- **审批/提问路由**：前台会话的卡片直弹（现行为）；后台会话的挂在其 `pendingApproval` 上**阻塞该会话的 turn 等人**（内核语义如此，是预期而非缺陷），靠 chip 橙点 + pill 橙点 + 系统通知拉人切换处理。**不做超时自动拒**（危险）。bridge :730 的默认拒绝兜底保留（仅当流真的无人消费）。
- **computer-use 互斥（P1 就位，不能晚）**：岛端全局闸——同一时刻仅一个会话可执行 CU 动作。实现：ChatSession 检测到 computer 工具事件即申请全局 `cuLease`；第二个会话的 CU 触发时向其注入提示（「另一会话正在操作屏幕，已暂停本会话的屏幕操作」）并拒绝其 CU 审批。理由：坑 Y + 前台借用会抢真实焦点，两会话同时 CU 必然互踩。不做 per-app 仲裁（过度设计）。
- **Voice 归属**：`voice.onTranscript → activeSession.submit`；TTS 只读前台会话回复。后台会话不发声（避免两个声音叠播）。
- **用量归因**：每 bridge 的 `usageByThread` 已是 per-thread；`UsageTracker.record` 加 sessionID/threadID 维度，用量面板加「按会话」视图（P4）。
- **steer（可选增强，P4）**：前台会话 busy 时，composer 从「禁发」改为「追加说明」——内核对同 thread 第二个 turn/start 本就是 steer 折叠（§1.1），岛端只需放开闸门并标注 UI 语义。
- **EventKitHTTPServer.island**：skill revision 卡路由到前台会话。
- **EOF/崩溃**：per-session 置 `disconnected`（chip 红点 + 通知），切回时走 resume 自愈；不影响其他会话。

---

## 6. 提醒系统

事件 × 信号矩阵（后台会话 = 非前台会话，或 app 不活跃）：

| 事件 | 前台会话（现行为不变） | 后台会话（新增） |
|---|---|---|
| turn 完成 | done 音效 | chip/pill 未读点 + 系统通知「〈会话名〉已完成」+ done 音（可关） |
| 需审批 | 卡片直弹 + approval 音 | 橙点慢闪 + 通知「〈会话名〉等你确认：〈命令摘要〉」+ approval 音 |
| 需回答 | 卡片直弹 + approval 音 | 同上（文案「等你回答」） |
| 错误 | error 音 + 气泡 | 红点 + 通知「〈会话名〉出错」 |

**NotificationManager 改造点**（现有代码已真发通知，只补身份三件套）：
1. `post()` 加参：会话标题进 `title`、`userInfo["sessionID"]`、`threadIdentifier = sessionID`（同会话通知在通知中心堆叠）。
2. 实现 `didReceive` 点击跳转：激活 app → 展开岛 → `activeSession = 对应会话`（会话已关则打开选择器定位到该条）。
3. 门控从 `!NSApp.isActive` 扩为 `会话非前台 ∨ app 不活跃`——**app 在前台但用户正看别的会话时也该收到提醒**。（P3 首版曾按括注里的保守做法「仍用原门控、靠岛内点位覆盖」落地，2026-07-28 用户实测后推翻，见 P3 行。）

**声音策略**：后台会话默认只保留 done + approval 两类、且沿用 per-event 开关；音效设置加一行「后台会话提示音」总闸。同刻多会话同类事件不叠播（50ms 内去重）。

注意：通知授权「按进程冻结」的坑已由权限面板的 requestAuthorization 握手 + 一键重启解决（`docs/permissions-panel-auth-flow.md`），本功能直接受益，无新增授权工作。

---

## 7. 分期落地

> 顺序调整（用户 2026-07-24 拍板）：**功能先行**——P0/P1/未读标记先实现；P2 新 UI 出 mockup 等拍板后落地；P3/P4 随后。
>
> **实施状态（2026-07-24，已实现未 commit）**：P0+P1+未读蓝点全部落地，57 测试全绿（52 旧 + 5 新 `MultiSessionTests`）、SELFCHECK 14 项 ALL PASS。
> - 新文件：`Model/ChatSession.swift`（会话状态容器）、`Model/IslandViewModel+Sessions.swift`（新建/切换/关闭/恢复去重/上限回收）、`Model/IslandViewModel+Slash.swift`、`Model/IslandViewModel+Teach.swift`（拆分）、`Support/SessionReadMarks.swift`（未读水位）、`Tests/WaislandTests/MultiSessionTests.swift`。
> - 主要改动：IslandViewModel 1152→854 行（会话状态全转发 `activeChat`，读写入口 `vm.isBusy`/`vm.agent`… 保形）；IslandWindowController 布局 sink 随 `$activeChat` 重挂；`newConversation`=切新会话不打断旧 turn；`importSession`/`resumeSession` 命中活动会话直接切换；CU 互斥闸（`computerLeaseHolder`+bypass 档 submit 拦截）；AppDelegate 退出关全部会话。
> - **P2 已按拍板落地（2026-07-24 第二批）**：用户定稿 **A（会话条独立行）+ D（pill 点列贴眼）**，状态色照图例、绿蓝点保持分工。已实现：`Views/SessionStrip.swift`（SessionStateDot 三态动效 / chips 切换·关闭·新建 / 设置页两张动态预览卡）；ExpandedView 标题栏下挂会话条（单会话或开关关时不挂载）；CollapsedPill 右翼点列——**D 的物理落法=点列贴眼正下方纵排**（右翼默认 30pt，水平排放不下 20pt 眼+点列；想水平排需在 显示▸尺寸 加宽右翼），睁眼语义升级为「任一会话在忙」；窗口高度公式加 `hasSessionStrip`（`Layout.sessionStripHeight`=28，targetFrame 同源）；**设置 ▸ 显示 新增「多会话」节**：两开关默认开（`island.sessionStrip` / `island.pillSessionDots`）+ 动态效果预览。SELFCHECK 扩到 16 项（会话条增高 184、开关关回落 156、覆盖层叠加 424）ALL PASS；新增 `multi-session.png` 快照场景；57 测试全绿。
> - 踩坑记录：SELFCHECK 卡死=新会话建 bridge 触发 `ProviderSecret.apiKey()` 查钥匙串（未签名二进制弹授权框无人点，Secrets.swift 已知坑）→ 自检与测试补 `KeychainStore.bypass = true`。

| 期 | 内容 | 验证 |
|---|---|---|
| **P0 · 状态搬家**（纯重构，行为零变化） | 抽取 ChatSession；VM 恒持有恰好 1 个会话；视图取值改经 `activeSession` 转发；文件拆分 | 全部现有测试绿（重点 ProviderReconfigurationTests 的 bridge 生命周期假设、TranscriptStoreTests 实例化方式）；SELFCHECK/SNAPSHOT；用户手测单会话全流程无感 |
| **P1 · 并行骨架**（含 §4.4 未读蓝点） | 多 ChatSession 并存；新建/切换/关闭；切换不打断在飞 turn；resume 进新槽；上限 3；**CU 互斥简版**；composer/权限/plan 路由前台；**/resume 与设置会话列表蓝色未读点** | 两个会话同时跑长任务：各自流不串台（墓碑逐会话）、切换往返 transcript 完整、interrupt 只停目标会话；未读点随查看消失 |
| **P2 · UI 显示**（**mockup 拍板后落地**） | 会话条 chips + 状态点；pill 点列 + PixelEye 新语义；单会话时会话条隐藏；picker 新语义 | 先交 `docs/mockups/multi-session.html` 拍板；落地后 SNAPSHOT 逐状态截图；用户手测（UI 惯例：重打包重启后手测） |
| **P3 · 提醒**（**已实现 2026-07-24，待手测**） | ①通知会话身份：多会话时标题带会话名（「查竞品」已完成）、`threadIdentifier` 按会话堆叠、userInfo 带线程 id ②点击通知跳转：激活 → 展开 → 切到对应会话（已回收的按线程 id 从磁盘恢复，兜底开选择器；`revealSession`）③后台会话音效总闸（声音▸提示音「后台会话提示音」默认开）④同类音效 50ms 去重（两会话同刻完成只响一声）。⑤**门控已按 §6 原提法扩为 `会话非前台 ∨ app 不活跃`（2026-07-28 修正，待手测）**：首版保留 `!NSApp.isActive` 想靠岛内点位覆盖，实测下来是缺陷——⌥Space 唤起岛会 `NSApp.activate`（`IslandWindowController.summon`）使 `isActive` 恒真，「开着岛跑并行会话」这一多会话主场景被整条掐掉，后台会话完成毫无系统通知。四路 `notify*` 加 `sessionIsBackground:` 参（调用点传 `activeChat !== chat`），前台会话仍不打扰；不会双响，芯片音与通知声由 `chime(for:)` 去重。设置▸通知的开关文案同步改为「仅在你没看着时提醒」 | 后台会话触发四类事件逐一验证通知/跳转/去重；**开着岛让后台会话跑完 → 应收到「〈会话名〉已完成」横幅**；前台会话跑完（岛在眼前）→ 不弹 |
| **P4 · 护栏打磨**（空闲回收**已实现 2026-07-24；2026-07-28 按用户拍板改为直接掐断**） | ✅空闲回收：后台空闲 >15 分钟（`idleReapTimeout`，设置可调）→ **`closeSession` 整个关掉**（停子进程 + 移出 `chatSessions` + 释放 transcript，chip / pill 点同时消失，会话条只剩一个会话时整行收起）；要回去从 `/resume` 恢复（盘上 rollout）。豁免：有未发草稿的会话不回收。AppDelegate 每分钟驱动 `reapIdleSessions`（超时可注入，回归测试传 0）。**2026-07-24 那版的挂起/唤醒（`isSuspended`/`suspendedThreadID`/`wakeIfSuspended`/描边状态点/「唤醒会话…」文案/submit 挂起守卫）已整体删除**——回收即关闭，无中间态，代码比原方案更少。✅用量按会话归因（`3ff3a5a`）：bridge 记账带 threadId → UsageTracker 按 (天×会话) 桶（31 天裁剪），用量页「按会话（本周）」降序列表（正式名/尾 8 位回退，超 8 行折叠合计）。未做（后续按需）：RSS 实测定上限默认值（debug 档 helper 磁盘 429M，运行 RSS 待真实负载下 `ps -o rss` 实测落档）；steer 追加说明（需先实测内核对折叠 turn 的响应 id 语义，勿直接放开 submit——bridge 单 activeTurn 会被新流覆盖）；断线自愈打磨 | 空闲到点→会话被掐断且不误伤带草稿的会话（`testIdleBackgroundSessionIsReaped`）+ SELFCHECK「会话条随之收起」；3 会话满载 RSS 数据落档 |

P0 单独成 commit（可回退线）；P1 起每期结束按惯例重打包给用户手测。

---

## 8. 风险与开放问题

### 8.0 已修复的实战 bug（2026-07-24 首次双会话手测）

**症状**：两个会话并行，第一个完成后第二个永卡「思考中…」，状态不再变化；岛主进程 CPU ~56%（busy 恒真让 PixelLogo 20fps 常转，是果不是因）。
**取证链**：第二个会话 rollout 里 `task_complete` 已正常落盘（内核清白）→ 岛进程采样发现唯一一条 `com.apple.Foundation.AsyncBytesIOActorQueue` 串行队列，栈在 `NSFileHandle.AsyncBytes.Iterator`。
**根因**：`startReader` 用 `FileHandle.bytes.lines`——Foundation 的 AsyncBytes 所有实例**共享一个全局串行 IOActor**，且对管道做阻塞 `read()`。单会话时代一个 reader 独占无碍；双会话并存时，先完成的会话其管道静默、阻塞读把全局队列永久占死，另一会话已到达的 `turn/completed` 永远读不到。Echo 桥测试与 SELFCHECK 都不经 FileHandle，故此前测不出。
**修复**：reader 改 `readabilityHandler`（每个 FileHandle 独立回调队列 + 手工按 `\n` 切行缓冲）；`readerTask` 字段换成 `stdoutHandle`（shutdown/回滚/EOF 兜底同步改摘 handler）。
**回归**：`BridgeReaderConcurrencyTests`——双 bridge 接假 app-server，b1 完成空闲后 b2 必须收到 `.done`（并回访 b1）。**反证已做**：临时换回 `bytes.lines` 跑该测试，精确复现「b1 过、b2 超时」后恢复。58 测试全绿。
**附带教训**：测试 fixture 的 shell 匹配要防 `JSONSerialization` 的 `\/` 转义（`"turn\/start"` 匹配不上 `"turn/start"`）。

- **P0 重构面大**：VM 1152 行大搬家是全计划最险一步——必须零功能变化、测试先行，禁与 P1 混做。
- **多进程 RSS 未实测**：上限默认值（3）待 P1 前实测修正；release helper 磁盘 ~148M，运行 RSS 未知。
- **长 transcript 切换渲染**：有掉帧前科（详见 island-transcript-scroll-perf 记忆）。切换走一次性整体替换（importSession 现路径），不做增量合并；若实测慢，后台会话保留「挂起渲染树」是备选（先不做）。
- **审批长挂 = turn 长阻塞**：接受，由提醒层兜底；坚决不做超时自动决策。
- **测试冲击**：ProviderReconfigurationTests 需按「reconfigure 作用于单个 ChatSession」改写断言；新增测试 = 双会话并行流隔离、切换不打断、CU 互斥、挂起恢复。
- **开放（默认不做，YAGNI）**：分屏同看两个 transcript（680pt 不够且无诉求）；跨会话拖拽消息；单进程多路复用（§2 的 A 路线）；Dock badge 计数（pill 点列已覆盖，除非用户要）。

---

## 9. 空会话不再堆积（2026-08-05，doing：待真机手测）

**症状**（用户实拍会话条）：`[新会话] [我的飞书文档当前…] [新会话(前台)] [+]` —— 最左侧那个「新会话」
从没用过却一直占着 chip。

**成因**：`/resume` 恢复历史会话走 `importSession` → `makeSession()` 开新槽 → `switchTo(新槽)`，
被切走的那个空白会话谁也不负责关；`reapIdleSessions` 要等 15 分钟（默认）才收，期间就这么挂着。
再点一次「+」就出现两个「新会话」。

**改动**：
- `ChatSession.isUnused`：空闲 + 一条消息没发 + 草稿为空 = 从没用过。
- `IslandViewModel.switchTo`：换完前台后，被切走的会话若 `isUnused` 就 `closeSession` 静默关掉。
  必须在 `activeChat = chat` 之后做，否则 `closeSession` 会走「关的是前台」分支。
- 豁免与 `reapIdleSessions` 同口径：**有未发草稿的空会话不关**（草稿只在内存，关掉找不回来）。
- 「+」本身无需改：`newConversation` 对空白前台会话本来就原地复用，不会造出第二个空会话。

**验证**：`MultiSessionTests.testUnusedSessionClosesWhenSwitchingAway` /
`testUnusedSessionWithDraftSurvivesSwitch`；`swift test` 97 项全绿。
待手测：`/resume` 切到历史会话后，原来那个「新会话」chip 应当消失。

完成时间：2026-08-05

**手测结论（2026-08-05）**：用户真机验过，空壳「新会话」chip 切走即消失，带草稿的空会话仍留着。§9 转 done。

---

## 10. 模型/强度/协议按会话隔离（2026-08-06，doing：待真机手测）

**症状**（bug-record「多会话的模型同步问题」）：在会话1 切模型 / effort / 协议，其它会话
跟着一起变，做不到会话间隔离。

**成因**（三处共用一份全局值）：
- `IslandViewModel.selectModel/selectEffort/selectWire` 只写 `UserDefaults`，没有会话维度。
- 岛上三个下拉（`ModelPickerPill`/`EffortPill`/`WirePill`）用 `@AppStorage` 直读同一批键，
  于是任一会话切换，所有会话的下拉显示同步跳变（**显示还会撒谎**：bridge 的 Config 是启动时
  的快照，别的会话其实仍跑旧模型）。
- `AppServerBridge.reply` 每轮从 `UserDefaults` 读 effort → 强度是**真串**：会话1 调成 low，
  会话2 下一轮也按 low 发。
- `applyAgentSettings` 用 `.devDefault()`（全局）重配置：会话B 只改协议，也会把会话A 选的
  模型一起灌进会话B。

**改动**：
- 新增 `ModelPosture{model, effort, wireApi}`（`SettingsStore.swift`）+ `template()`：
  设置页那份值 = **新会话模板**，不再是运行时唯一真相。
- `ChatSession.posture`：模型姿态与权限/计划模式同级，**会话作用域**；改强度即
  `agent.setEffort`（下一轮生效，不重启进程），改模型/协议由 `applyAgentSettings` 重启该会话内核。
- `AppServerBridge.Config.effort` + `setEffort`：turn 级 effort 改从**本 bridge 配置**取，
  不再读全局；`Config.apply(_:)` 把会话姿态叠到设置页那份配置上（含 Base URL 的 /v1↔/v1beta）。
- `IslandViewModel.sessionConfig(for:)`：重配置/换 bridge 一律走它，杜绝再取全局。
- 三个 `select*` 收敛到 `applyPosture`：写当前会话 + 同步模板（新会话继承最后一次选择）。
- 三个 pill 改读 `vm.posture`——显示从此等于该会话**真正在用**的模型/强度/协议。

**验证**：`MultiSessionTests.testModelPostureIsPerSession`（切换不串、下拉跟随前台会话、
新会话继承模板）；`swift test` 113 项全绿。
待手测：会话1 切模型/强度/协议后切到会话2，下拉应保持会话2 自己的选择，且回复行为不变。

完成时间：2026-08-06

**手测结论（2026-08-06）**：用户真机验过，会话间模型/强度/协议互不影响，下拉显示跟随前台会话。§10 转 done。
