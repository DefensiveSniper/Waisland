# 岛内 Markdown 表格渲染 · B 案「像素窗」

状态：doing

## 背景

岛内 GFM 表格此前有两处渲染、两种毛病：

- NSTextView 主路径（岛内正文 + TurnViewer，`MarkdownTextView.swift` 的 NSTextTable）：列宽交给
  `automaticLayoutAlgorithm`，列宽与内容字符宽严重不匹配；每格画边框，竖线满屏、表头灰底大块平铺。
- SwiftUI 路径（设置页会话预览，`MarkdownTable.swift`）：白 4% 底 + 全宽分隔线，视觉平淡；
  列宽按「视觉长度」粗估加权，同样不贴内容。

设计参考 aicss.dev/components/data-table（外壳/内卡层次、muted 表头、数字右对齐），结合岛的像素精灵
语言出三案对比（见 `docs/mockups/island-md-table.html`），开发者选定 B 案「像素窗」，并补充两条硬要求：
**每张表右上角常驻像素精灵**、**通用性优先（不为特定表格特化）**；第 2 轮修订：**表宽按内容收拢，不铺满气泡**。

## 方案

单一事实源 `MarkdownTableMetrics`（`MarkdownTable.swift`），两条渲染路径共用：

- **列宽实测**：`NSAttributedString` 实测每格渲染宽（剥链接/粗体/反引号标记后测），列自然宽 = 表头与体格取大。
  装得下按自然宽收拢（表不铺满）；溢出时原子列（数字列/≤96pt 窄文本列）保宽，长文本列按比例分剩余并折行。
- **数字列识别**：非空体格全部可解析为数值（宽容 `$ ¥ € # + % k M B x ×` 与千分位）→ 右对齐 +
  `monospacedDigit` 等宽；GFM 显式冒号对齐优先，无冒号为 `.auto` 由度量解析。
- **像素刻度条**：数字列满足「≥3 个值、≥2 个不同值、全非负、非 1..n 序号列、车道装得下」才画；
  4px 方块条右对齐钉在数字车道左侧（右缘不随位数抖动），最大值行用 WaiInk running 蓝点亮，其余 mute 灰。
  只取首个达标列；装不下自动撤条退化为纯数字。
- **像素窗**：阶梯像素角（4px 两阶）容器 #141416、边 #2E2E32 1.5px；表头 11px #98989D，
  表头下 4/3 像素虚线（mute 50%）、行间 3/3 细虚线（白 7%）；右上角 16px 静置精灵（WaiInk standby 绿，
  单帧无计时器，点阵与 PixelLogo 站姿帧同源 `WaiSpriteStand`）。

### NSTextView 主路径落法

`appendTable` 仍用 NSTextTable（跨表连续选择/复制保留），改 `fixedLayoutAlgorithm` + 逐列绝对宽；
全部装饰不进文本流，经 `mdTableFrame / mdTableHeadRule / mdTableRowSep / mdTableSprite / mdTableBar`
属性交 `MarkdownLayoutManager.drawBackground` 自绘（与代码块底框/引用竖条同层）。要点：

- 局部重绘时 enumerate 得到「脏区∩属性区」，几何一律先扩 `longestEffectiveRange` 再取包围盒。
- 行分隔属性值用行号 NSNumber：相邻体行同色值会被 enumerate 合并成一段，分隔线会丢行。
- **真实可用宽必须穿进渲染器**：气泡真宽（实测 607pt）小于参考常量 `expandedWidth-24`（656pt），
  按常量画会把精灵/右边框画出容器被裁掉。`MarkdownNSRenderer.render` 增加 `availableWidth` 参数并进
  缓存键；`sizeThatFits` 首次拿到真宽即重渲，进程级 `lastMeasuredWidth` 让后续气泡首渲即真宽。

## 验证

- `swift build --product Waisland` 通过（看到 Linking）；`swift test` 179 例全过。
- 离屏快照（`WAI_SNAPSHOT_DIR`）新增 `md-tables` 场景 + 既存 `markdown-table` 场景：
  数字表（刻度条+榜首蓝+精灵）、纯文本显式对齐表（居中/右对齐、无条）、溢出长文表（折行、
  原子列保宽）、窄表（收拢到内容宽）四形态均符合设计稿；精灵越界 bug 由快照发现并修复。
- 完成时间：2026-08-14。待开发者真机手测后移入 done/。

## 追加 · 表头高度修订（2026-08-14）

真机手测发现右上角精灵被表头虚线穿过。修订：表头垂直内边距独立成 `headerVPad = 8`（体行仍 5），
表头虚线右端让出精灵车道（`tableRight - spriteReserve - 12` 处截止），两条渲染路径同步。
快照复验宽表/窄表右上角均干净；`swift test` 179 例全过，release 包已重打。

## 追加 · 表头再加高 + 几何锚点修正（2026-08-14）

开发者反馈表头仍矮（精灵顶格）。headerVPad 8→12（表头带内高 ~37pt，明显大于精灵 16pt）。
★根因补修：NSTextView 路径的 bandRect 是**字形包围盒，不含 text block 上下 padding**——
表头虚线要画在「字形底 + headerVPad」、像素窗顶要上移 headerVPad、底要下延 cellVPad，
否则 padding 全被留在框外、虚线贴字。精灵改锚 band.midY 居中。快照复验两形态；179 例测试过，release 重打。

## 交付确认（2026-08-14）

开发者真机手测通过（宽表/窄表/表头高度均确认无问题），移入 done/。

## 修复 · 长表格未渲染黑带（2026-08-25）

现象：长表格里出现整条未渲染的黑带，双击（触发局部重绘）才显示。

根因：**AppKit 对大文档按批绘制**——同一次 `draw(_:)` 内多次「drawBackground → drawGlyphs」。
像素窗底是**整块重填**，放在按批调用的 `drawBackground` 里，后一批的窗底会盖掉前一批
已画好的字。定位靠可复现探针：一次性绘制 vs 分两批绘制做像素比对，实测丢字 50%（7929/15774）。
（先后排除：布局残缺、绘制期强制布局、脏矩形→glyph 映射漏格、宿主几何脱节——均干净。）

修复：整块窗体装饰（表格窗框/表头虚线/行分隔/精灵/刻度条 + 代码窗框/窗头/横滚条）
从 `MarkdownLayoutManager.drawBackground` 移出，改由 `SelectableMarkdownTextView.draw(_:)`
在 super 之前**每个绘制周期只画一次**（`drawBlockWindows`）。行内小装饰（引用竖条、角标、
分割线）保留在 drawBackground——它们只覆盖自身 run，不跨批。

回归测试：`MarkdownBlockWindowDrawingTests`（长表 / 代码块 / 混排三例，断言分批与
一次性绘制逐像素等价）。全量 252 例通过；快照复验无视觉回归；release 已重打。

## 修复 · 黑带第二因：无字形横条（2026-08-25）

上一轮修了「同帧内被后批填充覆盖」，用户实测仍有黑带 → 存在第二个成因。

网络调研（Apple 开发者论坛）给了方向：macOS 会对大视图**分块（tiling）绘制**、
Monterey 起 responsive scrolling 改为**逐个可见细条重绘**——即脏矩形可能是很细的横条。
据此回查自己的代码，发现 `drawBlockWindows` 用「脏矩形里的 glyph」反推绘制范围，
而**表格的行间距与上下内边距是完全没有字形的横条**（实测一张 10 行表内有 12 条，
行间 8pt、表头带 12–14pt）。AppKit 只标脏这种条时，装饰层一无所获、整条不画 → 黑带。

修复：绘制范围改为**按几何**而非按字形——全量枚举块级窗体（一条消息内数量有限），
逐个算出窗体 box，与脏矩形求交后决定是否落笔；表内装饰（表头虚线/精灵/行分隔/刻度条）
限定在本表 range 内查找。同一块的所有 run 共享一个 spec 实例，枚举出的 range 即完整一块，
`fullRange` 反推随之取消。

回归测试新增 `testGlyphFreeStripsStillPaintWindowBackground`：逐条模拟「只标脏一条
无字形横条」，窗底必须落笔。灵敏度已验证（还原旧逻辑时 59 条不落笔）。全量 253 例通过。

## 修复 · 黑带第三因：绘制预算爆掉导致局部文字缺失（2026-08-25）

整行黑带修好后，用户实测仍有**局部矩形内文字不画**（窗底在、文字缺，双击恢复，
换个地方又冒出来）。这次不是绘制顺序问题，是**性能**：滚动时每帧的绘制超时，
系统合成不完整的帧。

实测（真实 NSScrollView + SwiftUI 宿主，25 行表）：每滚动一步触发 1 次 draw，
耗时 **3.7–9.9ms**，而 120Hz 预算只有 8.3ms。逐层拆解后三处优化：

1. **装饰几何缓存**：`drawBlockWindows` 原本每次重算整表几何（1.2–3ms/次）。
   改为布局后算一次 `BlockWindowPlan` 并缓存，失效挂在 `invalidateLayout` /
   `processEditing` / `textContainerChangedGeometry` 三个入口。
2. **像素装饰批量成路径**：虚线/精灵/刻度块原本逐个小方块各调一次 `fill()`，
   长表里上千次光栅化调用；改为攒成一条 `NSBezierPath` 一次填，并按脏矩形过滤。
   两项合计：装饰单次 1.2–3ms → **0.10ms**（10–30×）。
3. **单元格 block 空实现**（大头）：AppKit 会为**每个单元格**调用
   `NSTextTableBlock.drawBackground(withFrame:…)`，长表里这是与脏矩形无关的固定成本
   （实测禁掉我们全部自绘后，12pt 细条仍要 2.89ms）。窗体与分隔线全是我们自绘的、
   从未设过 block 背景色，等于纯白付费 → 子类化 `MarkdownTableCellBlock` 空实现。

结果：每步滚动 **9.9ms → 2.1ms**，落回预算内。全量 253 例通过，快照视觉零变化。

## 修复 · 第四因：两窗共享渲染宽度导致持续重渲（2026-08-25）

前三因修完仍残留「局部文字缺失、双击恢复、别处又冒」。这轮先做了两项排除：
① 用与真机同构的内容（5 列 + 大量 `<br>` + LaTeX + 长中文）**离屏整幅渲染，零截断**
→ 布局与全量绘制都正确，问题只在实时局部更新；
② `copiesOnScroll` 自 macOS 11 起**已废弃且无效**（NSClipView 恒定最小化失效区），
按 Apple 指引改为滚动时自己 `setNeedsDisplay(visibleRect)`，坏像素活不过一次滚动。

真凶是自己埋的：`MarkdownTextView.lastMeasuredWidth` 是**进程级静态**。岛（607）与
「本轮对话」窗（684）同时开着时，两边每个更新周期互相改写对方的宽度 →
两窗所有可见消息被整段重新解析 + 重排版，帧预算被持续打爆。
改为**每个视图各自的宽度**（取自自己的 composer），首渲用参考宽兜底、
`sizeThatFits` 用真宽校正一次即稳定。

回归测试 `MarkdownWidthStabilityTests`：两种宽度交替渲染必须各自命中缓存（重建次数 0）、
渲染缓存按宽度分桶互不覆盖。全量 255 例通过。

## 结论 · 关于 NSTextTable 的取舍

调研（Apple 论坛 + 开源实现）确认：**几乎没人用 NSTextTable 渲染 Markdown 表格**。
MarkdownUI 用 SwiftUI 视图画表；TextKit 2 路线自己重写表格布局（TextKit 2 不支持
NSTextTable）；Codex desktop 是 Electron，表格走 Chromium 的 HTML/CSS。
我们选它是为了「整条消息同一个选择域、可跨表连续拖选复制」。
若后续仍有渲染顽疾，durable 的解法是把表格移出文本流、做成独立视图
（`MarkdownTableView` 已存在），代价是选区不能跨表格边界。
