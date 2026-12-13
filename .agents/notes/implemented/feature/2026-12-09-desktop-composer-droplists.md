# Agent Note: 桌面端输入框「@」空间引用与「/」指令浮层

Status: implemented

## Problem

- 主窗口会话输入框的「@」引用候选只覆盖右侧面板标签（网页、终端、文件）与系统应用窗口，用户想在对话里直接指代某个常驻「空间」页面时只能手打名称或路径。
- 主窗口会话页的 `ComposerBarNSView` 此前以 `slashPalette: false` 隐藏了「/」指令候选浮层，导致非岛侧无法像灵动岛一样通过「/」浏览和补全内置指令、技能与 Playbook。

## Decision

### 1. 「@」引用新增「空间」分组（位于系统应用上一层）

- **数据源与排序**：`DesktopWindowContentView` 将 `navigation.spaces`（`SpacesModel`）注入 `DesktopSessionPaneNSView` 与 `TabMentionPicker`。每次触发「@」时按固定层次组装候选池：`右侧面板标签（网页 / 终端 / 文件） → 空间（按空间页用户顺序） → 系统应用窗口`，无空间时不显示空分组。
- **展示与筛选**：空间分组标题为「空间」，行内优先渲染 `SpaceIconCache` 缓存的 `icon.svg`（圆角裁切）并回退至空间 SF Symbol，右侧以尾省略显示空间说明（空则回退空间编号）；`matches(_:)` 同时匹配名称、说明与空间编号。
- **引用文本与跳转契约**：插入输入框与发送给模型的纯文本格式为 `@空间 <id>「<title>」 <folder>`（目录使用 `~` 缩写）。`TabReference` 解析出 `.space(id:)`，在输入框（`PathTokenAttachment.Kind.space`）与用户消息气泡（`TextSlugs`）中均渲染为可点击的 `wai-space://<id>` 空间小标签，点击经 `SpacesModel.openLink` 直达对应空间；因为 `TabReference.matches` 先于 `PathSlugScanner` 消费整段范围，不会把末尾目录重复拆成文件路径标签。

### 2. 非岛侧恢复「/」候选浮层（沿用「@」样式 + 动态宽度封顶）

- **统一浮层外观与主题联动**：抽出 `ComposerDroplistStyle` 承载 `#2C2C2C` 圆角卡片、边框、阴影、`NSTableView(.plain)` 配置、分组分隔线与 `.chatSlashAndSkeleton` 主题调色解析，由 `TabMentionPanelNSView` 与新增的 `DesktopSlashPanelNSView` 共用，并监听 `.waiThemeDidChange` 实时刷新（激活非默认主题时将 `composerFill` 合成至不透明深底，描边采用 `userBubbleBorder`、分隔线采用 `hairlineAccent`、选中与悬停采用 `accent` 微染与细框）；保留灵动岛侧既有 `SlashPaletteNSView` 不变。
- **动态宽度不超输入框**：`DesktopSlashPanelNSView` 基于当前过滤后的分组标题与候选项（用与行内一致的 `NSTextField.fittedWidth` 量宽）计算 `naturalWidth`，经 `preferredSize(maxWidth: colW)` 夹紧为 `min(max(minWidth, naturalWidth), floor(colW))`，确保在窄匹配时紧凑收缩、在长描述或窄栏时严格不超过当前输入卡宽度 `colW`。
- **交互、范围与互斥**：`DesktopSessionPaneNSView` 启用 `ComposerBarNSView(slashPalette: true)` 并挂载 `DesktopSlashPanelNSView`；`SlashCommandSpec` 通过 `islandOnly` 与 `SurfaceState.isIslandSurface`（`IslandViewModel` 覆写为 `true`）区分候选可见边界——灵动岛展示全部内置指令，桌面端隐藏已有独立 UI 入口的 `/new`、`/resume`、`/rename`，展示 `/side`、`/fork`、`/compact`、`/skills`、`/memories`、`/goal`、`/plan`、`/teach` 及技能/Playbook。`DesktopSlashPanelNSView` 通过 `CombineLatest4` 同步订阅 `SurfaceState` 与 `TabMentionPicker`，当「@」打开时自动让位隐藏，避免双浮层重叠；点击行仅调用 `slashComplete()` 且 `refusesFirstResponder = true`，不抢输入框焦点；切会话（`SurfaceState.switchTo`）与卸载会话页（`tearDown`）主动 `slashClose()`。
- **首帧滚动保顶**：`TabMentionPanelNSView` 与 `DesktopSlashPanelNSView` 在视图尚未完成布局前不触发 `scrollRowToVisible`，待 `layout()` 获得真实视口高度后再定位选中项，并在 `selection == 0` 或紧邻分组标题时保留顶部分组标题可见。

## Alternatives considered

- **在主窗口直接复用灵动岛的 `SlashPaletteNSView`**：改动量最小、无需新建 AppKit 表格视图；但灵动岛版本为半透明双行卡片（贴合刘海窄宽），与主窗口实底单行、蓝底高亮的「@」浮层视觉割裂，且不支持按候选内容动态伸缩宽度。
- **桌面端「/」浮层采用与「@」相同的 400pt 固定宽度**：布局最简单；但指令与自定义技能说明长度差异大，固定 400pt 在宽屏下会过早截断长说明，在单项过滤（如 `/fork`）时又显得空旷，因此改为自然宽度并封顶于输入框宽度。
- **「@空间」纯文本只放 `wai-space://<id>` 而不附目录路径**：链接更短；但模型修改空间页面文件时仍需再调一次 `space_list` 查目录，附上 `~/.wai/spaces/<id>` 可让模型一轮直达编号与磁盘目录，且 `wai-space://<id>` 跳转地址可由编号确定性还原。

## Consequences

- **收益**：主窗口会话输入框同时具备「@」空间引用与「/」指令/技能补全能力，视觉、键盘导航与非抢焦点击体验统一，动态宽度在各类窗口比例下均无溢出；相关决策详见 [会话区与右侧面板全量迁移至 AppKit](../../implemented/architecture/2026-12-03-appkit-session-and-right-panel.md) 与 [空间](../../implemented/feature/2026-11-27-spaces.md)。
- **代价与约束**：`DesktopSlashPanelNSView` 与 `TabMentionPanelNSView` 各自维护一套表格数据源与单元格视图，后续调整共有配色或行高时应统一修改 `ComposerDroplistStyle`；新增 `SpaceFiles.scheme` 标记为 `nonisolated` 供 `TextSlugs` 非主隔离文本装饰调用。
