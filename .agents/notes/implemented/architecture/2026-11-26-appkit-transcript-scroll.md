# Agent Note: 会话记录迁移至 AppKit 滚动容器

Status: implemented

## Problem

当会话记录使用 SwiftUI `ScrollView` 时，滚动视图与外层 `DesktopRootView` 共用同一棵 `ViewGraph` 与 `AttributeGraph`。滚动期间即使行高已缓存，指针落在窗口内触发的悬停更新、光标区失效与约束回传仍推动根 `NSHostingView.layout()` 重跑整棵布局树（实测 50 条、3188 KB 主会话下主线程每帧 500+ 采样落在 `ViewGraphRootValueUpdater` 与 `AppKitPlatformViewHost.coreLayoutTraits()`），叠加操作区 `Button` 生成的 70 个 `_FocusRingView` 与 69 个 `KeyViewProxy` 代理视图，中速与快速滚动跌至 85.5 FPS 与 73.0 FPS（95.8% 帧超 8.3ms 预算）。

## Decision

会话记录的滚动容器由原生 AppKit `TranscriptContainerNSView`（内含 `TranscriptNSScrollView` 与翻转 `TranscriptDocumentView`）承载，将逐帧滚动偏移与外层 SwiftUI `ViewGraph` 完全隔离：

- **列几何与短内容对齐**：`TranscriptContainerNSView` 在视口尺寸大于 `1pt` 前不创建与测量任何行宿主，保证每条已实例化 `SelectableMarkdownTextView` 仅按真实列宽渲染一次。桌面（`fenceStyle == .desktop`）按 `contentWidth` 居中并保留 `ResponseArea.columnMargin`（48pt）边距、短内容靠顶对齐；悬浮岛（`.island`）全宽靠左、短内容靠底对齐并按 `bottomInset` 预留悬浮审批/问答卡空间。
- **每行独立宿主与环境透传**：每条消息及时间分隔由 `NSHostingView<HostedTranscriptRow>` 承载（`sizingOptions = []`），仅在首次建槽、文本/排版变更或视口变宽时通过临时开启 `.intrinsicContentSize` 读取 `fittingSize.height` 后立即恢复 `[]`；行内通过 `.fixedSize(horizontal: false, vertical: true)` 包裹 `.onGeometryChange` 回传流式折行、步骤车道开合或长消息卡展开引起的新高度。环境键经 `TranscriptRowEnvSnapshot`（`transcriptLinkRouter`、`markdownTypography`、`liveStepsExpanded`、`liveTurnSession`、`quoteReplyTarget`、`conversationPaneWidth`）与可变闭包桥 `TranscriptActionBridge`（`turnRetry`、`desktopStepPresenter`）显式注入。
- **O(1) 尺寸回传与按视口挂载**：`TranscriptScrollContainer` 实现 `sizeThatFits(_:nsView:context:)` 直接返回提议宽高，禁止 `AppKitPlatformViewHost` 对 `NSISEngine` 做子树约束遍历。窗口内最新一页（`TranscriptStore.latestPageStart` 及之后）在桌面常驻挂载，更早消息与悬浮岛按视口 ±900pt 挂载、离开 ±1500pt 摘下 `superview` 但保留行宿主与已量高度；挂载时先写 `host.frame` 再 `addSubview` 并 `layoutSubtreeIfNeeded()`，保证内嵌 `MarkdownStepLaneOverlay` 同步挂出可见车道。
- **翻页锚定、定位栅栏与滚轮抑制**：保留 `TranscriptWheelListener.ListenerView` 接收滚轮手势驱动 `EarlierHistoryPager`；放出更早一页时在同一轮同步更新内按 `keepAtTopID` 先前相对视口偏移钉回 `NSClipView`；`UserFenceItem` 仅在消息列表同步时缓存一份，`boundsDidChangeNotification` 直接用每槽真实 `y` 与 `FenceGeometryStore` 解析 `currentID`。`TranscriptScrollActivity` 在滚轮与惯性阶段屏蔽行/步骤/按钮的 `.onHover(true)` 与 `SelectableMarkdownTextView.resetCursorRects()`，停滚后按窗口恢复一次 `resetCursorRects()`。操作区 `CopyButton`、`ThumbButton`、`TurnViewerButton` 采用无焦点环的纯 SwiftUI 点击/悬停视图。

[桌面文字排版与工具步骤](../ui/2026-11-21-scroll-performance.md) 记录文字缓存与步骤车道视口挂载策略。[会话区按页渲染与十格导航条](../ui/2026-10-26-transcript-window-and-fence-rail.md) 描述窗口分页、上拉翻页与定位栅栏交互。[首页时间线](../ui/2026-11-11-home-timeline.md) 描述首页同源的滚动悬停抑制与无焦点环行做法。

## 阅读位置与内容边界

定位刻度使用同一次布局的行位置与滚动偏移。跨帧复用已回收行的坐标会导致刻度跳动。滚动时只在当前消息变化时更新指示器，长距离跳转直接定位。历史展开和流式追加时分别核对阅读锚点与贴底状态。

工具步骤随正文分段，历史回放与实时展示用相同的调用 ID 关联。用户附件在文字气泡外独立展示，纯附件消息仍可打开原件。代码和表格按可用宽度测量，宽内容在块内滚动。单轮查看窗从用户与助手两侧打开时指向同一轮，压缩状态行不参与配对。用长表、围栏代码、混排公式和单轮详情验证缩放后的选择与复制。

## Alternatives considered

继续留在 SwiftUI `ScrollView` 内做局部调优可以省去 `TranscriptScrollContainer` 与环境快照桥，但只要滚动状态与 `NSViewRepresentable` 之外的 `NSHostingView` 同处一棵约束树，`HoverEventDispatcher`、`ScrollViewLayoutComputer` 与 `AppKitPlatformViewHost.coreLayoutTraits()` 在指针悬停或跨界触发重算时仍会整树扫描，无法从根上清零主线程 Flush 抖动。

整条会话区完全重写为纯 AppKit `NSStackView` / 视图组件可去掉每行 `NSHostingView`，但 `MessageRow`、`QuotedReplyBlock`、`TurnFailureCard`、`CardReceipt` 与 `StepLaneRow` 均已是 SwiftUI 视图；每行一层 `NSHostingView`（`sizingOptions = []`）已被 `MarkdownStepLaneOverlay` 实证主线程开销低于 `0.2%`，能以最小改动同时获得 120 FPS 与完整复用现有组件。

## Consequences

- **收益**：`WAI_PERF=scroll` 在 572 条（31735 KB）真实主会话上的 120Hz 压测显示：`session-history` 中速 1500pt/s 达 **120.0 FPS**（掉帧 `0/485`、主线程 `p50=4.2ms`、`p50=46.10M` 指令）、快速 4000pt/s 达 **120.0 FPS**（掉帧 `0/485`、`p50=48.32M` 指令）；`session` 快速达 **120.0 FPS**（掉帧 `0/480`、位置跳动 `0 次`）；`WAI_PERF_CHECK=1` 验证 `打开时离底 0pt`、`滚过 159 个位置视口里缺车道 0 处`、`放出更早一页原首条在窗口里移动 0.0pt`；无焦点环操作按钮使窗口视图统计保持 `_FocusRingView=26`、`KeyViewProxy=25`（未启用前为 `70` 与 `69`）。
- **代价与约束**：`HostedTranscriptRow` 依赖显式同步 `EnvironmentValues`；日后若 `MessageRow` 子树新增自定义环境键，必须同步补充 `TranscriptRowEnvSnapshot` 与 `HostedTranscriptRow`。行高变更依赖 `.onGeometryChange` 回调或消息引用/正文刷新触发 `updateNSView`。
- **验证与归档**：由 `IslandSelectionAndStreamingTests`（选区失焦/点外收起、懒加载行仅按真实宽渲染一次）与 `TranscriptWindowTests` 覆盖结构与交互语义；离屏快照覆盖 `transcript-window`、`transcript-window-top`、`transcript-window-reset`、`md-table-copy`。

[历史快照：桌面会话历史按视口挂载](../../archived/architecture/2026-11-25-transcript-history-rendering.md)
