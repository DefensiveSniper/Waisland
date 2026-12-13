# Agent Note: 会话区与右侧面板全量迁移至 AppKit

Status: implemented

## Problem

主窗口的会话区与右侧面板此前处于「AppKit 重控件 + SwiftUI 外壳」的双层夹心架构：

- **底层重控件已是原生视图**：会话滚动容器（`TranscriptContainerNSView`）、正文渲染（`SelectableMarkdownTextView`）、输入框（`SubmittableTextView`）、代码编辑器（`EditorTextView`）、文件预览（`WKWebView` / `QLPreviewView`）、内置浏览器（CEF `NSView`）、内置终端（SwiftTerm `NSView`）、自绘菜单（`DropdownMenu`）与自绘悬浮提示（`WaiTooltip`）均已是 AppKit / 原生视图。
- **SwiftUI 外壳成为性能与交互瓶颈**：
  - 外层通过大量 `NSViewRepresentable` 包装原生视图，又在 `TranscriptScrollView` 和 `MarkdownStepLaneOverlay` 内反过来为每条消息行与步骤车道套回 `NSHostingView`，形成 AppKit ↔ SwiftUI 多层往返桥接与 `EnvironmentValues` 同步开销（承接 [会话记录迁移至 AppKit 滚动容器](../../implemented/architecture/2026-11-26-appkit-transcript-scroll.md)）。
  - 左右面板收展、拖拽调宽与文件树横移依赖 SwiftUI `Animatable` 逐帧驱动 `AttributeGraph` 重算，拖窗或收展时触发大范围视图树失效。
  - 文件树使用 SwiftUI `ScrollView + LazyVStack`，在大目录展开、排序、滚动位置恢复与行级悬停上效率低且需额外桥接 `NSScrollView`。
  - 键盘焦点链（`⌘F`、`⌘S`、`Esc`、`⌘↩`、`⌘.`、输入框组字态）与右键/悬停命中需要在 SwiftUI 与 AppKit 之间持续打事件补丁。

## Decision

保留全部业务状态与数据模型层不变，主窗口的**三级分栏外壳**、**会话区**、**右侧面板**及**独立查看窗**全量由纯 AppKit（`NSView` / `NSTableView` / `CALayer` + `Combine` 订阅）承载，彻底消除会话区与右侧面板内的 SwiftUI `View`、`NSViewRepresentable` 与 `NSHostingView`。

### 架构边界与不变量

- **模型层零重写（must keep）**：`SurfaceState`、`ChatSession`、`TranscriptStore`、`RightPanelModel`、`FileTabSession`、`FolderListing`、`BrowserSession`、`TerminalSession`、`PageReply`、`TabMentionPicker`、`DesktopNavigation` 均保持 `@MainActor` 状态与方法契约；AppKit 视图通过 `Combine` 单向订阅并在主队列下一轮合并刷新（规避 `@Published` `willSet` 时序）。
- **原生内核直挂（never wrap）**：`SelectableMarkdownTextView`、`SubmittableTextView`、`EditorTextView`、`WKWebView`、`QLPreviewView`、CEF 视图、`SwiftTerm` 视图、`MarqueeCatcherView` 直接作为 AppKit 容器子视图挂载。
- **基础交互设施直连**：自绘菜单直调 `DropdownMenu.present(_:from:)`（见 [自绘菜单](../../implemented/ui/2026-11-24-custom-menus.md)），悬浮提示直调 `WaiTooltip.shared.schedule/cancel`（见 [全应用自绘悬浮提示](../../implemented/feature/2026-12-03-custom-tooltips.md)），横移收展动画期间通过 `WaiHoverGate` 抑制静止光标扫过控件产生的误悬停。
- **视觉与基础组件单一来源**：`WaiKitChrome.swift` 与 `PixelCardChromeNSView.swift` 提供暗色按钮、分段切换器、骨架占位层（`WaiSkeletonParagraphView` / `WaiSkeletonRowsView`）、像素报讯气泡与表单控件，色板与 `DeskInk` / `WaiInk` 像素对齐。
- **灵动岛共享边界（must preserve）**：`CredentialCard`、`ApprovalBanner`、`UserInputBanner`、`MinimizedCardBar`、`CardDecisionButtons` 的核心实现全部收敛为纯 AppKit `NSView`，灵动岛（`ExpandedView`）仅通过薄 `NSViewRepresentable`（实现 `sizeThatFits`）复用同一套 AppKit 视图，不在两处维护分叉逻辑。

### 模块落点

- **主窗口三级分栏容器壳**：`DesktopWindowContentView` 与 `DesktopWindowViewController`（`DesktopRootView.swift`）以原生 `frame` 计算与对称三次缓动同步驱动侧边栏、主内容区与右侧面板横移、拖拽调宽与放大回弹；未迁移的首页、知识库、空间页与左侧栏各自装入固定尺寸 `NSHostingView`（`sizingOptions = []`）隔离，互不牵连重排。
- **右侧面板全量原生化（`Views/RightPanel/` 零 SwiftUI）**：
  - `RightPanelNSView` 负责标签条（拖拽重排、`+` 菜单、放大/收起、空态入口）与标签内容切换。
  - `FileTabNSView` 承载路径条、工具栏、分段「预览｜编辑」切换器、查找条、原生 `NSTableView` 文件树（含可调宽拖柄与水平横移收展）、`FilePreviewHostNSView`、`PageReplyOverlayNSView` 与 `PreviewMarqueeOverlayNSView`。
  - `BrowserPaneNSView` 与 `TerminalPaneNSView` 直接托管 CEF 与 SwiftTerm。
  - `PanelDetailNSView`、`RunDetailNSView`、`WikiSubmissionsNSView`、`WikiSubmissionDetailNSView` 直接在 `RightPanelNSView` 内挂载，定时/运行态用轻量 1 秒 `Timer` 驱动走秒。
- **会话区与查看窗全量原生化（`DesktopSessionPaneNSView` 与 `TranscriptContainerNSView` 零 `NSHostingView`）**：
  - `TranscriptContainerNSView` 直接按视口复用 `TranscriptMessageRowNSView` 与 `EarlierHistoryHintNSView`，彻底取代 `HostedTranscriptRow` 与 `MessageRow`。
  - `StepLaneRowNSView`、`StepLaneHeaderNSView`、`StepTimelineNSView`、`LiveStepsNSView`、`ReceiptSlotNSView`、`CardReceiptNSView` 直接挂载进 `SelectableMarkdownTextView` 占位槽，无正文内嵌 `NSHostingView`。
  - `DesktopSessionPaneNSView` 集成原生顶栏、`ComposerBarNSView`（直挂 `GrowingTextHost` / `SubmittableTextView`）、`TabMentionPanelNSView`（`NSTableView`）、`DesktopSlashPanelNSView`（复用同款 `NSTableView` 浮层样式并支持不超过输入框宽度的动态宽度）、`SubagentDockNSView`、`UserFenceRailNSView`（`CALayer` 十格导航条），并按需直挂纯 AppKit 交互卡（`DesktopAskCardNSView`、`DesktopApprovalCardNSView`、`ApprovalEmailPreviewNSView`、`CredentialCardNSView`）。
  - `StepViewerNSView`、`SubagentViewerNSView`、`TurnViewerNSView` 由对应 `ViewerWindowController` 直接托管于原生 `NSViewController`，`DesktopStepDetailOverlay` 复用 `StepViewerNSView`。

## Alternatives considered

- **保留 SwiftUI 整体外壳，只把 `FileListView` 与步骤车道局部换成 AppKit**：改动量最小、短期内能缓解大目录列表和流式步骤卡顿；但无法消除主窗口级 `AttributeGraph` 在拖拽调宽、面板横移、窗口缩放和逐行 `NSHostingView` 挂载上的结构性开销，且双套布局系统与焦点/事件补丁会长期累积维护成本。
- **一次性单批重写整个主窗口（连同首页、知识库、设置页一起换 AppKit）**：能一步统一技术栈；但单次 diff 跨度过大，中途难以定位视觉与交互回归，且首页/设置页不属于高频交互热区，优先完成会话区与右侧面板收益远高于全应用一锅端。
- **将右侧面板与会话区 UI 整体放进 CEF / WebView 用 HTML 渲染**：前端布局与 CSS 动画开发快；但与现有 `SelectableMarkdownTextView`、原生输入法、QuickLook、SwiftTerm、`WaiTooltip` / `DropdownMenu` 及灵动岛原生窗口割裂，内存占用高且跨进程通信复杂。

## Consequences

- **性能与渲染收益**：会话滚动容器与右侧面板彻底消除逐行/逐槽 `NSHostingView` 与 `AttributeGraph` 逐帧重排；572 条真实主会话下 `WAI_PERF=scroll` 稳定 116–118 FPS（p50 ≈ 2.3ms，0 次跳帧）。
- **焦点与输入法可控**：`⌘S`、`⌘F`、`⌘G`、`⇧⌘G`、`⌘↩`、`⌘.` 等快捷键统一经 AppKit `performKeyEquivalent` 分发并在中文组字态（`hasMarkedText()`）放行；输入框占位标签与点击聚焦链无 SwiftUI 拦截层。
- **AppKit 维护约束（trade-offs）**：
  - 新建容器视图统一继承 `FlippedNSView`（`isFlipped = true`），涉及自绘或 `.inVisibleRect` 追踪区时按需设置 `clipsToBounds`（阴影或气泡尾巴外溢时保持 `false`）。
  - 覆盖在 `SelectableMarkdownTextView` 之上或相邻的非文本子视图需显式重置光标（`resetCursorRects` / `NSCursor.arrow.set()`），避免 `.iBeam` 光标残留。
  - 涉及旋转图标时不依赖 `NSImageView.layer.transform`（布局与离屏渲染期会被重置），改用自定义 `draw(_:)` 或符号切换。
  - `@MainActor` 视图的 `Timer` / 通知观察者字段标记 `nonisolated(unsafe)` 并在 `deinit` 中显式清理。
