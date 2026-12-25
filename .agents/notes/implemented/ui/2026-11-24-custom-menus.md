# 全应用自绘菜单

Status: implemented

## Problem

- 右键和部分下拉还是系统菜单，外观和桌面版不一致，还带着朗读、服务这类用不上的项。
- 原来的自绘菜单只能画在主窗口里，灵动岛、设置页和弹窗用不了。

## Decision

- **悬浮窗口**：`FloatingMenu` 是不成为 key 的非激活面板，选区和输入焦点留在原处。指针、滚轮和键盘由它接，`DeskMenu` 只按状态绘制。
- **右键入口**：`ContextMenuRouter` 用本地事件监听按命中的视图分发，覆盖文字视图、输入框、SwiftUI 可选中文字、网页预览和 QuickLook。
- **内置浏览器**：事件照常进 Chromium，`RunContextMenu` 把点中的内容报给 `BrowserSession.showContextMenu`。
- **会话生成图**：生成图卡片取得完整图片后，右键菜单提供「复制图片」。菜单持有点击时的原图，选择后按原始尺寸写入剪贴板。
- **网页图片**：点中图片时菜单末尾有「复制图像」，链接里的图片也有。图片经 `WAICEFBrowser.fetchImagePNG` 从网页自己的会话取，按原始像素转成 PNG；取不到时响提示音，剪贴板不变。剪贴板里只放图片，不附网址文字，这样网页和 WAI 输入框都按图片粘贴。
- **⌘V 归谁**：WAI 输入框用本地监听把图片和文件收成附件。焦点在网页里（`WAICEFHostView` 的子视图）时 `SurfaceState.acceptsPaste` 返回 false，按键照常进 Chromium。
- **展开方向**（2026-12-01 起）：依次试右下、右上、左下、左上，按屏幕边缘算；只有主窗口左侧面板的菜单左下优先（`align: .trailing`）。
- **右键锚点**：一律是按下右键的位置。网页过一拍才报告点在什么上，经 `ContextMenuRouter.takePressPoint()` 取。
- **菜单项**：只放现有功能，按点中的内容变化，当前用不了的项直接隐藏。
- **保留系统菜单**：屏幕顶部的 App 菜单栏和电脑操作的状态栏图标。

## Consequences

- 新菜单走 `DropdownMenu.present`、`.deskContextMenu` 或 `navigation.rowMenu`，不要再用 `NSMenu`、`.contextMenu` 或 SwiftUI `Menu`。
- 文字视图要定制右键项时实现 `TextMenuProviding`；一块区域要补项时放 `ContextMenuRegion`。
- SwiftUI 可选中文字靠类名 `TextInteractionView` 识别，系统更新后要复查。
