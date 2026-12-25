# Agent Note: 右侧面板支持 PPTX 网页预览并保持文件树原状态

Status: implemented

## Problem

右侧面板文件预览有两处体验问题：

1. `.pptx` 原先不走 `OfficePreview`，落入系统 `QLPreviewView`。在缺少对应 QuickLook 扩展的 macOS 环境下，`QLPreviewView` 只展示 PowerPoint 应用图标而无法显示幻灯片内容，也无法选中文本或按页框选回复。
2. 当已固定（正体）的文件标签在右侧文件树中单击或双击新文件，或右键文件选择「在新标签页打开」时，`RightPanelModel` 新建或切到的文件标签以目标文件的父目录作为根目录并清空展开项与滚动位置，导致文件树突然跳到目标文件所在子目录。

## Decision

- 从下载记录或终端进入时，文件管理器按本地路径复用标签，单次展开文件树并定位到目标。目录项沿用树根的父路径表示，避免系统枚举时换用卷上的物理路径而丢失选区。读盘后按排序后的行定位，保留原标签的编辑状态和全局收展偏好。

- 文件树以每行实际显示的前导箭头为展开和收起的点击区域，随层级缩进移动。连续点击箭头时每次按下都切换一次，刷新后按指针实际位置恢复悬停高亮。点击目录图标或名称只高亮目录，保留预览中的文件和编辑状态。双击名称进入目录。文件单击预览、双击固定。

- **PPTX 接入 `OfficePreview` 网页渲染**：
  - `OfficeFormat` 新增 `pptx`，50 MB 以内的 `.pptx` 由 `FilePreviewKind.classify` 分派至 `.office(.pptx)`，复用 `wai-office://app/preview.html` 沙盒预览；超过上限或解析/渲染失败时仍退回 `QuickLookPreview`。
  - 在 `app-desktop/Resources/office/` 随包引入 Apache-2.0 协议的 `@aiden0z/pptx-renderer@1.4.0` 独立浏览器 ESM 产物（`pptx-renderer.browser.es.js`）及许可证文件，不依赖外部二进制进程。
  - `OfficePreviewFiles` 响应补充 `Access-Control-Allow-Origin: *`，使私有 `wai-office://` 协议下的动态 ES `import()` 通过 WebKit CORS 校验，同时保持 `Content-Security-Policy` 禁外网与禁内联脚本；`OfficeWebView.Coordinator` 实现 `WKUIDelegate` 将幻灯片图形超链接（`window.open`）交给 `openWeb` 在内置浏览器打开。
  - `preview.js` 的 `pptxView` 禁用 `pdfjs` 与外部媒体（`externalMedia: 'block'`），40 页以内整份挂载以避免隐藏/切面板时 `IntersectionObserver` 卸载导致闪白，超过 40 页再启用窗口化挂载；接入文本选中 `PageReply` 与 `regionText` 框选回复（附「第 N 页」标签），并在 `preview.css` 补充「等线 / DengXian」到苹方的字体映射。
- **文件树打开文件保持原状态**：
  - `FileTabSession` 引入 `TreeState`（含根目录 `folder`、展开集合 `expanded`、前进后退栈、列表滚动位置 `listScrollY` 及 `FolderListing` 缓存），并提供 `applyTreeState(_:)` 原样接管且预热 `FolderListing.seed(from:keeping:)` 避免切标签闪白。
  - 列表单击（已固定标签）、列表双击、文件右键「在新标签页打开」通过 `openInNewTab` 传入当前 `treeState`；文件夹右键「在新标签页打开」和会话路径直链传 `nil`，仍按目标自身目录初始化。
  - `RightPanelModel.openFile(_:pinned:inheriting:)` 既把树状态带给新建标签，也在命中已打开标签时同步树状态；`FileListView` 通过 `FileListScrollRestorer` 在底层 `NSScrollView` 恢复滚动位置，用户显式切换目录时归零。
- **文件树面板可横移收展**：
  - `FileTabToolbar` 最右侧（「预览｜编辑」切换器右侧）新增 `FileTreeToggleGlyph` 目录树收展按钮（主干 + 缩进分支线，与顶栏 `sidebar.right` 清晰区分），收展状态通过 `@AppStorage("desktop.fileTab.listCollapsed")` 在所有文件标签间同步并持久化。
  - 文件树与底栏项数区域复用 `RightPanelMotion.duration` 与 `RightPanelMotion.eased(_:)`（三次缓入缓出）做刚体水平横移，预览区与底栏信息同步延展补位，收起落定后归零宽度并关闭命中测试。
- **预览查找、选区居中与全格式文本选中「回复」**：
  - 修复 `EditorTextView.layoutGutter()` 纵向起点未跟 `clip.frame.minY` 导致编辑态顶部查找条左侧被行号栏遮挡的问题。
  - 新增 `PreviewSupport.swift`（`PreviewFindBar` + `PreviewFindState` + `.defaultClient` 隔离世界 `PreviewWebBridge`），为代码、Markdown、HTML 与 Office 预览统一提供与编辑态视觉一致的 `⌘F` / `⌘G` / `⇧⌘G` 页内查找条（顶部独立占位，不遮挡内容）与文本选中「回复」（`PageReplyLayer`），并为 `FileEditorView` 补齐编辑态选区「回复」与行号标注。
  - 代码预览 `preview.js` 按换行拆分逐行 `<span class="line">`（保持与行号栏 20.4px 行距一致，且复制时剥除空行占位零宽空格），配合 `line-height: 1.25` 与上下对称内边距修复 WebKit 中英文混排蓝色选区垂直偏置。

## Alternatives considered

- **调用本机 LibreOffice（`soffice --headless --convert-to pdf`）转 PDF 后预览**：对复杂动画外版式还原度高，但用户机器未必安装 LibreOffice，且每次打开都要启动重进程、耗时秒级，无法在单应用分发下开箱即用。
- **引入 `pptx-preview` npm 包**：包体积较小、也有 UMD 构建，但其仓库声明源码闭源且限制二次修改发布，不适合随开源仓库打包分发。
- **所有文件标签共享同一份全局文件树状态**：切换标签时树完全不动，但会导致两个不同项目的标签互相覆盖浏览位置，破坏右键文件夹「在新标签页打开」并行对照两个目录的用法；按打开来源继承 `TreeState` 既保证从树里点开文件不跳目录，又保留多标签各自独立浏览目录的能力。

## Consequences

- `.pptx` 可离线在右侧面板直接连续浏览幻灯片，支持划词回复、框选带页码回复、外链跳内置浏览器以及文件落盘自动刷新；应用包新增约 2.3 MB 静态 JS 资源（随现有 `app-desktop/Resources/office` 打包逻辑自动入包）。
- 嵌入在 EMF 中的 PDF 兜底预览图因关闭 `pdfjs` 不会渲染 PDF 回退层；异常或加密的 `.pptx` 自动降级至 `QuickLookPreview`。
- 在文件树中点击打开新文件（含已固定标签另开新标签、或命中已打开标签）时，文件树的根目录、展开层级、前进后退历史和滚动位置保持不变，仅选中高亮切到目标文件。
- 验证：`swift test --filter "FilePreviewKindTests|RightPanelModelTests"`（26 项全过）、真实中文 `.pptx` 在 `WKWebView` + `wai-office://` 协议下的离屏渲染截图与 `WAIOffice.regionText` 校验。
