# 「教我做」非 AX 视觉操作轨迹（重做 P2c）

> 把非 AX 应用（微信/QQ 等）的演示证据链，从「一张裁剪图 → 一个 OmniParser OCR 标签」重做成
> **「操作前后窗口关键帧 + 动作标注 → 多模态模型据图反推」**，对齐 Codex Computer Use 的真架构
> （录原始输入 + 每步窗口内容，元素语义**推迟到蒸馏期由 LLM 从视觉反推**、AX 无关）。

> **收尾状态（2026-07-11）**：Phase 1 ✅ 手测通过；Phase 2 **#1 SCK 缓冲**、**#2 前/后帧**（前一轮手测通过，
> **复核修改后待重测**）、**#3 键盘帧 = 跳过**、**#4 OmniParser 候选（可选开关，默认关）**、**#5 IME 成文 = 不做**。
> 已 `./build-app.sh release` 打包（最新内核）。都是 Swift + Python 改动、**零内核改动**（localImage 协议 6-11 就在）。
>
> **用户复核修 5 处（2026-07-11）**：① **停后建流复活** + ⑤ **建流任务缺代际校验**（旧任务恢复后清掉新录制的状态/
> 写回旧窗口流）→ 改**代际令牌** `generation`（start/stop/retarget 各 +1）+ 任务每次 await 后校验 `isCurrent(gen)`
> 才写回/清理，旧任务超越后自我作废（`running` 标志 + `retargetTask` 取消为辅）。② **SCK 按 pid 而非窗口定位**——
> 多窗口点另一窗口抓错图/红圈错位 → 改按**具体 windowID**（`windowAt` 据点找窗口，Keyframe/pendingAfter 贯穿
> windowID）。③ **滚动 after 串步**——改在 `flushScroll` 里**立即**抓（滚动 settle、下一动作未生效时）。④ **滚动
> OmniParser 恒取左上角**——scroll 没写 x/y → 写 `p.at.x/y`。副带删死代码 `pidAt/focusedWindowBounds`。

## 为什么重做（诊断）

P2c 的病不是 OmniParser 识别不准，而是**证据链设计错了**：把一段视觉操作压成「一个局部截图 →
一个字符串标签」。而且更直接的一层——**截图从没作为多模态输入交给模型**：`finishTeach` 只发文字
prompt，图先被 OmniParser 压成一个标签，模型从未看过原图。稀疏 UI 上点击点常落在 OCR 框间隙 →
挑到「～」时间戳/相邻行，是 OCR 的硬上限。

非 AX 应用真正需要的是 **S0 →(动作)→ S1**：在哪个 app/窗口、点击前界面、在哪做了什么、动作后界面
如何变化。这些只有让**多模态模型看到标注好的窗口画面**才判得了（图标/画布/多个同名/拖拽滚动意图/
完成验证，OCR 标签一个都给不了）。

## 架构（复用当前会话模型，分两阶段）

```
CGEvent 原始动作
  + 窗口关键帧（操作前 before 态）
  + 动作视觉标注（红圈=点击点 / 箭头=拖拽·滚动方向）
→ localImage 多模态蒸馏（文字步骤 + 关键帧图交错喂给会话模型）
→ 逐步择优技能
```

**职责拆分**（避免把帧捕获/标注/协议堆进 RecordingService）：
- `RecordingService`：只记输入动作 + 时序；无 AX 锚的动作触发抓帧、把 `frame` 相对路径记进事件。
- `VisualRecordingSession`：抓前台窗口整窗原图（Phase 1 同步；Phase 2 换 SCK 最近帧缓冲）。
- `VisualTraceRenderer`：在关键帧上画点击点/拖拽箭头/滚动方向，降采样 ≤1600px，落 `frames/step-NNN.png`。
- `teach.py prompt`：输出**结构化 segments**（JSON：导语 + 交错的「步骤文字 / 关键帧图」）。
- `TeachTurnBuilder`（Swift）：把 segments 的 image 相对路径解析成绝对 `localImage`，组成 agent 输入。
- `AgentBridge.reply(inputItems:)` / `AppServerBridge`：turn/start 的 `input` 支持 `{"type":"localImage","path"}`。

**协议链路（已验证，纯 Swift 接线、零内核改动）**：内核 V2 `UserInput::LocalImage { path }`
（`wai/app-server-protocol/src/protocol/v2/turn.rs`，`rename_all=camelCase` → 线上 `{"type":"localImage","path"}`），
核心层序列化时**自动转 base64 data URL**。Island 原本只发 `[{"type":"text"}]`（`AppServerBridge.swift`），
现扩成 text + localImage 交错。

## Phase 1（已实现，🚧 待手测）—— 证明模型读得懂视觉轨迹

- 协议边界：`AgentInputItem`（text/localImage）+ `reply(inputItems:)`，AppServerBridge 发结构化 input。
- 关键帧：**动作发生的当下同步**抓整窗（`CGWindowListCreateImage`）拿 before 态——同步是硬要求，
  异步抓到时界面已被这次动作改掉（旧裁剪图的真 bug）。只对**无 AX 锚**（非 AX 应用）的动作抓
  （AX 富的有干净语义锚，不需要看图；也省隐私/体积/速度）。
  - **before 态如何保证**：tap 回调（`recordingTapCallback`）里用 `MainActor.assumeIsolated` **同步**
    跑 `record()`（tap 装在主 runloop、回调本就在主线程），在 `return`（放行事件给 app）**之前**就抓完帧。
    早期版本用 `Task { @MainActor }` 异步跳转 + 立即 return，app 可能先处理点击、界面变了才抓图 → before
    帧失真、密集滚动还积压 Task；已改为同步捕获（复核 P1 阻断修复）。
- 标注 + 落盘：红圈/箭头标操作点，降采样落 `frames/step-NNN.png`。**同步落盘 = 蒸馏读图时一定在盘上**，
  彻底消掉旧裁剪图那套异步竞态（`cropProcs`/`awaitCropsSettled`/批次隔离全部删除）。
- 蒸馏：`teach.py prompt` 输出 segments，弱 AX 步文字指向所附关键帧「据图判断这是什么」；
  `TeachTurnBuilder` 组成多模态 turn，模型**亲眼看**非 AX 操作。OmniParser **移出蒸馏路径**
  （Phase 1 用关键帧喂模型；OmniParser 保留为回放期定位辅助，在 Rust `omniparser.rs` 侧）。
- 不在图上标步骤号：关键帧序 ≠ 轨迹步号（轨迹还数 AX 富步/合并输入），标了会对不上；图与步骤的
  关联由**交错**（图紧跟其步骤文字）保证。

**Phase 1 取舍/已知点**：
- 同步抓整窗在 listen-only tap 回调里有 ~几十~上百 ms 微阻塞（每手势仅一次、只在无 AX 锚动作触发、
  录制是人节奏，远低于 tap 超时且有 reEnable 兜底）；Phase 2 SCK「最近帧缓冲」读缓冲零阻塞、消除它。
- `CGWindowListCreateImage` 在 macOS 14 已弃用（仍可用，编译告警一条），Phase 2 换 SCK。
- **只标鼠标/滚动动作**：非 AX 应用的**纯键盘输入**（焦点已在输入框、录制开始就直接打字）无视觉帧——
  打字无屏幕落点、非 AX 下也拿不到焦点位置。打字后接着的操作有前一次点击帧作上下文；「无前置点击的
  纯输入」是边界情况，明确留 Phase 2（据前一帧/输入区视觉定位补）。
- 图上**不标步骤号**（关键帧序 ≠ 轨迹步号），故蒸馏 prompt 也只说「红圈=点击点、箭头=方向」+「每张图
  紧跟其步骤文字」，不提编号——渲染与 prompt 已对齐（复核 P2 修复）。
- **隐私**：整窗关键帧只在非 AX 应用的动作上抓；复用会话模型意味着这些图会随蒸馏 turn 发给会话模型
  （可能远程网关）——已与用户确认「复用当前会话模型」，接受这一取舍；已降采样压像素量。
- 只抓「操作前」帧（每个动作前 = 上个动作后，天然给出 run 内状态变化）；显式「最后一帧 after」+
  「前后成对」留 Phase 2。

## Phase 2 —— 补正确性

### #1 SCK 最近帧缓冲 ✅（已实现，🚧 待手测）

`VisualRecordingSession` 从无状态 enum 改写成**有状态会话类**（`@MainActor`）：
- **窗口级 SCStream**：录制期常驻一条**前台窗口**的 `SCContentFilter(desktopIndependentWindow:)` 捕获流，
  `FrameSink`（`SCStreamOutput`）在 SCK 队列上只留**最新一帧**的 `CVPixelBuffer`（锁保护，不在此转换——
  省 12fps 连续转换的 CPU，转换延后到读帧时按需做）。
- **读帧即时**：`latestFrame(windowID:bounds:)` 读缓冲 + `CIContext.createCGImage` 转换（主线程 ~几 ms，远低于
  旧 `CGWindowListCreateImage` 的 ~几十~百 ms），**不再同步阻塞**。
- **跟随具体窗口（windowID，非 pid）**：`start()` 预热对准前台窗口；读帧发现 **windowID 不匹配** → **懒重定向**
  （异步 `SCShareableContent` 按 **windowID** 选窗 → 重建流，下次即热）。抓帧目标 = **点击点所在窗口**
  （`windowAt` 据点用 CGWindowList 找含点、layer0、非自身的最上层窗口 → id+bounds+pid）——多窗口应用才不错位。
- **代际令牌防复活/写回**：`start/stop/retarget` 各 `generation += 1`；建流任务捕获自己的 `gen`，每次 await 后
  校验 `isCurrent(gen)`（gen 未被超越且仍 running）才写回流/句柄——旧任务被停/重启/切窗超越后恢复即自我作废。
- **保证不丢帧**（硬要求）：流未热的空档 → 本次一次性**同步兜底** `CGWindowListCreateImage`（仅空档偶发，稳态全 SCK）。
- 帧率/尺寸配低（12fps、宽≤1800px×2）省 CPU/内存；`showsCursor=false`；`queueDepth=3`。

**手测结论/已知点**：① **帧朝向 ✅**、② **红圈精度 ✅**（网易云手测：正、红圈精准落「取消」按钮）；
③ **录制中途 resize 窗口**——`cfg` 尺寸建流时定死，resize 后映射会畸变（到下次切窗重定向才恢复，边界情况）；
④ 稳态不卡。SCK 需 Screen Recording TCC（app 已有）。**复核修 windowID/代际令牌后待重测多窗口 + 停后不再捕获。**

### #2 前/后状态对 ✅（实现，复核修改后待重测）

每个弱 AX 动作除「操作前」标注帧外，再存一张**「操作后」结果帧**，让模型看清「这步→屏幕变成什么」
（懂这步**做成了什么**、并写出**完成验证**步）。**同步实现，避开异步生命周期纠缠**：
- `renderKeyframe` 渲染 before 帧时登记 `pendingAfter=(被点**窗口** windowID+bounds, step-<n>-after.png)`。
- **下一个事件**到来时（`record()` 顶部 `captureAfterIfPending()`，此刻界面已 settle）对准**同一 windowID**
  从 SCK 缓冲**即时读**、**无标记** `renderPlain` 落盘；最后一个动作的 after 在 `flushPending()`（stop 时）抓。
- **滚动例外**：滚动的 after 在 `flushScroll` 里 emit 后**立即**抓（flushScroll 总在下一动作放行前调，此刻滚动
  settle、下一动作未生效）——否则延到"下一个事件"会与紧随的点击结果**串步**。
- 读 after 用 `latestFrame(windowID:,retarget:false)`：只读该历史窗口、**不把流拽走**（防抖动）；冷则同步兜底。
  读不到就不写，`frame_after` 指向的空文件被 `TeachTurnBuilder.fileExists` 跳过（graceful）。
- 事件加 `frame_after` 字段；`teach.py` 在 before 图后接「↳ 操作后」文字 + after 图；`frame_note` 说明前/后两图用途。
- **全同步、无异步竞态**：所有 after 帧在 stop 前落盘，蒸馏读时一定在盘上。

**已知点**：after 帧在「下一个事件」时抓（人操作节奏下 ≥ settle 时间，通常够；若两个弱 AX 动作 <~300ms
连发则 after 可能略早）；每个弱 AX 动作现在 before+after 两张图（token/隐私翻倍——属"安全"层，用户明确先完整
再安全）。
### #3 非 AX 键盘输入视觉帧（跳过）

用户判断：演示里打字前通常先点了输入框（有前置点击帧作上下文），"无前置点击的纯输入"是边界情况、收益有限，**跳过**。留作将来需要时再补（据前一帧或输入区视觉定位补一张「在此输入」标注帧）。

### #4 OmniParser 候选标签文字辅助 ✅（已实现，🚧 待手测）

Phase 1 把 OmniParser 从蒸馏路径整个拿掉（模型直接看图反推）。#4 把它**降级为副手**请回来：模型仍**主要靠看图**，OmniParser 只提供**点击点附近的候选文字标签**作文字提示——给模型精确 OCR 文本锚 + 与**回放期同一个 OmniParser** 的标签对齐（"在你回放的同一空间锚定"）。
- **不再像旧 P2c 赌单个标签**（那是天花板根源），而是给**候选集**（离点击点最近的 ≤8 个有文字标签）。
- 需事件带 `win=[x,y,w,h]`（窗口屏幕矩形）把点击点映射进帧的归一化坐标做近邻——Swift 侧 `axObj`/scroll 存 `win`。
- `teach.py`：`_omni_boxes`（POST 帧，防御式解析）+ `_nearby_labels`（近邻排序、去重、capped）；`build_steps` 对每个弱 AX 帧跑一次，`cmd_prompt` 在 before 图后插一行「🔎 …」文字提示。全 best-effort（sidecar 关/连不上/畸形 → 空提示，不崩不阻断）。
- OmniParser 跑在**已标注**帧上（红圈是空心环，实测不挡周围文字 OCR；84 框/全窗 → 近邻过滤才不噪）。
- 需 OmniParser sidecar 在跑（`127.0.0.1:8791`）；每弱 AX 帧一次 POST（~0.7-1.5s），几步演示加几秒到蒸馏，可接受。

**可选开关（设置 ▸ Computer Use ▸ 教我做）**：`teachOmniHintEnabled`（默认**关**——可选/锦上添花）+ `teachOmniHintCount`（候选数量阈值，默认 8，范围 3-16）。经 env（`WAI_TEACH_OMNI_HINT`/`_K`/`WAI_OMNIPARSER_URL`）传给 teach.py。

**距离闸 + OCR 覆盖发现（重要）**：加 `_HINT_MAX_DIST=0.35`——只留点击点**归一化距离 ≤0.35** 的候选，远的丢（**宁可空提示也不塞无关噪声**）。起因：实测 OmniParser（macOS Vision OCR）在复杂 Electron UI（网易云）上**覆盖很不全**——一张全窗只 OCR 出 ~6 个文字框、全在下半部（播放器+推荐歌单标题），顶部 nav/搜索/侧栏文字**根本没识别**。所以点击点在顶部搜索区时附近无 OCR 文字 → 不设距离闸会把下半部远处文字当"近邻"塞进来 = 噪声。**这也说明 #4 的实际价值受 OmniParser OCR 覆盖限制**：只在点击点附近确有被 OCR 到的文字时才给候选，否则空。默认关是对的——用户按自己 app 的 OCR 覆盖情况决定开不开。

### #5 IME 成文捕获（待做）

中文经输入法现只抓到拼音（keydown）。AX 应用可读焦点元素 AXValue；非 AX 应用可 OCR 输入区取成文。价值偏低（`message` 已参数化兜住）。

## 手测清单（Phase 1）

1. 重启 `build/Waisland.app`。
2. `/teach 使用微信发送消息` → 在微信里点几下、发条消息 → 完成。
3. 查 `~/.wai/recordings/<id>/frames/*.png`：应有标注关键帧（红圈在点击点）。
4. 看岛里蒸馏那轮：模型是否**收到并看懂**了关键帧（回复里能否描述「点了微信搜索框/某会话」等据图才知道的事），
   产出的技能对非 AX 步是否是**语义锚**而非坐标。
5. 反向：纯 AX 应用（访达/备忘录）演示 → 不应生成 frames（AX 富不抓图），技能照旧。
