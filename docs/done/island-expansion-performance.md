# 岛展开动画性能架构

- 状态：done
- 立项日期：2026-08-10
- 改动日期：2026-08-23

## 问题根因

旧生产路径只有一个随 `NSPanel` 自动缩放的 `NSHostingView`。窗口在 0.34 秒内逐帧改变宽度时，
SwiftUI 会把新的宽度继续传给会话区；可见 Markdown 的 `NSTextView` 随后同步执行 TextKit 断行和
`ensureLayout`。长会话尤其是超长末条回复会直接占用动画主线程帧预算。

## 当前结构

生产窗口改为以下职责分层：

```text
IslandPanel
└── IslandContentView
    ├── CALayer 黑色外壳 + CAShapeLayer 裁剪
    ├── collapsedHost
    └── expandedHost（始终为最终 680pt 宽）
```

- `IslandContentView` 维护两棵独立 SwiftUI Host；窗口动画只改变父容器可见范围。
- `IslandTransitionCoordinator` 统一管理 frame 动画、正文显隐、焦点和快速反向。
- `IslandTransitionState` 使用 generation token 拒绝过期 completion。
- 转场开始立即隐藏两棵内容 Host，只显示轻量黑色外壳。
- 外壳动画完成后才用最终尺寸透明布局正文；冷缓存也不会阻塞首帧或进入动画计时窗。
- 展开 frame 落稳后才显示正文并显式聚焦输入框。
- 收起开始先隐藏正文并释放 first responder，再缩小窗口。
- 展开 Host 的宽度在 collapsed、expanding、expanded、collapsing 全阶段保持 680pt。

## 会话渲染边界

- 消息从 `IslandViewModel` 的巨型 `ObservableObject` 中拆到独立 `TranscriptStore`。
- `TranscriptSection` 只观察历史数组结构，输入、语音、技能等更新不再让长列表重算。
- `ChatMessage` 是逐行可观察对象；token 只更新当前回复行，不再复制或发布完整消息数组。
- 历史数组、单条消息和流式滚动 revision 分属三个观察边界。
- assistant 的反馈 intent 在实时消息创建或历史解析时一次固化。
- 渲染期不再构建全量 `intentMap`。
- 流式回复仍按既有 80ms 文本冲刷和 100ms 滚动跟随节流执行。

## 性能不变量

以下条件属于结构约束，后续修改不能破坏：

1. 生产路径不得重新改回单个随 Panel 宽度缩放的 `NSHostingView`。
2. `expandedHost.frame.width` 在所有转场阶段必须等于 `Layout.expandedWidth`。
3. 窗口转场期间不得显示或命中展开正文。
4. 转场期间 Markdown attributed-string 重建与 TextKit 同步布局次数都必须为 0。
5. 焦点只在展开 completion 后显式交给 `SubmittableTextView`。
6. 反馈 intent 不得在 SwiftUI `body` 中从完整消息数组回溯计算。

## 验证

运行单元测试：

```bash
env HOME=/tmp/wai-test-home \
CLANG_MODULE_CACHE_PATH=/tmp/wai-clang-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/wai-swiftpm-cache \
swift test --disable-sandbox
```

运行真实 AppKit 布局自检：

```bash
WAI_SELFCHECK=1 .build/debug/Waisland
```

自检会阻断以下回归：

- 收束/展开最终尺寸错误；
- phase 没有同步落稳；
- collapsed 状态下展开 Host 不再保持 680pt；
- 24 个强制中间 frame 的模拟转场中出现 Markdown 重建或同步布局。

绝对帧时长仍应使用 Release 构建配合 Instruments 的 Animation Hitches、SwiftUI、Time Profiler
和 Core Animation 进行真机验证。

---

## 追加：转场瞬时提交必须抢得过在飞动画（2026-08-10）

### 现象

设置 ▸ 会话 点「导入岛」后，岛的收束胶囊与展开态同框：窗口已是展开尺寸（一大片纯黑），
里面画的却是收束胶囊（`docs/bug-record/image-3.png`）。

### 两个成因（都已实测定位）

1. **窗口层**：`animateFrame` 的瞬时分支用裸 `panel.setFrame` 提交 frame。AppKit 的
   `animator().setFrame` 动画**不会**被裸 `setFrame` 终止——旧动画继续把窗口拖向旧目标，
   于是窗口停在展开尺寸，而内容早已按新目标切回收束胶囊。离屏探针实测三态：
   - 在飞动画 + 裸 `setFrame` → 窗口最终落在**旧动画的目标**（错位由此产生）；
   - 在飞动画 + **零时长 `animator().setFrame`** → 同步生效并接管旧动画；
   - 无动画在飞时零时长 animator 也同步生效，`settle()`/自检的即时断言不受影响。
2. **焦点层**：`SettingsWindowController.close()` 关窗会触发 `willClose` 里的
   `NSApp.setActivationPolicy(.accessory)` → app 失活 → 岛面板失 key。岛的「失焦即收起」
   判据（`keyWindow == nil && !NSApp.isActive`）把这次自家造成的失活当成用户走焦，
   在展开动画刚起步的一两拍内发出 `collapse()`，正好落进上面那个临界区。
   离屏探针实测确认：`makeKeyAndOrderFront` 能让岛面板从设置窗手里拿到 key（`IslandPanel`
   覆写了 `canBecomeKey`），关设置窗后判定读到的正是 `keyWindow=nil / isActive=false`。

### 改动

- `IslandTransitionCoordinator.commitFrame(_:)`：所有瞬时 frame 提交（`animateFrame`
  瞬时分支、动画 completion 的落定、`settle`）统一走零时长 animator，旧动画必被接管。
- `SettingsWindowController.close()` 先发 `.settingsWindowWillCloseForIsland`；
  `IslandWindowController` 收到即打 1 秒有效期的让位标记。
- 失 key 处置抽成 `handleFocusLoss(keyWindow:appActive:)`（焦点状态注入，自检可直接驱动）：
  处在让位期内不收岛，反而把 key 抢回岛，用户导入后可以直接接着打字；标记一次性，用完即清，
  其余失焦路径判据不变。
- `IslandContentView.visibleStableMode` 暴露当前露出的稳定态内容，供自检断言几何与内容同态。

### 新增不变量

7. 任何瞬时 frame 提交都不得用裸 `panel.setFrame`（会被在飞动画覆盖）。
8. 窗口几何与露出的内容必须同态：收束尺寸配收束胶囊，展开尺寸配展开正文。
9. 设置窗为让位给岛而程序化关闭所引发的失 key，不得收起刚展开的岛。

### 验证（2026-08-10）

`WAI_SELFCHECK=1 .build/debug/Waisland` 新增 5 条断言，全部 PASS，且逐条验证过是"活的"
（把对应修复回退后必 FAIL）：

- `expand interrupted by collapse → stays collapsed` / `→ collapsed content`：
  展开动画刚起步即被收回。回退 `commitFrame` 后稳定复现 `got 680×156, want 421×40`
  且内容为收束态——正是用户截图里的同框错位。
- `settings handoff → island stays expanded` / `→ expanded content`：
  让位标记生效时不收岛。回退让位判定后必 FAIL（岛被收回 421×40）。
- `plain focus loss → collapses`：同样的失焦但没有让位标记，照常收起（豁免只挡这一次）。

`swift test` 127 例全通过。真机手测（设置 ▸ 会话 ▸ 导入岛）由开发者打包后确认。

---

## 追加：「导入岛」点完的空白（2026-08-10）

### 现象与测量

点「导入岛」后要等约 1 秒才发生后续动作。分段测量（同一台机、404 份 rollout）：

| 阶段 | 耗时 |
| --- | --- |
| `SessionStore.transcript` 全量解析（446KB / 15 条消息） | 16–21ms |
| `ChatSession` + `AppServerBridge` 构造 | 0ms |
| 起 app-server 子进程 + `initialize` 握手 + `thread/resume` | 首次 1866ms，之后 502–591ms |
| 仅 `thread/resume`（进程已在跑） | 3–4ms |

结论：空白**全部**来自起内核子进程与握手（147MB helper，首次还要页入），`thread/resume`
本身可以忽略。旧路径把它挡在 `switchTo` + `expand` 之前，用户就干等这一段。

### 改动

- `AppServerBridge.beginResume(id:)`：**同步**记下 `pendingResumeThreadID`（此后任何路径都
  不会误走 `thread/start` 新建线程），恢复本身丢进后台任务 `resumeWarmup`。
- `AppServerBridge.awaitResume()`：等那一个后台任务。`ensureThread` / `requireThread` 都先
  经它，**同一次恢复只发一遍 resume**；用 `try?` 等待——后台恢复失败不判本轮死刑，紧接着的
  `pendingResumeThreadID` 分支当场重试。
- `stopServer` 一并清 `resumeWarmup`（在飞的 RPC 已随 pending 被拒，任务不再有效）。
- `IslandViewModel.importSession` 不再 await 内核：填消息 → `beginResume` → `switchTo` →
  `expand` 一气呵成；另起一个任务只为等结果，失败时在岛内提示"再发一条会自动重试"。
- 导入失败的语义随之从"设置页行内红标"变成"岛内系统提示"——UI 已经切走，报错跟着用户走。

### 验证（2026-08-10）

- `beginResume` 返回耗时 0ms，且返回时 `currentThreadID` 已绑定到目标线程（不会误建新线程）。
- 两个并发 `awaitResume()`（导入方的错误监视 + 首个 turn）都正常返回，共用同一任务。
- 后台恢复 502–544ms 完成，与旧路径同量级——只是不再挡在 UI 前面。
- `WAI_SELFCHECK=1` 全绿；`swift test` 127 例全过。真机手测由开发者确认。

## 追加：展开后会话区一片空白（2026-08-21）

### 现象

岛展开后消息列表整块空白，其余一切正常——顶栏、输入框、底部工具栏、会话区底部分隔线、
右侧用户消息栅栏（照常画出三条刻度）都在。收起再展开无效，反复多次也无效；等模型继续
吐字同样无效；随便滚一下立刻全部恢复，之后保持正常。出现在两个时机：会话进行中打开岛，
以及一轮跑完岛自动展开。

### 排查（离屏探针，全部走真实 controller 与转场）

先排除的四类，均有实测：

- 转场没落稳、正文停在纯黑外壳：12 轮竞态里 `visibleStableMode` 始终是 expanded。
  且若真停在外壳，顶栏与输入框会一起消失，与截图不符。
- 滚动位置滚过了内容底部：各路径下 `documentVisibleRect.maxY - documentView.height`
  恒为 -1（贴底），SwiftUI 的越界钳制可靠。
- 收起期间流式导致的竞态：14 个 token、12 个不同展开相位全部正常贴底。
- 内容合法骤缩（换短会话 / 新建会话 / 流式后换会话）后位置不回收：实测位置正确回落。
- 长时间收起触发行回收：收起 21.5 秒后行视图数不变。

判定根因的两条决定性线索来自开发者：一轮结束自动展开同样中招，说明
`streaming.revision` 事件（以及它触发的 `scrollTo`）确实跑过但无效；反复收起展开无效，
说明 `prepareExpandedContent()` 的强制布局也无效。

### 根因

`ScrollViewProxy.scrollTo(id)` 需要目标行已经被 `LazyVStack` 实例化才能定位，一行都没有时
静默失败。收起期间会话区的行被整体卸载、内容高度塌回不足一屏，展开后 SwiftUI 不认为需要
重建，于是所有常规手段——强制布局、新消息、流式事件、再次转场——全部落空。滚轮是唯一
能直接驱动底层滚动视图重算可见范围、反过来逼界面重建行的路径。

栅栏刻度佐证：`resolveCurrentID` 走的是「内容高度 ≤ 视口高度」分支才会固定返回最后一条，
与截图里高亮落在最后一条一致；而刻度本身按消息数组绘制，不受行是否实例化影响，所以照常
画出三条。

行为什么会在收起期间被卸载没有实测坐实——离屏窗口的 `occlusionState` 恒为不可见，造不出
真机「岛缩回刘海→系统判定不可见→再展开」的那次翻转。推断是隐藏 Host 叠加窗口不可见后
资源被释放。

### 改动

- `IslandTransitionCoordinator` 的三处稳定态收尾（同步落稳、转场完成、转场重定向）合并为
  `revealStable(_:)`，展开时在露出正文并聚焦后广播 `.islandDidExpand`。
- `FenceGeometryStore` 记住最近一次「内容超过一屏」的高度与条数，并据此判定塌陷：条数没变
  而内容高度掉回不足一屏。换会话、新建会话属于条数变化的合法变短，不算塌陷。
- `ResponseArea` 收到展开广播后让一拍等布局落地，判定塌陷才递增重建代际、清空栅栏样本；
  代际挂在 ScrollView 的 `.id` 上，重建后 `defaultScrollAnchor(.bottom)` 自然落底。

刻意不做无条件重建：每次展开都重建会连带重置行内状态——步骤树的展开态与反馈按钮的
赞踩回显，代价比 bug 本身更烦人。

### 验证（2026-08-21）

- 塌陷判据 5 例单测全过（健康基准只在超过一屏时记录、塌陷识别、换短会话不误判、
  短会话无基准不误判、空会话不误判）。
- `WAI_SELFCHECK=1` 27 项全绿，转场收尾合并未破坏几何、阶段、内容显隐与焦点。
- 离屏探针：连续 4 轮收起/展开，会话区滚动视图实例始终不变（不误触发重建），
  展开广播每次都如期发出。
- 真机手测待开发者确认。判据：一轮跑完岛自动展开后不要滚动，消息应当直接就在。

## 追加：首轮修复未生效，判据订正（2026-08-21）

### 手测结果

开发者打包手测，现象照旧。新截图给出两条首轮没有的证据：

- 窗口最底部露出半行**带语法高亮的彩色文字**，顶栏中间另有一个孤立的「1」。彩色高亮只能来自
  Markdown 的 `NSTextView`——**行其实已经实例化了**，只是被摆到视口之外，而 AppKit 子视图不受
  SwiftUI 裁剪约束，于是从窗口边缘漏出来。
- 顶栏是「Wai for you」、发送键是可发送态，即 turn 已结束、岛自动展开后的稳定态。

所以首轮把根因写成「行被整体卸载」并不准确：**行在，是布局塌陷/错位**。`scrollTo` 依旧失败的
原因也随之改写——不是找不到锚点，而是内容高度已经不成立，滚不到任何地方。

### 判据错在哪

首轮判据要求 `healthyMessageCount == messageCount`，本意是避开换会话的合法变短。但真实场景
恰恰是「收起期间跑完一轮」——用户消息 + 回复至少让条数 +2，等号永远不成立，判据从未命中。

订正为：**条数只增不减（`messageCount >= healthyMessageCount`）且内容高度腰斩
（`contentHeight < healthyContentHeight / 2`）**。同会话的消息只增不减、内容高度只涨不缩，
缩水本身就是异常信号；换会话、新建会话、上下文压缩都会让条数掉下来，仍然被挡在门外。

### 现场诊断

加 `IslandExpandProbe` 临时写 `~/.wai/island/expand.log`，每次展开落稳后记两行：SwiftUI 侧的
判据输入与结论（条数、健康基准、容器/内容高度、是否判定塌陷、重建代际），AppKit 侧的真实几何
（Host 尺寸与显隐、滚动视图 clip/vis/doc、documentView 子视图数、各 NSTextView 的落点与首字）。
截图只能定性，这两行能直接答出「判据为什么没命中」以及「行到底被摆到了哪里」。定案后连同两处
调用一并删除。

### 验证（2026-08-21）

- 判据单测扩到 7 例，新增「收起期间跑完一轮后仍识别塌陷」与「内容照常增长不算塌陷」两例。
- `WAI_SELFCHECK=1` 全绿；`swift test` 242 例全过。
- 诊断落盘格式已实跑确认（两侧各一行，含 hidden 标记）。
- 待开发者重打包后复现一次，取 `~/.wai/island/expand.log` 定位。

## 追加：上一节的证据作废（2026-08-21）

上一节据以改写根因的两处「新证据」——顶栏中间的「1」与窗口底部那半行彩色文字——经开发者指出
**是另一个应用叠在岛上方的浮层**，不是岛自己的内容。由此得出的「行其实已实例化、是布局错位」
随之作废：行到底还在不在，目前仍未坐实。根因回到首轮判断（收起期间行被卸载 / 内容高度塌陷），
同样是推断。

另外那一轮开发者并未重新打包，所以首轮修复至今没有被验证过——「现象照旧」说的是旧包的表现。

判据订正与截图无关，是独立的逻辑错误，继续有效：`==` 要求收起前后条数一致，而收起期间跑完
一轮必然 +2，等号永远不成立。

下一步只等一件事：打新包、复现一次、取 `~/.wai/island/expand.log`。日志里的 `texts=` 与
`docSubviews=` 直接回答「行还在不在」，`content=` 与 `healthy(h=)` 直接回答判据卡在哪一项，
两个问题都不必再靠截图推断。

## 追加：日志证伪判据方向，改为强制重新出图（2026-08-21）

### 现场日志说了什么

开发者打包复现，`~/.wai/island/expand.log` 每次展开都是同一副样子（取其一）：

```text
swiftui msgs=4 healthy(count=4 h=810) container=180 content=810 offset=630 collapsed=false rebuild=0
appkit  clip=629x180 visY=630 visH=180 docH=810 texts=2 [y=-43 h=271 "我先核对当前安装与 np"]
```

`offset 630 + 视口 180 = 内容 810` 精确贴底；内容高度与健康基准一致；会话区那个 `NSTextView`
落在 y=-43、高 271，正好横跨视口。**几何全对，行也在**，`collapsed` 一次都没命中。

结论：既不是行被卸载，也不是布局塌陷或位置错位——**几何健康但画面没上像素**。前两版围绕
「内容高度塌陷」设的判据检测的是一个根本没发生的现象，方向作废。这也终于对上了「滚一下就回来」：
滚动逼滚动视图重新出图，而不是重新布局。

### 改动

展开落稳后延一拍无条件执行 `refreshTranscriptDisplay()`：整棵展开 Host 标脏，再让会话区滚动视图
微滚一格并滚回（`scroll(to:)` + `reflectScrolledClipView` 往返 1pt）。走的正是用户手动滚动那条
路径，不碰 SwiftUI 状态，因此没有重建那套副作用，也不需要任何判据。

条件重建作为兜底保留：判据在这批日志里从未命中，但它廉价且无害，等下一轮确认后再决定去留。

### 诊断补强

`IslandExpandProbe` 增加窗口真实合成画面的取样：`CGWindowListCreateImage` 抓岛窗口，统计会话区
那块的非黑像素占比（`ink=`）。刻意不用 `cacheDisplay`——后者会强制重绘，正好把要找的「没上像素」
抹掉。有了这一项，下一轮日志能自证黑屏：`ink=0%` 且几何正常，就锁死在合成层。

另记一处待观察：有两次 `appkit` 行没有配对的 `swiftui` 行，其中一次是空会话（会话区本就不渲染），
另一次会话区在却没记上，可能是广播发出时订阅尚未建立。重绘走 AppKit 直调，不受这条影响。

### 验证（2026-08-21）

- `WAI_SELFCHECK=1` 全绿；`swift test` 242 例全过。
- 诊断新字段已实跑；未签名 debug 二进制没有屏幕录制权限，`ink=n/a`，签名包里才有值。
- 待开发者重打包复现：若仍黑屏，看 `ink=` 是否为 0——为 0 则确认在合成层，重绘这条路也不够，
  需要动到 Host 的 layer 重建。

## 追加：判空信号定案——会话区一行都没 realize（2026-08-21）

### 抓到黑屏当场

```text
正常  texts=2 [y=-1 h=202 "我查 2026 年国科大"] [y=244 h=18 ""] ink=22%
黑屏  texts=1                                   [y=244 h=18 ""] ink=0%
      swiftui msgs=8 container=180 content=1586 offset=1405
```

`ink=0%` 确认是用户眼中的黑屏；同一刻**会话区的 NSTextView 整个不见了**，只剩输入框那个空的。
而几何依旧全对：内容 1586、偏移 1405、加视口 180 精确贴底。

**LazyVStack 报着 1586 的总高度，却一行都没 realize。** 内容高度是它早先量过的缓存值，
根本不能反映行在不在——前两版判据盯着这个数，自然一次都不命中。首轮「行被卸载」的判断是对的，
错的是拿几何去证它。

上一节加的微滚 `scroll(to:)` 同样无效：它只改 NSClipView 的 bounds，SwiftUI 的可见区间状态机
不吃这一套（用户手动滚动走的是事件链，不是这条）。

### 定案

- 判空信号换成 **AppKit 侧的实测**：会话区滚动视图的 documentView 子树里没有任何 NSTextView，
  而 documentView 高度又超过视口——内容明明超过一屏却一行没 realize，即空转。
- 处置换成 **SwiftUI 层重建**：窗口层查出空转就广播，会话区换 `.id` 整体重建。这是唯一能让
  LazyVStack 重新 realize 的手段。
- 被证伪的几何判据（`healthyContentHeight` / `healthyMessageCount` / `looksCollapsed`）连同
  其单测一并删除，不留死代码。微滚与标脏保留：无副作用，且对单纯的没上像素仍然有效。

### 验证（2026-08-21）

- 判空判据 4 例单测（超一屏且零文本视图 → 空转；有行不算；内容不足一屏不算；视口未布局不下结论）。
- `WAI_SELFCHECK=1` 全绿；`swift test` 239 例全过。
- 诊断新增 `check docTexts=… docH=… clipH=… blank=…` 一行，重建时另记 `swiftui rebuild → N`，
  下一轮日志可直接读出「是否判空、是否重建、重建后 ink 是否回来」。

## 追加：交付与探针拆除（2026-08-23）

开发者真机手测确认「展开后会话区一片空白」不再复现，本条交付归档。

拆除临时探针 `IslandExpandProbe` 与三处调用（展开自检、几何 dump、重建记录），
`~/.wai/island/expand.log` 不再写入；窗口截图取样（`CGWindowListCreateImage`）一并移除。
留在生产里的只有修复本身：

- `IslandContentView.transcriptLooksBlank(textViewCount:docHeight:clipHeight:)`——判空判据，
  纯函数、`nonisolated`，由单测覆盖。
- `IslandContentView.transcriptBlankCheck()`——展开后按判据实测会话区。
- `IslandContentView.refreshTranscriptDisplay()`——标脏 + 微滚往返，治单纯的没上像素。
- `IslandTransitionCoordinator.revealStable(_:)`——统一收尾，查出空转即广播
  `.islandTranscriptNeedsRebuild`。
- `ResponseArea`——收到广播换 `.id` 整体重建，并清掉栅栏的旧坐标样本。

只在展开落稳后跑一次判空（一次视图树遍历），非空转路径没有任何额外开销。

### 排查留痕

四轮才定案，两条教训值得留：

- **判据必须落在能直接观测的量上**。前两版盯 `contentHeight`，而它是 LazyVStack 早先量过的
  缓存值，行被卸载后依然报着旧高度——拿它证「行在不在」从一开始就不成立。
- **岛截图里可能叠着别的应用的浮层**。曾据此把根因改写成「行已实例化、只是布局错位」，
  后被开发者指出是别的 app 的覆盖层，整段推论作废。

### 验证（2026-08-23）

- 真机手测通过（开发者确认）。
- 判空判据 4 例单测；`WAI_SELFCHECK=1` 全绿；`swift test` 249 例全过。
- 探针拆除后全仓无 `IslandExpandProbe` / `islandDidExpand` / `transcriptDiagnostics` 残留。
