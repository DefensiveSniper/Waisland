# Agent Note: 改宽时正文只重新折行，不重生字形

Status: implemented

## Problem

拖右侧面板的分隔条或拖窗口边缘改宽时，会话区和右侧 Markdown 预览明显卡顿，文本越长越卡。采样显示时间几乎
全花在 TextKit 重新生成字形上（`NSGlyphGenerator`、字体 cmap 查表），而不是折行。字形只取决于文本和字体，
与宽度无关，改宽时本不该重做。下面几个触发点叠在一起，每个正文视图每帧要把整篇字形重生一到三遍：

- **容器跟随视图宽。** 容器设了 `widthTracksTextView` 时，`NSTextView` 在改尺寸途中
  （`_setFrameSize:forceScroll:`）按旧几何取可见字形并补排。一篇 1 万字的文档改一次宽要 40–200ms；
  同一份富文本只改容器宽再排版，约 5ms。
- **宿主的自动缩放。** SwiftUI 宿主给被托管的 NSView 挂上宽高自动缩放。宿主改尺寸时，AppKit 先
  `resizeWithOldSuperviewSize:`，按旧差值把正文视图缩到错误宽度，`layoutHostedView` 再摆回正确宽度，
  于是每帧改两次宽。
- **排版前就标脏。** 改完容器宽、还没排版就标脏（钳代码与表格窗宽时 `needsDisplay = true`），
  `setNeedsDisplayInRect:` 会当场按脏区分段补排。补排途中 `_fillLayoutHoleForCharacterRange`
  反复作废并重生字形。
- **表格列宽跟宽度走。** 含表格的消息列宽随可用宽变化（`effectiveWidth` 按 8pt 取整）。宽度每跨一档，
  整条富文本重组、整段替换 storage，字形全部重生。

## Decision

### 改宽顺序（`MarkdownTextView.sizeThatFits`、`SelectableMarkdownTextView`）

- 文本容器不跟随视图宽（`widthTracksTextView = false`），容器宽由我们驱动。`sizeThatFits` 的顺序：
  1. 设容器宽；
  2. 需要时重组富文本；
  3. `ensureLayout`；
  4. 钳代码与表格的窗宽；
  5. 最后 `setFrameSize`。
- 覆写 `setFrameSize`：只在视图宽真的变了时，先同步容器宽并排版，再调 super。改完容器宽后，
  `NSTextView` 会顺手调整自身高度，同样走 `setFrameSize`。那一次若拿容器宽去比视图宽，
  会把刚设好的新容器宽拉回旧宽。
- 覆写 `resize(withOldSuperviewSize:)` 为空：尺寸只认 SwiftUI 的 `sizeThatFits` 与 `layoutHostedView`。
  在 `makeNSView` 里清空 `autoresizingMask` 不起作用，宿主会重新挂上。
- `clampCodeFrames` 标脏用 `setNeedsDisplay(bounds, avoidAdditionalLayout: true)`，并排在 `ensureLayout` 之后。
- **never：** 从改完容器宽到 `ensureLayout` 之间，不得请求重绘，也不得查询依赖排版的几何
  （`boundingRect`、`glyphRange(forBoundingRect:)` 等）。

### 拖动期间不重组（`MarkdownLiveResize`）

- **起止来源：**
  - 右侧面板分隔条 `ResizeEdge` 的 `onBegin`/`onEnd`，`onEnd` 延后一拍，等最终宽度先落到各正文视图上；
  - 窗口的 `willStartLiveResize`/`didEndLiveResize` 通知。
- **看门狗：** `begin` 起一个 0.5s 的看门狗，鼠标左键已松开就 `end`。漏掉松手事件时，表格也不会一直停在旧列宽。
- **拖动期间：** `sizeThatFits` 不调 `apply`，只重新折行。表格保持开始拖动时的列宽，宽过窗时在窗内横滚。
- **松手时：** `end` 发出 `MarkdownLiveResize.didEnd`。各正文视图的 Coordinator 若组合宽不等于容器宽，
  就按最近一次 `updateNSView` 的参数补组合，再 `invalidateIntrinsicContentSize`，让 SwiftUI 重新量高。

### 基准

`desktop-resize-bench`（`Support/SnapshotRenderer+DesktopShell.swift`）：

- **场景：** 离屏主窗口，会话区 12 轮回答，右侧面板打开一篇长 Markdown。
- **驱动：** 经 `@AppStorage` 把面板宽从 460 拖到 700 再拖回 460，每步 4pt。
- **计时：** 每步计一整帧「改宽 → SwiftUI 重排 → 绘制」，打印 avg、p50、p90、max。
- **收尾：** 结束后停在 560，出一张 `desktop-resize-bench.png`，用来核对松手后的补组合。

```sh
WAI_SNAPSHOT_ONLY=desktop-resize-bench WAI_SNAPSHOT_DIR=<目录> \
WAI_BENCH_DOCS=<面板文档>:<会话文档…> [WAI_BENCH_CHUNK=1500] [WAI_BENCH_ROUNDS=2] [WAI_BENCH_NO_DEFER=1] \
./.build/debug/Waisland
```

会话文档按空行切成约 `WAI_BENCH_CHUNK` 字一条回答，`0` 表示整篇一条。

## Consequences

- **收益：**
  - 同一离屏基准下（面板是一篇 1 万字文档，会话区约 1500 字一条），每帧平均从 HEAD `4efb3a6` 的约 104ms
    降到约 30ms。debug 与 release 结果相近，机器负载高时 28–35ms。
  - 单篇 1 万字文档一次改宽的排版约 6ms。
- **代价与已知上限：**
  - 拖动中表格列宽不变，松手才按最终宽度重排，会看到一次跳变。
  - 离屏结果仍高于 60Hz 的 16.7ms 预算。剩余开销是 TextKit 排版本身（约每千字 0.65ms），
    加上约 9ms 的 SwiftUI 与窗口固定开销，后者内容很短时也存在。
- **重访信号：** 再有拖动卡顿反馈，或要预览更长的文档时，先跑基准再动手。
- **约束：**
  - 新代码凡是在改完容器宽之后、`ensureLayout` 之前标脏或取几何，都会掉回慢路径。
  - `PlainSelectableText`（用户气泡）复用同一个文本视图类，`setFrameSize` 与 `resize` 的覆写对它同样生效；
    它本来就自己管容器宽。

## Verification

- `swift test` 全量 490 项通过。
- 离屏图 `markdown-table-*`、`markdown-code`、`desktop-reading`、`desktop-receipts`、`transcript-window`、
  `panel-file-markdown` 渲染不变；`desktop-resize-bench.png` 中两侧正文都按松手时的宽度折行。
- 拖动手感以真机为准，离屏基准只给量级。
