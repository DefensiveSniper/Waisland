# 岛内代码块 B3「精灵窗标」像素窗
> 状态：done
> 立项日期：2026-08-15
> 改动日期：2026-08-23


## 背景与决策

表格换 B 案像素窗后（docs/done/island-md-table.md），代码块跟进同一家族语言。
设计稿 `docs/mockups/island-code-block.html` 两轮迭代：
第 1 轮三案（A 窗内精灵 / B 窗头带 / C 窗顶精灵）选定 B；
第 2 轮以 B 为基准线细化三变体（B1 基线 / B2 三色点 / B3 精灵窗标）选定 **B3**：
精灵 16px 居窗头左（窗口 icon 位）+ 语言名随右，复制钮 hover 落带右，无点位。

## 实现（2026-08-15）

- **窗头带 = 26px 定高占位空行**（`mdCodeTitleRow`）：进文本流但被
  `plainText(from:in:)` 剔除——拖选复制只有代码；精灵/语言名/带底像素虚线全由
  `MarkdownLayoutManager` 锚这一行自绘。弃用 paragraphSpacingBefore 方案
  （首段行为不可靠）。
- **宽度自适应**：`max(最长行实测宽, 窗头最小宽, 140)` 钳到气泡可用宽；
  折行靠 `tailIndent = (1 + 窗宽 - 内边距) - 可用宽`（负值以容器右缘为基准）。
  代码测宽用 `rawTextWidth`（不剥标记，星号/反引号是真字符）。
- **`mdCodeFrame` spec**（窗宽+语言）替代 mdCodeBackground/mdCodeLanguage 两键；
  语言标签 overlay（MarkdownCodeLanguageLabel）与首行 lane 缩进机制整体退役，
  overlay 只剩复制按钮，落点 `codeButtonRect`（窗头右侧，与窗头绘制同源几何）。
- SwiftUI `CodeBlock` 同步 B3（共用 MarkdownTableStyle 令牌 + PixelWindowShape/
  PixelDashLine/PixelSpriteStatic），探针量可用宽、窗体收拢。

## 验证

- `swift test` 179 例全过（改写 2 例：窗头复制剔除、窗宽收拢断言；
  顺手机械适配 SlashCommandTests 的 LearnedSkill 新签名 subtitle/sourceGoal）。
- 快照：`markdown`（swift 短块收拢+窗头三件套）、`markdown-citations`（单行 http
  块）、新增 `md-code` 场景（无语言裸块窗头只剩精灵 / 超长行钳宽折行）。
- 完成时间：2026-08-15。待开发者真机手测后移入 done/。

---

## 第二轮：终端网格 + 不折行横滚 + 围栏剥缩进（2026-08-22）

### 触发

真实会话（`rollout-2026-08-22T15-01-41-01a02846`）里一张中西混排的 ASCII 时序图整块散架，
同一条回复里嵌在列表项下的 ```json 块又不顶格。查下来是**三个独立成因**，模型原文没问题：

1. **软折行**：最长行网格宽 845pt，窗内可用 ~585pt，`tailIndent` 把它折成两行 —— 字符画
   的全部信息量都在列对齐上，折一次就毁。
2. **CJK 不是双宽**：`monospacedSystemFont` 不含 CJK 字形，回退 `.PingFangUITextSC` 后
   实测中文 11.918pt / ASCII 7.418pt = **1.607 倍**，而字符画按终端约定（汉字 = 两列）画。
   即使不折行，每个汉字也让同列竖线漂 2.9pt。
3. **围栏不剥缩进**：块解析器是扁平的，`code.append(lines[i])` 原样收行，嵌在列表下的
   围栏带着 5 列容器缩进进了窗内。

### 前人做法（调研结论）

- **横滚**：Web 侧（GitHub / swift-markdown-ui 的 `codeBlock` 换 `ScrollView(.horizontal)`）
  一致选择「代码块 = 自己的横向滚动区」，不折行。
- **CJK 双宽**：TextMate PR #1331 把 `is_east_asian_width()` 判出的字符加 kern 补到双宽，
  正是「字体没 CJK 字形 → 回退字体步进不对」这同一个病；讨论区留下的坑是 emoji 要排除、
  UTF-16 代理对别按码元遍历。codex TUI 走 `unicode-width`（UAX #11），但那是终端单元格语义，
  GUI 里字体说了算。
- **剥缩进**：CommonMark 0.31.2 fenced code blocks —「开栏前有 N 列缩进，则每行内容剥掉至多 N 列」。

### 实现

- **`MonoGrid`**（新增）：按**实测步进吸附到最近整格**，差值用 `.kern` 补。不查 UAX #11 硬表——
  要对齐的是当前回退字体的实际步进，硬表会和回退字体打架；同时天然覆盖 emoji / 制表符画线 /
  组合记号（近零宽记 0 格）。连续同补偿量的字符合成一个 run，纯 ASCII 代码零额外 run。
  窗宽测量一并改走 `maxGridWidth`（`rawTextWidth` 会低估含 CJK 的行，窗会画窄）。
- **不折行**：代码段 `lineBreakMode = .byClipping`，删掉负 `tailIndent`。实测 TextKit 1 在
  byClipping 下**整行只出一个 line fragment 且字形位置是自然位置**（`boundingRect` 会被容器
  钳住，但 `location(forGlyphAt:)` 不会）——所以无需加宽 textContainer，横滚是纯绘制层的事。
- **横滚**：`MarkdownLayoutManager.drawGlyphs` 按 `mdCodeFrame` 切段，代码段裁到内容盒
  （内边距围出，不是窗框——字形滚进滚出停在内边距上，不贴边框）再按 `spec.scrollX` 平移；
  选区高亮在 `fillBackgroundRectArray` 同口径平移+裁剪；窗底内缘按比例画滑块指示条；
  `SelectableMarkdownTextView.scrollWheel` 仅在横向分量占优且指针命中可滚窗时消费事件，
  其余回落给会话区纵滚。位移状态挂在 `MarkdownCodeFrameSpec`（引用类型，整块共享一份）。
- **剥缩进**：`MarkdownParser` 记开栏缩进列数（制表符按 4 列停位），逐行剥至多 N 列，
  跨过边界的制表符补回空格。SwiftUI `CodeBlock` 同步（共用解析器 + MonoGrid + 横向 ScrollView）。

### 取舍

- 代码块里的中文一律按两格排，注释会比以前松 —— 这是终端语义，也是列对齐的代价。
- 横滚位移不跨重渲染保留（流式重渲会归零）；块级缓存命中时位移原地存活。

### 验证

- `swift test` 249 例全过。新增 `MarkdownCodeLayoutTests` 10 例：剥缩进 4 例（列表内嵌 /
  浅缩进不吃正文 / 顶格块不动 / 制表符停位）、网格 3 例（**每个字形的 x 必须是单元宽整数倍**
  这条充要条件、等列数等宽、纯 ASCII 零偏移）、横滚 3 例（byClipping 合同、位移钳制、
  命中测试坐标系）。改写 `MarkdownCodeCopyTests` 1 例（旧的 tailIndent 折行断言 → byClipping）。
- 快照：新增 `md-code-grid`（真实故障样本：时序图 + 列表内嵌 json），`md-code` 的超长行
  场景由「钳宽折行」改为「不折行横滚」。
- 完成时间：2026-08-22。待开发者真机手测（滚轮横推手感、指示条）后移入 done/。
- 归档：2026-08-23 开发者确认交付，移入 `done/`。真机手测项（滚轮横推手感、指示条观感）
  与「中文按两格排是否需要只对字符画开启」留作后续按需再议。
