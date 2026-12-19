# Agent Note: 全应用悬浮提示统一替换为自绘 WaiTooltip

Status: implemented

## Problem

应用原本在 44 个文件共 88 处使用系统悬浮提示（SwiftUI `.help(...)`、AppKit `NSView.toolTip`、`NSAttributedString.Key.toolTip`）。系统 tooltip 存在约 1 秒触发延迟、视觉风格与深色自绘菜单/浮层割裂、长文案单行截断且样式不可控等问题。

## Decision

在 `app-desktop/Waisland/Views/Components/WaiTooltip.swift` 建立全应用统一的自绘悬浮提示体系，并一次性替换全部系统 tooltip：

- **单实例悬浮窗 `WaiTooltip` / `WaiTooltipPanel`**：复用一扇无边框、非激活、穿透鼠标（`ignoresMouseEvents = true`）的深色毛玻璃 `NSPanel`，风格与 `DeskMenu` / `StepHoverTip` 对齐（圆角 7pt、1px 浅描边、最大宽度 320pt 自动换行、居中锚点下方并在触底时翻到上方）。
- **响应节奏与防幽灵机制**：首次悬停延迟 `0.38s`，刚收起 `0.28s` 内划向相邻控件走 `0.08s` 预热延迟；真正弹出前校验 `NSMouseInRect` 与 `NSWindow.windowNumber(at:)`，防止被菜单/浮窗遮挡或丢 `mouseExited` 时误弹；安装局部事件监听，任意点击、滚轮、按键或应用失焦立即收起。
- **SwiftUI 与 AppKit 统一接入**：
  - SwiftUI 提供 `.waiTooltip(_ text: String?)`，通过穿透点击（`hitTest` 返回 `nil`）的 `WaiTooltipAnchorView` 挂 `.activeAlways` 跟踪区，兼容主窗口、非激活灵动岛面板与设置窗，并全量替换原有 79 处 `.help(...)`。
  - AppKit 按钮（`MarkdownCodeCopyOverlay`、`ReplyQuote`）接入 `WaiTooltip.shared.schedule/cancel`。
  - `NSTextView` 内联富文本提示（`MarkdownTextView`、`PlainSelectableText`、`GrowingTextView`）改用自定义属性 `.waiTooltip`，由 `RichTextTooltipOverlay` 按区间挂跟踪区驱动（不依赖 `mouseMoved`，非激活面板亦可靠），并关闭 `displaysLinkToolTips`。
  - 单个可见区域的悬停控件继承 `HoverTrackingNSView`，只注册一次进入和离开事件，由 AppKit 按可见区域更新范围。外观和滚动期间的悬停抑制由各控件负责。
  - 富文本提示、引用角标和代码复制按钮各自持有 `TextTrackingAreas`，按独立的事件键识别所属区间。空矩形跳过注册，后续区域沿用原始下标。各组件按自己的布局时机刷新跟踪区。

## Alternatives considered

- **在 SwiftUI 根视图叠一层 Overlay 绘制气泡**：无需 `NSPanel`，但无法跨宿主窗口（灵动岛、设置页、独立弹窗）复用，且会被带 `.clipped()` 的容器裁切，也无法直接服务 AppKit 的 `NSTextView` 与浮层按钮。
- **使用 `mouseMoved` 动态查字符属性驱动 `NSTextView` 提示**：省去维护每个区间的 `NSTrackingArea`，但灵动岛 `NSPanel` 默认不开启 `acceptsMouseMovedEvents`，`mouseMoved` 不会送达；按区间挂跟踪区与 `CitationHoverOverlay` 同构，在所有窗口都稳定生效。

## Consequences

- 全应用所有按钮、标签页、路径面包屑、文件树行、代码复制按钮与文本内联路径/网页标签均使用统一的自绘深色毛玻璃悬浮提示，响应更快且支持多行说明；`app-desktop/Waisland/` 内不再残留系统 `.help(...)` 或 `.toolTip`。
- `WaiTooltip` 每次最多挂载一扇复用的 `NSPanel`，无逐控件建窗开销；已由 `WaiTooltipTests` 覆盖布局翻面/贴边、长文换行测量与相邻富文本区间合并，并运行全量 `swift test` 回归通过。
