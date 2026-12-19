# Agent Note: WAI 桌面端可扩展主题框架

Status: implemented

## Problem

WAI 桌面端（`app-desktop/Waisland`）原本全量硬编码暗色外观（20+ 处 `NSAppearance(named: .darkAqua)` 与 `.environment(\.colorScheme, .dark)`），颜色以 15+ 组 `static let` 静态常量（`DeskInk`、`DeskNSInk`、`RightPanelNSInk`、`HomeInk`、`SettingsInk`、`PixelCardNSInk` 等）分散在 SwiftUI 与 AppKit 双栈中，无法在运行时热切换。随着圣诞等节日主题及后续自定义外观需求出现，若各视图直接硬编码贴图、粒子或色值，会导致渲染栈割裂、状态语义色被污染、滚动掉帧且后续扩展新主题必须改动业务代码。因此需要一套最小抽象、纯数据驱动、支持双栈且覆盖全端 A–D 槽位的可扩展主题框架。

## Decision

采用四层主题架构：**纯数据主题包（`ThemeManifest`） → 单一运行时事实源（`ThemeStore`） → 声明式组合原语渲染器（`ThemeSlotViews`） → A–D 全端槽位注册表（`ThemeSlotID`）**，并在「设置 → 关于（`AboutSettingsTab`）」通过点击产品 Icon 弹出右侧 `ThemeDroplistPanel` 完成无侵入切换。

核心运行时不变量：

1. **纯数据零脚本**：主题包仅由 `theme.json` 与本地静态资源（PNG/SVG/WAV）组成，不引入脚本引擎或动态代码插件。
2. **语义色与安全区隔离**：所有主题色以 Pantone 色卡为基准，不覆写 `WaiInk` / `WaiNSInk` 四状态语义色（running `#418FDE`、waiting `#FFA300`、done `#26D07C`、standby `#21C45E`）；安全确认卡、报错卡与高密度工具内容区（CEF/终端/代码编辑器）不挂装饰。
3. **关于页图标与 Dock 物理隔离**：主题专属 `aboutIcon` 仅用于「设置 → 关于」页与主题下拉列表缩略图，不修改 `NSApp.applicationIconImage` 或 `NSApp.dockTile`，macOS Dock 图标始终保持 Bundle 原版 `AppIcon.icns`。
4. **向前与向后兼容**：解码器对未识别的 `slotId`、未知原语 `kind` 或未知扩展 JSON 字段静默忽略并回退默认渲染；缺失字段自动继承默认暗黑底座（`#191919` 窗底、`#262626` 侧栏、`#000000` 灵动岛）。
5. **性能与无障碍硬线**：装饰视图一律重写 `hitTest(_:) -> nil` / `.allowsHitTesting(false)`；动效视图继承 `WaiAnimatedNSView`（隐藏或窗口遮挡自动停表），接入 `accessibilityReduceMotion` / `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`；主题统一以单一完整形态运行。默认主题的槽位表为空。自定义主题按槽位是否存在及各视图的显示条件绘制。槽位的可选字段 `level` 支持 `off`、`subtle`、`full` 三个值，仅参与主题包读写。

---

### 1. 本地主题包目录、优先级与热重载

- **内置主题包**：位于 `app-desktop/Resources/Themes/<id>/`，由 `build-app.sh` 拷入 `WAI.app/Contents/Resources/Themes/<id>/`。`AppPaths.bundledThemesRoot()`（`Support/AppPaths.swift`）优先读 Bundle 资源并回退开发树。随包内置 `"christmas-sleigh"`（「圣诞」，Pantone `200 C #BA0C2F / 3435 C #154734 / 1235 C #FFB81C`，含 `theme.json`、`about-icon.png` 及 9 枚 2× 透明 PNG 资产）。
- **用户自定义主题包**：位于 `AppPaths.userThemesRoot`（优先认 `WAI_THEMES_ROOT`，默认 `~/.wai/themes/`）。
- **合并优先级与容错**：内置保留 ID `"default"`（纯代码兜底）；扫描时先读内置目录、后读用户目录，同 `id` 由用户包整体覆写内置包。损坏包跳过并写单行日志；失效 ID 自动回退 `"default"`。`ResolvedTheme.safeAssetURL` 校验解析后的规范路径必须以主题包目录为前缀，拒绝 `../` 与绝对路径穿越。
- **持久化与离屏覆盖**：`SettingsKeys.themeID`（`"wai.theme.id"`，默认 `"default"`）注册于 `Support/SettingsStore.swift`；`ThemeStore` 固定以单一完整模式运行。启动时若设置 `WAI_THEME=<id>`，仅覆写 `ThemeStore` 内存态而不写回 `UserDefaults`，配合 `WAI_SNAPSHOT_ONLY` 做无污染离屏对比。
- **热重载**：`ThemeStore` 在用户目录存在时挂载 kqueue `DispatchSourceFileSystemObject` 监听（参考 [空间页目录监听](../../implemented/feature/2026-11-27-spaces.md)），250ms debounce 后重新扫描并调用 `ImageCache.remove(prefix:)`（`Support/ImageCache.swift`）清除该目录旧图缓存，再广播 `.waiThemeDidChange`。

---

### 2. `theme.json` v1 协议与组合式声明原语

核心定义位于 `Support/Theme/ThemeManifest.swift` 与 `Support/Theme/ThemeStore.swift`：

```json
{
  "schemaVersion": 1,
  "id": "christmas-sleigh",
  "name": "圣诞",
  "subtitle": "圣诞限定 · Pantone 200 C / 3435 C / 1235 C",
  "order": 10,
  "swatches": ["#BA0C2F", "#154734", "#FFB81C"],
  "aboutIcon": { "path": "about-icon.png", "pantoneNote": "200 C / 3435 C / 1235 C" },
  "tokens": {
    "accent": "#FFB81C",
    "accentSecondary": "#BA0C2F",
    "hairlineAccent": "#FFB81C66",
    "composerFill": "#261E1AA3",
    "composerBorder": "#FFB81C6B",
    "sendFill": "#D1193D",
    "sendForeground": "#FFF8EA",
    "userBubbleFill": "#2E201A94",
    "userBubbleBorder": "#FFB81C5C",
    "islandRimStart": "#FFB81C",
    "islandRimEnd": "#BA0C2F",
    "islandAmbientGlow": "#FFB81C1E",
    "dockSheen": "#FFB81C"
  },
  "sprites": {
    "minDisplaySize": 17,
    "palette": { "M": "#BA0C2F", "S": "#8E0823", "T": "#F4EBD0", "P": "#FFB81C" },
    "standOverlay": ["....MM....", "...MMMS...", "..MMMMSSP.", ".TTTTTT.P."],
    "stepOverlay":  ["...MM.....", "..MMMS....", ".MMMMSSP..", ".TTTTTT.P."],
    "offsetRowsAboveBody": 2,
    "eyeBlinkAccent": "#FFD15C",
    "eyeSparkleArt": ["...*.....*...", ".............", ".............", ".............", ".............", ".............", ".............", "............."]
  },
  "slots": {
    "chat.sideMargins": {
      "kind": "particles",
      "shape": "snow",
      "count": 52,
      "sizeRange": [2.2, 5.5],
      "speedRange": [28, 56],
      "colors": ["#F4F8FF", "#FFE6A3", "#FFB81C", "#FF6B85"],
      "opacity": 0.52,
      "minGutter": 120,
      "fadeStartGutter": 64,
      "level": "full",
      "accumulation": {
        "bottomFloor": { "enabled": true, "maxHeight": 22, "backMaxHeight": 28 },
        "surfaceLedges": ["composer.top", "dock.top", "dispatchBar.top"],
        "ledgeMaxHeight": 14,
        "ledgeMaxLip": 5.4
      }
    }
  },
  "copy": {
    "islandIdleGreeting": "Merry WAI",
    "composerPlaceholder": "圣诞夜好，有问题尽管问",
    "emptyHeroGreeting": "圣诞夜好，有问题尽管问",
    "homeDispatchPlaceholder": "把节前琐事交给 WAI…",
    "homeHeaderBadge": "✦ 圣诞"
  }
}
```

#### 8 种组合式声明原语（`ThemeSlotKind` + `Support/Theme/ThemeSlotViews.swift`）

| 原语 `kind` | 能力说明 | 渲染实现 | 运行时安全约束 |
|---|---|---|---|
| `image` | 高质插画、写实贴图或 2× 透明 PNG（支持 `blendMode`、外探 `offset` 与 `mirrorsHorizontally` 镜像） | `ThemeSlotNSView` 非裁剪子 `CALayer`（`masksToBounds = false`、`contents = NSImage`、`compositingFilter`） | 经 `ImageCache` 复用，允许负 `offset` 探出边界而不被 `draw(_:)` 裁切 |
| `svg` | 轻量矢量徽章或角标 | 复用 `Support/SVGPath.swift` 解析为 `CGPath` | 轻量路径绘制 |
| `pixelArt` | 多色 ASCII 点阵贴片 | 与 `PixelFrame` 同源格点绘制，每格内缩 `0.15pt` | 静态绘制，零空转 |
| `pattern` | 平铺底纹（按 `spec.size` 逻辑点尺寸平铺 2× PNG） | `CGContext` 逻辑缩放平铺 | 不透明度硬钳制 `<= 0.12` |
| `borderGlow` | 容器内描边或微光轮廓（支持 `customPathProvider` 贴合灵动岛三边路径） | `CGGradient` 描边裁剪 | 灵动岛顶边开放不描，静置可设为 `0` |
| `gradientLine` | 1–2pt 主题渐变细线 | `CGGradient` 线性渐变 | 不改原有 `1pt` 高度 |
| `particles` | 轻粒子飘落（雪花 + 彩灯暖光粒子）、可选 `accumulation` 表面堆积及切肤短时彩带（`ThemeSnowfallNSView` + `ThemeSnowLedgeNSView` + `ThemeAmbientBurstNSView`） | `WaiAnimatedNSView` + 30fps `Timer`（隐藏/遮挡停表）+ 暖夜散景/杉树/六瓣雪花/外光晕彩灯粒子/高斯高度场雪坡与微垂雪檐 | `count <= 64`（圣诞默认 52 粒、`speedRange: [28, 56]`）；底面 `<= 28pt`、顶沿 `<= 14pt`、垂檐 `<= 6pt`；`ReduceMotion` 停表定格静态曲线 |
| `composite` | 有序组合多个子原语 `layers` | 同容器按序挂载 | 最大嵌套深度 `2` |

SwiftUI 界面（Home / Wiki / Spaces / ExpandedCanvas）通过 `Support/Theme/ThemeSlotViews.swift` 中的轻量桥接原语复用同一套原生渲染逻辑：`ThemeHeaderGlowOverlay`（复用 `ThemeSnowfallNSView.drawTopAmbientGlow`，保证 52pt 顶栏与内容区零断层衔接）、`ThemeHeaderHairlineOverlay`、`ThemeSlotSwiftUIView`、`ThemeSnowfallSwiftUIView` 与 `ThemeSnowLedgeSwiftUIView`。

---

### 3. 全端可扩展槽位注册表（A–D 共 36 个 `ThemeSlotID`）

`ThemeSlotID` 固定全端 36 个标准槽位 ID，其中全部 **35/35 视觉槽位**均已接入对应 AppKit / SwiftUI 视图，`brand.sounds` 保留为可选音频扩展槽位：

- **A. 全局品牌精灵与身份（4）**：
  - 已接入（3）：`brand.spriteAccessory`（`PixelLogoNSView` / `PixelLogo` / `PixelSpriteStatic` / `PixelSpriteStaticNSView`，`minDisplaySize: 17`，17pt 侧栏主会话及 ≥ 20pt 精灵戴帽，14–16pt 子智能体与步骤图标不戴帽）、`brand.aboutIcon`（`AboutSettingsTab` / `ThemeDroplistPanel`）、`brand.eyeAccent`（`PixelEye` / `PixelEyeNSView` 眨眼帧叠画 13×8 `eyeSparkleCells` 暖金星芒，遵守 `ReduceMotion`）
  - 可选扩展（1）：`brand.sounds`
- **B. 会话区与输入区（14，全接入）**：
  - `chat.headerGarland`（`DesktopSessionPaneNSView` 52pt 顶栏正下方 20pt 像素雪橇带，且顶栏 `DesktopSessionHeaderNSView` 与底画布共用 `drawTopAmbientGlow` 实现无缝衔接）、`chat.sideMargins`（`ThemeSnowfallNSView` 52 粒飘雪/彩灯/暖夜散景/暗绿杉树/双层底雪 + `ThemeSnowLedgeNSView` 蓬松顶沿雪檐）、`chat.backdropPattern`（会话区底层 38×38pt 极淡暖金微点平铺底纹）、`chat.emptyHero`（纯净 3 元素 + `EmptyHeroHaloNSView`）、`chat.timeDivider`（`TranscriptTimeDividerNSView` 对称暖金微星 + `CompactionStatusNSView` 暖金细线）、`chat.fenceRail`（`UserFenceRailNSView` / `UserFenceRail` 激活刻度暖金高亮 + `FencePreviewCardNSView` 暖金细边）、`chat.markdownChrome`（`MarkdownLayoutManager` / `SelectableMarkdownTextView` 代码块与表格像素虚线、引用竖条与分割线微染，不改动正文排版与 `MarkdownNSRenderer` 缓存键，见 [主窗口阅读排版](../../implemented/ui/2026-11-11-desktop-reading-typography.md)）、`chat.slashAndSkeleton`（`SlashPaletteNSView` / `SlashPaletteView` 与桌面端 `ComposerDroplistStyle` 驱动的 `TabMentionPanelNSView` / `DesktopSlashPanelNSView` 暖金描边、暖底、分隔线与选中微染 + `ShimmerOverlayNSView` 暖金骨架扫光）、`composer.shell`（`ComposerCardNSView` + `ComposerGlowNSView`）、`composer.cornerCharm`（同级非裁剪右上挂件）、`composer.sendFeedback`（`SendCircleNSButton` + 占位文案 + 0.46s 星芒反馈）、`userBubble.surface`（`TranscriptMessageRowNSView` + `LongUserMessageCardNSView`）、`userBubble.cornerAccent`（气泡右上冬青角标）、`chat.dockSheen`（`SubagentDockNSView` 与 `BackgroundCommandDockNSView` 各持有一个 `TaskDockChrome`，共用边框、主题监听与扫光绘制逻辑。各卡片独立管理动画启停、尺寸变化和减弱动态效果。SwiftUI 使用 `SubagentSheen`。）
- **C. 主窗口壳层、侧边栏、Home、知识库/空间、右侧面板与设置（10，全接入）**：
  - `window.headerHairline`（会话页、Home、全景画布、右侧面板、独立查看窗 `y = 52` 处统一 1px 暖金绯红渐变光丝）、`window.ambientOverlay`（`DesktopWindowContentView` 顶层 `ThemeAmbientBurstNSView`，冷启动隐藏零空转，运行时切换至非默认主题触发一次 2.5s 飘雪彩带后自动停表隐藏）、`sidebar.cardChrome`（`SidebarCapsuleNSView` 1pt 暖金边框 + 顶部 48pt 居中迷你像素圣诞树，折叠淡出）、`sidebar.selectionAndFooter`（`DesktopSidebarNSView` 选中胶囊暖红微底 + 左侧 2×18pt 暖金竖条 + 底层松枝水印 + 底部暖金光丝）、`home.headerBadge`（`HomeHeader` 无缝柔光、光丝、`✦ 圣诞` 暖金胶囊 + `HomeTimelineView` 顶部雪橇）、`home.marginsAndTimeline`（`HomeTimelineView` 宽屏 `ThemeSnowfallSwiftUIView` 散景/杉树/飘雪/双层底雪 + `nowMark` 暖金渐变线）、`home.dispatchAndScanBar`（`DispatchBar` 暖金壳层、`ThemeSnowLedgeSwiftUIView` 顶沿积雪、右上迷你蝴蝶结、节日占位语 + `ScanBarNSView` 正常态暖金流光 + `ExpandedCanvasView` `TiledDotGrid` 暖金冰蓝雪星点阵）、`rightPanel.emptyAndTabs`（`RightPanelTabBarNSView` 顶栏同源柔光、`RightPanelTabItemView` 选中底线、`RightPanelEmptyNSView` 与 `BrowserBlankPlaceholderNSView` 松枝水印）、`wikiAndSpaces.emptyAndCss`（`SpacesEmptyState` / `WikiPageListColumn` / `WikiPageReader` 空态松枝微光 + `SpaceWebHost` 经 `SpaceBridge.themeVariablesScript` 与 `evaluateJavaScript` 实时同步 `:root` 主题 CSS 变量）、`settings.aboutDroplist`（`Views/Settings/ThemeDroplistPanel.swift` + `Views/SettingsView.swift`）
- **D. 灵动岛与独立查看器浮窗（8，全接入）**：
  - `island.innerRim`（`IslandContentView` 三边开放 1.5pt 内描光环 + `CollapsedPillNSView` 悬停感知）、`island.notchGarland`（`IslandExpandedNSView` 刘海下缘迷你像素雪橇）、`island.expandedAmbient`（`IslandAmbientGlowNSView` 柔光 + `ThemeSnowfallNSView` 14 粒星尘）、`island.idleGreeting`（`SurfaceState.statusLabel` 仅 `.idle` 生效）、`island.pillWhisper`（`CollapsedPillNSView` 左翼安全区极淡静态雪花暗纹）、`island.dividerAndStrip`（1pt `dividerLine` + `IslandSessionChipNSView` 激活态 1pt 暖金细边）、`island.transitionShell`（`TurnViewerTransitionPresenter` 缩放壳暖金微光边线，遵循 `ReduceMotion`）、`viewer.headerAndMargins`（`TurnViewerView` / `StepViewerView` / `SubagentViewerView` 52pt 顶栏暖金光丝 + 宽屏左右镜像静态松枝角纹）

#### 免打扰排除区（不注册槽位）
- 安全与高警示决策面（`DesktopApprovalCardNSView`、`DesktopAskCardNSView`、`CredentialCardNSView`、`TurnFailureCardNSView`、`DesktopConfirmOverlay`、`DesktopStepDetailOverlay`）仅联动左上角精灵换装，不叠加挂件或修改警示色。
- 高密度工具内容区（CEF 外部网页、SwiftTerm 终端正文、代码编辑与 Office 纸面、AI Markdown 正文排版）不挂装饰。

---

### 4. 「设置 → 关于」右侧 `ThemeDroplistPanel` 与双栈刷新

- **触发与防裁切浮窗**：`Views/SettingsView.swift` 中的 `AboutSettingsTab` 保持原版极简布局，将中央 `92×92` 产品 Icon 升级为 `AboutThemeIconButton`（读 `ThemeStore.shared.aboutIconImage()`，0.18s 淡切，悬停显柔和细环 + `.waiTooltip("点击切换主题")`）。点击经 `PillAnchorView` 锚定后，由 `ThemeDroplistController`（`Views/Settings/ThemeDroplistPanel.swift`）弹出独立无边框非激活 `NSPanel`（沿用 [全应用自绘菜单](../../implemented/ui/2026-11-24-custom-menus.md) 的事件接管与防裁切架构），面板顶部仅显示「外观主题」标题，其下列出可用主题行（含 `24×24` 专属缩略图、名称与 Pantone 色点）；首选摆放在 Icon 右侧 `14pt` 且底边高于标题/副标题，右侧空间不足自动左翻，支持 `↑/↓/Enter/Esc` 及外部/失焦/切页自动关闭。
- **离屏快照支持**：`AboutSettingsTab` 支持 `@Environment(\.snapshotThemeDroplistOpen)`，在 `SnapshotRenderer+DesktopSettings.swift` 产出 `settings-about-droplist.png` 时直接内联叠画同一份 `ThemeDroplistContent`。
- **双栈刷新**：`ThemeStore` 通过 SwiftUI `@Published` 与 AppKit `.waiThemeDidChange` 同步通知所有原生与 SwiftUI 视图实时刷新（参照 [会话区与右栏原生化架构](../../implemented/architecture/2026-12-03-appkit-session-and-right-panel.md) 的低耦合边界）。

## 品牌资源与事件音

产品图标与岛上的像素精灵共用站姿造型。图标资源由图标生成工具维护，事件音由声音生成工具维护。验收时区分审批、完成和失败等事件，检查主题切换后原版 Dock 图标与状态语义。

## Alternatives considered

1. **引入脚本化 / Web 前端化主题插件系统（JS/CSS/HTML 注入任意 UI）**
   - *最强理由*：理论上提供无限自由度的动效与布局定制。
   - *不采用原因*：主界面与灵动岛已全面原生 AppKit 化以保证 120fps 滚动与低后台功耗（见 [会话区滚动性能](../../implemented/ui/2026-11-21-scroll-performance.md)）；脚本插件带来沙箱隔离成本与布局破坏风险，且违背最小抽象原则。组合式声明原语已满足高质插画、贴图、像素与轻粒子需求。
2. **仅使用 SwiftUI `EnvironmentValues` + 动态 `NSColor(name:dynamicProvider:)` 传递主题**
   - *最强理由*：无需维护 `NotificationCenter` 广播。
   - *不采用原因*：AppKit 视图大量持有 `CALayer.backgroundColor`（`CGColor` 不会随动态 `NSColor` 自动重算）与 `NSAttributedString`，且 SwiftUI `Environment` 无法穿透纯 AppKit 视图树。
3. **在设置页左侧导航单开「外观 / 主题」分区**
   - *最强理由*：空间充裕，便于堆放复杂配置。
   - *不采用原因*：主题切换为低频轻交互，收进「关于」页产品 Icon 右侧 Droplist 既能自然展示每个主题的专属 Icon，又不拉长设置导航。
4. **复用 `DeskMenu` / `DeskMenuItem` 直接渲染主题列表**
   - *最强理由*：零新增菜单视图代码。
   - *不采用原因*：`DeskMenuItem` 仅支持 SF Symbol 图标与单行文本，无法渲染各主题专属 `24×24` 位图缩略图与 Pantone 色点；因此单独建 `ThemeDroplistContent` 并复用 `FloatingMenu` 同款非激活 `NSPanel` 事件模型。
5. **切换主题时同步修改 `NSApp.applicationIconImage`（改 macOS Dock 图标）**
   - *最强理由*：桌面端整体节日感更强。
   - *不采用原因*：为保持系统级 Dock 品牌稳定性并避免纯岛模式切换闪烁，`aboutIcon` 严格限定在「关于」页与主题列表内。

## Consequences

- **收益**：
  - 新增节日或自定义主题只需在 `app-desktop/Resources/Themes/<id>/` 或 `~/.wai/themes/<id>/` 放入 `theme.json` 与静态资产即可热加载生效，零 Swift 业务改动。
  - 内置 `christmas-sleigh`（「圣诞」）与全端全部 35/35 视觉槽位已打通并经回归验证：`swift build --product Waisland` 0 error、42/42 关联单元测试通过（含 `ThemeFrameworkTests` 8/8）、`./build-app.sh` 正确将主题包与全部 9 枚 2× 透明素材 PNG 入包并签名；13 组真实 `WAI.app` 离屏快照（`desktop-main`、`desktop-long-user`、`desktop-fence`、`md-code`、`home-timeline`、`home-idle`、`home-canvas-expanded`、`panel-empty`、`turn-viewer`、`pill-idle`、`answering`、`multi-session`、`settings-about` / `settings-about-droplist`）在 `christmas-sleigh` 与 `default` 双主题下逐张验证通过，默认暗黑零视觉回归，Dock 图标零污染。
- **代价与后续边界**：
  - AppKit 新接入槽位须显式订阅 `.waiThemeDidChange` 并在 `applyTheme()` 刷新 `CALayer`，否则运行时切换可能留存旧色。
  - 36 个注册槽位中仅 `brand.sounds` 保留为可选音频扩展槽位，其余 35 个视觉槽位均已落地；未来引入音频包时复用 `ThemeManifest` 既有 `brand.sounds` 槽位声明与路径安全校验即可。
  - 粒子与堆积层依赖硬钳制参数（`count <= 64`、底面 `<= 28pt`、顶沿 `<= 14pt`、`ledgeMaxLip <= 6pt`）与 `WaiAnimatedNSView` 遮挡停表来守住滚动帧率与常驻功耗边界，后续新增复杂粒子形态须维持同等约束。
