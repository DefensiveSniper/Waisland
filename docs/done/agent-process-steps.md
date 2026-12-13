# 岛内处理过程折叠（定稿方案 C）

- **状态**：done
- **立项日期**：2026-07-29
- **改动日期**：2026-08-27

---

## 终态摘要

**当前形态（2026-08-26 起）**：处理过程**按 circle 分批内联**——每批一个**常驻**折叠条目（收起一行摘要：单步报那一步、多步报「N 步 · 末步」，有失败缀 ⚠），排在它对应的正文段之前（工具先跑、文字后出），各批独立开合。流式期间已封板段的车道常驻，当前 circle 仍走踏步单行轮换（`AgentStepNowRow`）；末批等 turn 收尾才成条目。

条目**内联但不切断选择域**：车道是文本流里的定高占位行（`mdStepLane` + `mdCopyExcluded`），条目本身是浮在其上的 `NSHostingView`。拖选可跨 circle 连续，复制只带走正文。

**关键取舍**：

- **单一选择域不可牺牲**。这是贯穿整个 Markdown 层的总约束（表格选 NSTextTable、公式不引第三方排版引擎，都是为它让步）。所以条目**不拆视图**：车道以定高占位行进文本流、条目本身走 overlay 层挂载 —— 与代码块窗头带、表格/代码复制按钮同一套做法。车道带 `mdCopyExcluded`，拖选复制只带走正文。
- **circle 边界用 `segmentStepMarks: [Int]`**（每段封板时的 `steps.count`），与 `sealedSegments` 平行的消息级单一事实源。不给 `AgentStep` 加 `circle` 字段（2026-08-14 移除过一次，按步存冗余分组无收益）。
- 收起态是**常驻一行摘要**，不做 hover 才现身；中断收尾**不默认展开**（2026-08-26 用户裁决）。整轮底部的尾部箭头已随分批落地一并删除，入口只剩车道。
- **步骤的判据是「有没有语义内容」，不是工具名**。内核 `unified_exec` 的空 `write_stdin` 是纯轮询（等长时进程吐输出，一次安装几十次），不成行；带内容的写入（含 Ctrl-C 这类控制字符）才成行。实时链同口径：`commandExecution` 无命令正文即不成行。
- **详情窗只给进程真实输出**。unified_exec 给每次调用都裹了元数据头（`Chunk ID / Wall time / Process … / Original token count`），正文在 `Output:` 之后 —— 一律剥掉（`execOutputBody`，只在头 6 行内找分界）。长时进程的正文不在启动那次调用里，靠 `session_id` 把后续轮询的块并回启动行（`runningSessionID` 是唯一关联键）。

**已否证的死路**：

- ❌ **每段一个 `MarkdownTextView`**（2026-08-14 前的实现）：分 circle 插树只能靠拆视图，而视图边界即选择域边界 → 用户只能选中一个 circle。教训 = 凡要在正文段之间插可交互元素，一律走「文本流占位 + overlay 挂载」，不拆文本视图。
- ❌ **靠整轮底部单一入口替代分批**（2026-08-14–2026-08-26 的现状）：入口是 hover 才现的箭头，中断时那条常驻的处理中单行一消失，观感就是「步骤没了」——数据其实完整（已实测）。

**遗留问题**：

- 实时链单调用 code mode 程序仍是「父行 + 真实子行」两行，是否合并未定（沿用旧结论）。
- 车道条目高度是**算出来的**（`vPad 3 + summaryRow 20 + N × stepRow 21 + vPad 3`），与 `StepLaneRow` 的实际渲染高度靠约定对齐；若日后改条目样式（字号/间距/多行摘要），两处必须同步，否则占位行与条目会错位。
- 长时进程若**跨 turn 继续轮询**（中断后下一轮接着收），那些块并不回启动行 —— `stepIndexBySession` 存的是轮内下标，随 `finishTurn` 清空。实际影响小，未做跨轮追踪。

---

## 过程日志

> 以下为 2026-07-29 起的历史记录，仅追加。

### 2026-07-29 ~ 2026-08-23（旧式流水，原文保留）

## 交互定稿

- **处理中**：占据原「思考中…」的位置，**永远只有一行**——绿圈 + 当前步骤（沿用 statusText 词表）+「第 N 步」计数 + 已完成步骤的灰字滚动摘要。列表不生长，长 circle 不刷屏。
- **说明文字开始流式输出**的瞬间该行消失，步骤全量存档到该条回复名下；多 circle 的第 2+ 圈，单行轮换缀在已出正文的下方。
- **收起后零残留**：段落外观与改动前逐像素一致。hover 该消息 → 最后一个字符之后浮出**裸箭头 ⌄**（SF Symbols `chevron.down`，无圈无底）；点击箭头在**正文下方**以 **⎿ 缩进树（无框）** 铺开完整过程，再点收起（箭头翻转为 `chevron.up` 并常显）。
- **中途失败但最终成功**（重试后通过）：收起态不加任何标记；重试痕迹只在展开树里留 ⚠ 行 + 原因。真正失败的 turn 由报错横幅负责（⚠️ 文字缀正文结尾，见同日改动），不引入第二套图标。
- **turn 放大界面（TurnViewer）**复用同一 `MessageRow`，交互原样生效。
- 展开态是纯 UI 态（`MessageRow` 的 `@State`）：不入库、不进 rollout，行被 LazyVStack 回收或重启后回到收起。

## 数据流

```
内核 item/started|updated|completed（工具类 item）
  → AppServerBridge.stepSnapshot(forItem:completed:)      // 提炼快照
  → AgentEvent.step(AgentStep)                            // 同 id 重复推送 = 覆盖更新
  → IslandViewModel.upsertStep → ChatMessage.steps        // 事件顺序入档
```

- **步骤类型**：commandExecution / fileChange / webSearch / mcpToolCall / dynamicToolCall / imageGeneration / imageView。reasoning、plan、agentMessage 不算步骤（分别是思考、规划、正文本身），照旧只喂单行 `.status`。
- **AgentStep**（`AgentBridge.swift`）：`id`（内核 item id）+ `title`（statusText 词表）+ `detail`（等宽摘要：命令首行 / query / 文件名与 ±行数 / server）+ `state`（running/done/failed）+ `failureNote`（输出尾行、退出码、未获批准、MCP error 等）。
- **终态判定**：item 自带 `status`（inProgress/completed/failed/declined）优先；无 status 的类型（webSearch/imageView）按通知种类；commandExecution 补 `exitCode != 0`、dynamicToolCall 补 `success == false`、mcpToolCall 补 `error` 存在。
- **circle 划分不靠显式分组**：`ChatMessage.stepsTextMark` 水位 —— 正文每次增长时记下当时 `steps.count`；`steps[水位...]` 即「当前 circle、文字未出」的活动批（`liveSteps`），驱动单行轮换的显示与「第 N 步」计数。文字一出水位盖上来，活动批自然清空。
- **收尾归敛**：turn 结束（完成/失败/中止）把仍 running 的步骤收敛为 done，树里不留永转圈；真失败的步骤在 completed 快照里已是 failed。

## 渲染

- `Views/Transcript/StepRows.swift`：`AgentStepNowRow`（处理中单行）+ `AgentStepTree`（⎿ 缩进树）+ `StepSpinner`。岛内气泡与放大窗共用。
- 尾部箭头：`SelectableMarkdownTextView.setTrailingChevron/layoutTrailingChevron`——与代码块复制按钮同一套「glyph 定位子控件」做法，钉在最后一个非空白字符右侧、贴边收进不出容器；可见性由 SwiftUI 侧 hover/展开态经 `MarkdownTextView.trailingChevron` 参数驱动，AppKit 不自行跟踪鼠标。正文点击/拖选完全不受影响（避免与 NSTextView 文本选择抢手势，点击目标只有箭头本身）。
- 一个字没出 turn 就收场的边角：过程即全部内容，气泡里直接铺树（无箭头可挂）。

## 多 circle 分段（同日第二轮，用户追问后落地）

一轮 = 一条助手消息的转写层形态**不变**（turn 配对/resume/复制/反馈都建在上面），但渲染按段分块：

- **封板段 + 流式尾巴**：每段正文的 `item/completed` 带权威全文 → bridge 发 `AgentEvent.segmentSealed` → `ChatMessage.sealedSegments`。已封板的段固化成独立块（缓存渲染），各自的 ⎿ 树插在块下、逐块 hover/箭头/展开；**正在写的段照常从 `text` 尾部流式**——不牺牲流式（用户曾提议「等全量再显示」，实际不需要：已完成段天然原子出现，只有当前段需要流）。
- **渲染契约**：`text == sealedSegments.joined("\n\n") + [分隔 + 尾巴]`。前缀对不上（理论不可达，省略号占位段不封板即为此保证）→ `segmentsAligned=false` 兜底退回整条单块 + 全量树，宁可少分段不错切正文。
- **circle 归属**：`AgentStep.circle` = 步骤发生时已封板段数（bridge 侧 `stepCircle` 计数，随 turn 重置）；单行轮换的活动批/「第 N 步」仍走水位（每圈重置）。
- **顺带的性能收益**：旧版整条合并正文每 token 全量重排；现在只有尾巴块流式重排，封板块走缓存。
- 报错横幅落在封板段之后 → 横幅自然成为独立尾巴块，封板段不受污染。

## 已知边界

- 步骤不入库：`/resume` 重建的历史消息没有步骤与分段，折叠入口随之缺席（rollout 里其实有 response_item，可作后续增强）。

## 验证

- `Tests/WaislandTests/TurnStepsTests.swift`：17 条——stepSnapshot 字典提炼（失败尾行/退出码/拒绝/±行数/无 status 类型/非工具跳过）、VM 生命周期（同 id 覆盖、水位、二圈批、收尾归敛、与报错横幅共存、无字中止）、多 circle（封板/尾巴/圈归属/前缀兜底/封板后横幅）、箭头 glyph 定位、两个真实 AppServerBridge 端到端（假内核吐完整 item 生命周期，单圈与多圈各一）。
- 离屏快照：`WAI_SNAPSHOT_DIR` 新增 `steps-processing`（单行轮换实况）与 `steps-tree`（铺开树含 ⚠ 重试行）两景。
- hover 箭头需真机手测（离屏拍不到鼠标态）。

---

## 追加：树统一挪至回复最底部 + resume 步骤持久化（doing，2026-08-14）

用户裁定两点：①下拉树不再按段插在对应正文块下方，统一放在整条流式输出的最底部；②步骤要在 `/resume` 之后依然存在。

### 完成了什么

- **统一底部折叠**：`SegmentedReplyView` 重写——封板段照旧分块缓存渲染，但整条回复只剩一个折叠入口：hover 消息任意处，箭头浮在最后一个块的末字符后；展开后全部步骤（事件顺序，`message.steps`）以 ⎿ 树铺在最底部。岛内气泡与 TurnViewer 放大窗共用（同一 `MessageRow`）。展开/hover 仍是纯 UI 态。
- **`AgentStep.circle` 数据链整条删除**：唯一消费者是旧的按段插树。`AgentStep.circle`、`ChatMessage.stepsInCircle`、bridge 的 `stepCircle` 计数一并移除；`sealedSegments`（分块渲染性能）与 `stepsTextMark` 水位（处理中单行轮换）不受影响。
- **resume 步骤持久化**：不动内核、不加库——`SessionStore.transcript(of:)` 直接从 rollout 的 `response_item` 还原步骤（此前「已知边界」预告的增强）。`function_call`/`custom_tool_call` 建步骤，`*_output` 按 call_id 回填终态（头部元数据行解退出码，`rejected by user` → 未获批准），`web_search_call`/`image_generation_call` 单条即终态；`update_plan`/`request_user_input`/`request_permissions` 不算步骤，与实时 stepTypes 裁定一致。标题词表复用 bridge 同一套（`commandTitle`/`webSearchTitle`/`isImageTool` 等提为 internal，杜绝两套词表漂移）。一个字没出就收场的轮次落成纯步骤消息（与实时铺树行为一致）。`SessionMessage.steps` → `importSession`/手机恢复两条链路进 `ChatMessage.steps`。

### 验证

- `swift test` 全量 167 条通过；`TurnStepsTests` 增至 20 条——新增 3 条 rollout 重建回归（命令失败取输出尾行/hosted 检索 detail、apply_patch 摘要 ± 行数与「补丁未能应用」、被拒命令「未获批准」、update_plan 不算步骤、纯步骤轮次独立成档且不与下一轮串档）。
- `swift build --product Waisland` 出 Linking；`WAI_SNAPSHOT_DIR` 离屏快照 `steps-processing`（单行轮换缀在回复最底部）与 `steps-tree` 均正常。
- hover 箭头与展开树的真机手感待用户手测（离屏拍不到鼠标态）。

完成时间：2026-08-14。

---

## 追加：「处理中」单行改像素精灵 + 命令标题智能提炼（doing，2026-08-14）

用户反馈两点：①「处理中」显示要按岛的像素精灵重新设计；②「运行 export」「运行 set」「运行 for」这类首词标题看不懂在跑什么，显示逻辑参考 ref/ 的 codex、DeepSeek harness、claude code。

### 参考结论

- codex：Read/List/Search 由 parse_command 分类出动作标签；其余命令直接显示**真实脚本**（`Run <cmd>`，剥 `bash -lc`）。
- Claude Code / DeepSeek harness：Bash 工具入参带模型自写的 `description`，UI 显示命令+这句话。wai 内核工具无此字段（加字段要动内核 schema + prompt 同步），本轮不走这条，留作后续可选。

### 完成了什么

- **命令词提炼**：新增 `Model/CommandSummarizer.swift`——引号感知的分段/分词（未引号包裹的 `; | & 换行 ( )` 切段），跳过 env 赋值、export/set/if 等壳词、sudo/env/timeout 等包装器、旗标/纯数字/重定向；`for/case/read/test/cd` 等「参数不是命令」的词整段放弃；echo/printf 让位给后段真命令；路径取 basename。`prettyCommandName` 接入后 live 与 rollout 重建两路共用（`export FOO=1 && python3 gen.py` → 「运行 python3…」）。
- **单行轮换重设计**（`AgentStepNowRow`）：绿圈 spinner 换成**踏步 PixelLogo**（与岛左翼同一精灵，16px，running 蓝）；标题后补一段等宽的**真实命令/参数原文**（step.detail，中截断）——codex 显示脚本原文思路的单行版；「已完成」滚动摘要删除（信息量让位给命令原文，计数已表进度）。
- **配色归一 WaiInk 四色**：旧自绿 #2ee66b、琥珀 #e6b33d 移除；树内 spinner → running 蓝 279C，⚠ → waiting 橙 137C，遵守「岛上状态指示只用四色」。

### 验证

- 全量 `swift test` 179 条通过；新增 `CommandSummarizerTests` 12 条（export 链/set/for 循环/env 前缀/wrapper 链/绝对路径 basename/cd 参数不是命令/引号内分号/echo 让位/-lc 剥壳/无候选兜底/重定向）。
- 离屏快照 `steps-processing`：行显示为「踏步小机 + 编辑文件… + rollup.py + 第 1 步」，精灵与岛翼同源。release 已重打包（build/Waisland.app），真机动效待手测。

完成时间：2026-08-14。

---

用户确认交付（真机手测通过），文档移入 done/。完成时间：2026-08-14。

## 追加：多 circle 合并回单一选择域——跨段拖选/复制修复（doing，2026-08-15）

用户反馈：同一 turn 的多个 circle 流式输出后，鼠标只能选中**一个 circle** 的内容，无法跨段连贯拖选——这是本方案引入「每段一个 MarkdownTextView」时留下的毛病（当时步骤树要插在 circle 之间，必须拆视图；2026-08-14 树已统一挂回复底部，段间不再有任何视图，分段只剩流式缓存一个职责，但选择域仍被视图边界切开）。

### 完成了什么

- **新增 `Views/Markdown/MarkdownSegmentComposer.swift`**：把「封板段 + 流式尾巴」拼进**同一个** NSTextStorage。逐 token 更新只 `replaceCharacters` 替换尾段字符范围——封板前缀的排版、用户选区、按钮几何原地不动；段间用与段内一致的块间距空行分隔，纯文本与 `ChatMessage.text` 的 `"\n\n"` 合并契约一致（跨段复制出的正文自然带空行）。尾巴原文封板成段时 piece 原地复用（只追加新尾巴），但「稳定前缀边界后移」仍会上报，保证刚封板段的代码块按钮及时补建。
- **`MarkdownTextView` 输入改 `segments + tail`**：整条回复（所有 circle）进一个 NSTextView——一个选择域，跨段拖选/Cmd+C/右键复制连续；组合、增量、缓存档位判断全部下沉到 composer。`refreshCodeCopyButtons(enabled:upTo:)` 新增稳定前缀边界：流式中只扫封板前缀建按钮/角标（该范围字符位不随尾巴替换漂移），定稿后全量扫出——与旧分视图行为一致（封板段流式期间就有复制按钮，尾巴没有）。
- **`SegmentedReplyView` 简化**：删掉 ForEach 多块，正文只剩一个 MarkdownTextView；chevron 恒挂正文末字符（原「挂最后一个块」的判断消失）。防御兜底不变：封板序列与合并正文对不上时整条当尾巴单块显示。
- **快照夹具**：SnapshotRenderer 新增 `md-multicircle`（三段定稿回复：文字/代码/文字），锁住合并渲染的段间节奏与代码块按钮几何。

### 验证

- 新增 `MarkdownSegmentComposerTests` 9 条：组合契约（段间空行 = "\n\n"）、逐 token 替换点在前缀之后、封板过渡 piece 复用 + 前缀边界上报、同输入不动 storage（历史气泡选区不清）、宽度变化整条重组、收尾缓存翻转、跨段 plainText 复制、**前缀选区在尾巴更新中存活**、流式按钮只认封板前缀。
- 全量 `swift test` 188 条全绿（新增 9 条计入后的总量）；`swift build --product Waisland` 干净。
- 离屏快照：`md-multicircle` 三段连续排版正确（段距与块距同节奏、像素窗 + 复制按钮在位）；`steps-processing`（流式中单行轮换）、`markdown-citations`（角标+来源）、`turn-viewer`（放大窗宽度重排）均与改前一致。跨段拖选为交互行为，快照拍不到，真机手测待用户确认。

完成时间：2026-08-15。

## 追加：分割线字符行与段间隔复制污染——选取语义收尾（doing，2026-08-16）

用户反馈单选择域合并后的两个遗留：①有时出现「────────」单独一行（可选中、复制会带走）；②circle 间的换行空行会被选取高亮并复制出来。

### 根因

- 「────────」：Markdown 分割线（`---`/`***`/`___` 独占一行）在旧 SwiftUI 路径是画出来的 1px `Rectangle`，NSTextView 迁移时被降级成 8 个 `\u{2500}` 字符的文本行——进了文本流就会被选中复制。
- 段间隔：合并方案里 circle 间隔是一行真实的空行字符，选区高亮会盖上去，复制会多出空行。

### 完成了什么

- **分割线回归装饰绘制**：`appendRule` 改为 18px 定高空行 + `mdRuleLine` 属性（值为位置 NSNumber，相邻线不合并），通栏细线由 `MarkdownLayoutManager` 画（w(0.12)，与旧 SwiftUI 一致）；分割线两侧不再叠加块间距（build 循环跳过相邻 spacer）。该行只有 `\n` 参与复制→跨线复制得到与段落间一致的一个空行，不再有 ─ 字符。
- **段间隔复制剔除**：新增 `mdCopyExcluded` 属性；`MarkdownNSRenderer.segmentJoiner`（与 blockSpacer 同高 + 该标记）供组合器使用。`plainText(from:in:)` 跳过——跨段复制只留上一段行尾的**单个换行**，不再多出空行；段内段落间的空行复制语义不变（保 Markdown 段落分隔）。
- **选区高亮诚实化**：`fillBackgroundRectArray` 重写为**逐行拆分**——每行右缘钳到该行文字实际右缘（多行中段矩形不再统一取最宽行），整行被「复制剔除」覆盖的装饰行（段间隔/代码窗头）不画高亮——高亮范围与 Cmd+C 实际带走的内容一致。

### 验证

- `MarkdownSegmentComposerTests` 增至 10 条：跨段复制=单换行（storage 字符与复制文本分别断言）、分割线无 ─ 字符/带 mdRuleLine/跨线复制=一个空行。全量 `swift test` 189 条全绿。
- 离屏快照 `md-multicircle`：加入 `---` 段，细线通栏渲染正确，行内代码 `` `---` `` 保持字符原样（只有独占一行才算分割线）。
- release 已重打包（build/Waisland.app）。选取高亮与拖选复制为交互行为，真机手测待用户确认。

完成时间：2026-08-16。

---

用户确认交付（真机手测通过：跨 circle 拖选/复制连贯、分割线细线化、段间隔不再被选取复制），文档移入 done/。完成时间：2026-08-16。

---

## 步骤呈现：code mode 分流 + 悬停小窗 + 详情窗

### 背景

步骤标题一直走 shell 词表提炼。code mode 开启后，`exec` 的输入是 JS 源码而非 shell，两处提炼失手：`set -euo pipefail` 被吃成「运行 pipefail」（`set` 误列在 skipTokens，扫过旗标落到选项名），`// @exec: {...}` 被吃成「运行 /」（`//` 当路径取 basename）。行尾摘要则把整行 pragma JSON 糊出来。

### 完成了什么

- **shell 词表修正**：`set` 从 `skipTokens` 移到 `segmentKillers`——该段只有选项，整段放弃去下一段找真命令。
- **exec 分流（A+B 合流）**：新增 `CodeModeSummarizer`。标题取 pragma 的 `description`（内核提示词已声明该字段「shown to the user in the UI instead of raw code」），行尾取脚本里第一个真实 `tools.*` 调用 + 其余计数——意图读得懂，真实调用可对账，模型措辞漂移时不至于只剩一句自述。pragma 可选，故 `tools.*(` 调用形态也算 exec 判据。
- **两条链共用派生**：`AppServerBridge.commandDetail` 由实时 `stepSnapshot` 与 resume 的 `SessionStore.rolloutStep` 共同调用。此前两条链各写 detail，resume 出来的历史步骤停在旧词形。
- **省略号按 state 走**：`AgentStepTree.displayTitle` 先剥掉词表自带的「…」，再按 `state == .running` 补。因此数据层不再截断 description——省略号只表示进行中，塞截断标记进去两种含义会混。
- **悬停**：行整体加深（标题 0.55→0.92 / 摘要 0.36→0.62 / ⎿ 0.22→0.4 + `white 0.07` 底），并弹完整信息小窗 `StepHoverTip`。小窗是独立 borderless + nonactivating panel（与引用角标气泡同体裁）——转录区是滚动视图，子视图气泡会被裁掉；`ignoresMouseEvents` 防止盖住下一行时掐掉那行的 hover。内容按调用切块：括号配平扫出 `tools.NAME(ARG)`，主参数（cmd/command/input…）取 JSON 解出的原值（`\n` 转义随解码还原），其余键压成一行。
- **点击详情窗**：`StepViewerWindowController` + `StepViewerView`，与「本轮对话」窗同一套开合编排（收缩/展开通知 + 黑壳转场），但各自一扇窗——turn 窗里点开某一步不该顶掉那一轮。三段：输入（exec 按调用切块，上限全放开）、输出（新接 `aggregatedOutput`，20k；此前只从输出抠一行当失败原因，其余全丢）、失败原因。选中态下放到每个 Text，不在外层共用一层。
- `AgentStep` 增 `full` / `raw` / `output` 三字段承载上述三层。

### 验证

- `CodeModeSummarizerTests` 12 条 + `CommandSummarizerTests` 13 条：exec 标题/行尾/悬停全文、嵌套括号不截断参数、JSON 主参数还原换行、真 shell 不被误判成 exec、resume 链与实时链的 title/detail/full 逐字相等（为此 `rolloutStep` 放开到 internal）。全量 `swift test` 204 条全绿。
- 离屏快照 `step-viewer`：嵌套 shell 参数摊开成多行、其余键折成一行、输出段渲染正确。
- 真实数据取自 rollout 落盘核对（`custom_tool_call` 的 `input` 字段）。
- 已重打包 build/Waisland.app。悬停与点击为交互行为，真机手测由用户确认。

完成时间：2026-08-17。用户确认交付。

## 追加：工具步骤的输入输出接上内核真实字段（2026-08-19）

### 根因

详情窗上一轮只给 `commandExecution` 接了输入输出，其余工具类型的 `raw`/`output` 一律留空。`StepViewerView` 的输入取值是 `raw ?? full ?? detail` 回退链，MCP 步骤于是回退到了 `detail`——而 `detail` 装的是 server 名。用户看到的「输入 = waisland、没有输出」，不是取错字段，是压根没取。

### 完成了什么

- **MCP / dynamic 工具**：`arguments` 进 `raw`（缩进 JSON、键排序），`result.content` / `contentItems` 的文本块进 `output`。图片与资源块只留 `[图片]` 占位——base64 动辄上兆，铺开会把有用的文本挤没。
- **行内摘要改吃参数**：新增 `toolCallDetail` / `toolArgsSummary`。先给主参数值（query/q/prompt/text/path/url/name/command/input 挑第一个有值的），其余按 `k=v` 补齐，来源 `· server` 殿后——与检索行的 `· provider` 同排法。此前 MCP 行只有一个 server 名，说明不了这次调用在做什么。参数值借 JSON 编码器出真值，布尔不写成 1。
- **检索来源表进输出**：客户端 provider（brave/豆包）的 `sources` 一直只喂引用角标反查表，没进步骤。现在渲染成带编号的来源列表，编号沿用结果自带的 `ref`，与正文角标 `[[N]]` 同序。
- **hosted 一档确认无输出可展示**：内核 `event_mapping` 对 hosted 分支写死空来源表并注明「结果不回流内核」，rollout 的 `web_search_call` 也只有检索词。不编造输出。
- **多条检索词摊开**：hosted 一次常发多条 query，行内只放得下第一条，现在详情窗逐行列全。
- **两条链共用同一套派生**：`rolloutStep` 改调 `toolCallDetail`，server 从 `namespace` 剥 `mcp__` 前缀取；resume 的输出做归一——MCP 的 `Wall time:/Output:` 壳与客户端检索的整块 JSON 都压成与实时链同一份文本。识别不出就保留原文，普通命令吐的 JSON 数组不会被误判。

### 验证

- `TurnStepsTests` 新增 11 条：两条链的输入输出、行内摘要词形逐字相等、布尔与嵌套值、截断才给悬停、图片块不刷屏、shell JSON 不被当成内容块、hosted 不编造输出。全量 `swift test` 227 条全绿。
- 归一逻辑的字段假设拿真实 rollout 核对：MCP `recall` 一条、客户端检索一条（8 条结果，`ref/title/url` 齐全）、hosted `web_search_call` 三条（确认只有 query/queries）。
- 已重打包 build/Waisland.app。详情窗与行内摘要为交互行为，真机手测由用户确认。

完成时间：2026-08-19。用户确认交付。

## 追加：code mode 父子树的详情窗补全（doing，2026-08-23）

### 根因

四条 trace 四种表现，同一个病根：**详情窗拿到的不是不删减的那一份**。

- **子行输入近乎为空**：`execChildSteps` 只给静态子行填了 `detail`，`raw`/`full` 留空。`StepViewerView` 的取值链是 `raw ?? full ?? detail`，于是整段 ssh 脚本退回到行内那句 60 字摘要——用户看到的「输入 = `set -euo pipefail`」，是回退链的产物，不是取错字段。
- **plan 在详情窗里也被截断**：`renderArgument` 的次要参数写死 `clamp(…, 60)`，`limit` 传不进去。父行详情窗按 `limit=.max` 取全文时，主参数放开了、次要参数没有；`update_plan` 恰恰没有主参数（`explanation`/`plan` 都是次要键），于是整块 plan 只剩 60 字。
- **规划中子行同样不完整**：上面两条叠加——子行退回 `detail`，而 `detail` 本身又是那条被截到 60 字的 `· k=v` 压缩带。
- **父行没有输出**：rollout 里 exec 的 `custom_tool_call_output.output` 是**内容块数组**（`[{type:"input_text",text:…}]`），不是字符串；`as? String` 直接整段丢弃。实测本机 2026/08 的会话里，429 条 `custom_tool_call_output` + 482 条 `function_call_output` 是数组形态（exec 与 computer 都在内），这些步骤 resume 后一条输出都没有。

### 完成了什么

- **详情窗模式贯通到每个参数**：`renderArgument` 认 `limit == .max` 为详情窗——次要参数不再截断、各占一行、结构化值（plan 数组等）铺成多行 JSON（键排序，否则同一次调用每次重建换词形）。`·` 记号两种模式都留着，不然这几行会被读成脚本正文。
- **静态子行补输入原文**：新增 `CodeModeSummarizer.callSource`（还原成 `tools.NAME(ARG)`）与 `callBody`。子行的 `raw` 就是这一次调用本身，详情窗因此与父行走**同一条渲染路径**，两级不会各写一套；行内已是参数全部时不给 `full`，与命令行同一约定（不弹只多一个工具名的空气泡）。
- **`explanation` 提为主参数键**：`update_plan` 里只有它是人话。行内摘要从 `· explanation=…  · plan=[{"step":…` 变成直接读那句意图，详情窗也把它放在首行。
- **内容块数组的输出接住**：新增 `SessionStore.rolloutOutputText`，字符串直用、数组取文本块拼接；图片块只有 base64，不进正文。这条同时救活了 computer 等所有数组形态输出的详情窗。
- **实时链的父行也带输出**：exec 不产出 thread item，输出只能从 `cellEnd` 旁路带。内核 `emit_cell_end` 增 `output` 字段（`cell_output_text` 只取文本块），岛侧 `finishCodeModeCell` 透传进 `execParentStep`。不带的话，同一行「刚跑完点开没输出、隔天恢复会话点开有输出」。模型可见输出另加的 `Script completed / Wall time` 头这里不带——那是给模型的元信息。
- **MCP 子行标题对齐**：JS 里 MCP 工具叫 `mcp__<server>__<tool>`，实时链的 item 只有裸名。`nestedCallTitle` 剥前缀，两条链都说「调用 recall…」。

### 验证

- `CodeModeSummarizerTests` 新增 4 条（详情窗不留截断标记、子行输入含整段命令与次要参数、短调用不弹气泡、内容块数组输出还原），全量 `swift test` **233 条全绿**。
- 拿用户报障的那条真实 rollout（`rollout-2026-08-20T11-44-51`，13 次 exec）跑 `SessionStore.transcript` 端到端核对：四条 trace 全部铺全——子行给出整段 ssh 脚本 + `· workdir/· yield_time_ms`，plan 四步逐条列出，父行输出接上（`enabled=disabled / active=inactive`）。
- 离屏快照两张：`docs/UI/macOS/step-viewer-parent-2026-08-23.png`、`step-viewer-nested-2026-08-23.png`（快照夹具 `step-viewer-nested` 已进 SnapshotRenderer，锁住子行这条回归面）。
- 内核侧 `cargo check -p wai-core` 通过。**实时链那半需要重新 `cargo build --release` + 重打包才生效**，resume 链的四条改动重打包 app 即可。

## 追加：单调用程序不再父子复读 + 规划不铺子行（doing，2026-08-23 第二轮）

### 用户裁决与追问

「把 resume 侧这行也去掉」——规划子行按顶层同一裁定（规划/提问/权限申请不算步骤）撤掉。
追问「父子 step 的输入一样、父有输出子没有，子 step 存在的意思是什么」——问到了点子上：**静态子行的意义只在「程序里有哪几步」，只有 ≥2 个调用时才成立**。单调用程序里它是父行的严格子集（输入逐字相同、没有输出、没有真实成败），纯复读。实时链的子行是另一回事，那是真实执行的 item（有输入输出成败，循环 5 次 5 行），保留。

### 完成了什么

- **规划/提问/权限申请不铺子行**：`SessionStore.nonStepTools` 一处定义，`rolloutStep` 与 `execChildSteps` 共用，顶层与 code mode 里同一裁定。子行 id 仍按原始调用序（`c#1`），过滤不移位。
- **单调用程序不铺子行**：`execChildSteps` 在 `calls.count > 1` 时才展开。
- **单调用时父行的行尾接管那次调用的摘要**：`callSummary` 认到只有一个调用就直接给 `callDetail`，不再写一行什么也没说的 `tools.exec_command(…)`。两条链共用同一处派生，父行天然同形。
- **行内摘要改取「实质命令行」**：`CommandSummarizer.isSubstantive` 复用既有的壳词/噪音词表（`set` 是 segment killer、`printf`/`echo` 是 noise），`callDetail` 与 `commandDetail` 的 shell 分支都改成「跳过壳词行取第一条实质命令」，一条都没有才退回首行。★**挑行必须在全文里挑再截**——先按 60 字截会把实质命令行连同壳词一起切掉（`set -euo pipefail` + `printf …` 就吃掉 60 字了）；`·` 开头的次要参数行不当候选。

### 效果（用户报障的那条真实会话，13 次 exec）

树从 26 行收成 13 行，且每行都说得出干了什么：

```
⎿ 运行代码  VPS 上的 gateway.example.com CPA 服务 内部回环      [输出 2338 字]
⎿ 运行代码  先确认两台主机与回环进程，避免误停其它服务。        [输出 49 字]
⎿ 运行代码  rg -n -i -C 3 'tokyo|japan|azure|gateway|…  [输出 7834 字]
⎿ 运行代码  ssh -o BatchMode=yes -o ConnectTimeout=12 root@…   [输出 1015 字]
```

改动前同样这几行是「运行代码 tools.exec_command(…)」+ 子行「执行命令 set -euo pipefail」——两行合起来仍看不出在干什么。

### 验证

- `swift test` **235 条全绿**（新增 2 条：单调用不铺子行且行尾接管、规划调用永不成行；3 条旧断言按新语义更新）。
- 真实 rollout 端到端复跑，输出见上。
- 快照 `docs/UI/macOS/step-viewer-child-2026-08-23.png`（多调用程序的子行详情窗，整段脚本铺全，标题栏摘要也从 `set -euo pipefail` 变成真正的 ssh 行）、`step-viewer-parent-2026-08-23.png`。夹具改名 `step-viewer-child`（单调用已无子行，旧夹具取不到子行）。
- 已重打包 build/Waisland.app。

### 遗留

- 实时链单调用程序仍是「父行 + 真实子行」两行（子行有真实输出与成败，循环时 N 次 N 行，不能按静态调用数压掉）。要不要在实时链也合成一行，取决于是否愿意丢掉「程序里 catch 住失败」这类差异，待定。

完成时间：2026-08-23。用户确认交付（本轮两段：详情窗补全 + 单调用不再父子复读）。

---

### 2026-08-26：按 circle 分批内联车道（形态回归，但保住单一选择域）

**背景**：用户先报「打断 wai 后被打断那轮的 steps 消失」。实测两条链后确认**数据一条都没丢**——实时链中断后气泡上仍是 `["a:done","b:running"]`、`isStreaming=false`；resume 链拿今天下午真实被 interrupt 的 rollout 重建，那一轮完整拿回 476 字正文 + 14 个步骤。真正的成因是**入口落差**：中断瞬间 `isStreaming` 翻 false，常驻的 `AgentStepNowRow` 立刻消失，而接替它的是 hover 才浮现的尾部 chevron。

**顺带查实并修掉的真 bug**：`cancel()` 开头就递增 `turnGeneration`，导致 streamTask 尾部的 `guard chat.turnGeneration == generation` 直接 return，把原本负责收敛的 `finalizeSteps` 一并跳过 → 中断那轮仍在跑的步骤永远停在 `.running`（树里一个永转的圈）。修法 = `cancel()` 自己补一次收敛。原有 `testAbortBeforeAnyTextKeepsSteps` 名为「中止」实发 `.done`，走的是正常收尾，真 `cancel()` 路径从未被覆盖；已补 `testUserCancelKeepsStepsAndFinalizes` / `testUserCancelAfterTextFinalizes`。

**用户裁决**：中断收尾**不默认展开**，尾部箭头维持 hover（形态不因中断而特殊化）。随后用户要求整体改成「每个 circle 都能打开本 circle 的 step」，对齐 Codex / Claude Desktop。

**关键纠正**：我原判断 Claude Desktop 跨 circle 选择是断开的，**用户以截图纠正——它是连续的**。这一条直接决定了架构：不能退回 2026-08-14 之前那套「每段一个 MarkdownTextView」（视图边界 = 选择域边界，正是当年只能选中一个 circle 的根因）。

**落地方案**：车道以**定高占位行**进文本流，条目本身走 **overlay 子视图** —— 与代码块窗头带、代码/表格复制按钮同一套做法。于是条目内联在正文段之间，而整条回复仍是同一个 `NSTextStorage`、同一个选择域。

- 数据层：`ChatMessage.segmentStepMarks: [Int]`，与 `sealedSegments` 平行，第 i 段封板时钉下 `steps.count`。`stepBatches` / `trailingBatch` 共用**单调钳位**后的 `batchBounds`（写测试时实测到：末批若直接取原始 `marks.last`，遇越界/倒序水位会与前一批重叠）。
- resume 链：`SessionStore` 原先把多条 `agent_message` 直接 `\n\n` 拼进一条正文、不产 `sealedSegments`，历史消息因此无从分批；现每条 `agent_message` 即一段封板并同步钉水位，两条链口径一致。
- 渲染层：`MarkdownSegmentComposer` 的输入从 `[String]` 升为 `[Item]`（`.text` / `.lane`），增量比较与缓存账不变；`MarkdownNSRenderer.stepLanePlaceholder` 产定高空行（`mdStepLane` + `mdCopyExcluded`）；`MarkdownStepLaneOverlay` 按 glyph 几何挂 `NSHostingView(StepLaneRow)`。
- 兜底：封板与正文对不上（`segmentsAligned=false`）时没有车道可挂，整轮步骤并进末批那一条，入口不缺席。

**验证**：`swift test` **293 条全绿**（新增 `StepLaneTests` 8 条，含「车道内联但复制只带走正文」这条核心承诺）。三张快照覆盖三种形态：`md-multicircle`（收起，三条车道分别是单步/多步/含失败步）、`md-step-lanes-open`（全展开，占位行撑开高度与条目内容对齐）、`md-step-lanes-live`（流式中：已封板段车道常驻 + 当前 circle 仍走踏步单行轮换）。

**排障留痕**：流式车道最初「拍不到」，一度以为 overlay 没挂上；诊断打印出 `laneRect=(0,0,400,22)` 且 `NSHostingView` frame 正确，才定位到是那张夹具窗口矮、会话区 `defaultScrollAnchor(.bottom)` 贴底，车道被滚出视口上方——**几何正确而肉眼不见时，先量 frame 再怀疑挂载**。该夹具本职是拍审批卡，已回退，另立 `md-step-lanes-live`。

**遗留**：尾部 chevron（`setTrailingChevron` / `layoutTrailingChevron` 及其 2 条测试）在生产路径已无消费者——整轮底部入口被分批车道取代。暂原样保留未删，待用户裁决。

完成时间：2026-08-26。待用户重打包后手测确认。

### 2026-08-26（第二轮）：删尾部箭头 · 车道贴紧正文 · 长时进程轮询不再刷屏

用户手测后三点反馈，逐条落地：

**① 删掉尾部整轮箭头**。分批车道已接管全部入口，`setTrailingChevron` / `layoutTrailingChevron` / `TrailingChevronState` 及其装配点整条删除（净删 ~90 行，含 2 条只测它自己的用例）。

**② 车道贴紧上下文字**。原先车道两侧各吃一个块间距（7），加上摘要行 22，视觉间隔 36。改为**车道不吃两侧段间隔**，留白收进占位行自身（`vPad 3 + summaryRow 20 + vPad 3 = 26`），正文段之间的节奏不变。⚠️ 连带修正 composer 一处隐含假设：`start` / `newStable` 原按「每两项之间必有一个 joiner」推算，跳过间隔后必错；改为 `lengths[i]` 记「该项含其前导间隔的总长度」，前缀长度直接求和。

**③ 长时进程的轮询不再成行**。用户截图里一个车道 14 步、其中 13 步是无 detail 的「执行命令」，点开详情只有 `Chunk ID / Wall time / Process running with session ID` —— 那是内核 `unified_exec` 的运行时噪音，不是模型的工具调用。查真实 rollout 定性：`write_stdin` 共 60 次，**59 次 `chars` 为空**（纯轮询，只为等进程吐输出，`yield_time_ms` 30 秒一轮），仅 1 次是真写入（`\x03` = Ctrl-C）。

- 判据 = **有没有语义内容**，不是工具名：resume 链 `write_stdin` 从 `exec_command` 的 case 拆出，空 `chars` 直接不成步骤；非空才成行，标题走「写入输入…」（原先与 exec_command 混用 `commandTitle(cmd)`，空串兜底成「执行命令…」，正是那串噪音的来源）。
- 控制字符本身不可见，铺出来是空行 → `stdinDisplay` 给通名（`Ctrl-C（中断）` / `Ctrl-D（结束输入）` / `Ctrl-Z（挂起）`）。
- 实时链同口径：`commandExecution` 且无命令正文 → 不成行（模型的语义动作一定带命令）。
- **实测**：拿那份真实 rollout 重建，无信息的「执行命令」行 **59 → 0**，唯一那次 Ctrl-C 保留为「写入输入…」，总步骤 112。

**验证**：`swift test` **295 条全绿**（`StepLaneTests` 增至 12 条，新增轮询裁剪 4 条：空轮询不成步骤、真写入词形可读、实时链同口径、exec_command 不被误伤）。快照三态重出确认车道贴紧后排版正常。

完成时间：2026-08-26。待重打包手测。

### 2026-08-26（第三轮）：详情窗给进程真实输出，不是运行时账目

用户拿两张详情窗截图指出：`输出` 栏里是 `Chunk ID / Wall time / Process running with session ID / Original token count / Output:`（且 `Output:` 之后是空的），全是信息流而非真正的输出。这正是上一轮记进遗留项的那条，本轮解决。

**两层成因，都在 unified_exec 的输出协议上**：

1. **元数据头没剥**。`applyRolloutOutput` 把 output 原文整份存进 `step.output`，头部只拿来解退出码。而 unified_exec 给**每一次**调用（不只长时进程）都裹了这个头，正文在 `Output:` 之后 —— 所以几乎所有步骤的详情窗都顶着一段运行时账目。
2. **长时进程的正文根本不在启动那次调用里**。启动只回「进程已启动 + session ID」，真实输出靠后续轮询分块收；而上一轮把轮询行裁掉后，那些块也一并没了去处 → 启动行的输出恒为空。

**修法**：

- `AppServerBridge.execOutputBody` 剥头，只在**头 6 行内**找 `Output:` 分界（正文里同形的文本不误伤，无头则原样返回）；两条链共用。
- `runningSessionID(in:)` 从启动行的头部取 session id —— 这是把后续块并回启动行的**唯一关联键**（轮询调用的 `args.session_id` 与之对应）。
- resume 链维护 `stepIndexBySession` / `sessionByPollCall` 两张表：轮询调用记归属但不成行，其 output 经 `appendExecChunk` 只取正文追加进启动行，并在末块的 `exited with code N` 上补终态（长时进程的成败在最后一块才揭晓）。两表随 `finishTurn` 清空 —— step index 是轮内下标，跨轮失效。
- 实时链 `aggregatedOutput` 同样剥头，两条链口径一致。

**实测**（同一份真实 rollout）：112 步中 104 步有输出，**仍含元数据头 = 0**；长时进程的启动行拿回了真实内容（`torch 2.11.0+cu128 cuda True device Tesla T4`、`rfd3 --help` 全文 18692 字、`foundry install` 全过程等）。

**验证**：`swift test` **299 条全绿**（`StepLaneTests` 增至 16 条，新增 4 条：剥头、无头/深处同形文本不误伤、session id 解析、以及一条端到端 —— 造「启动 + 两块轮询」的 rollout，断言轮询不成行且两块正文都并回启动行、头全剥掉）。新增快照 `step-viewer-longrun` 复刻用户截图那一类。

完成时间：2026-08-26。待重打包手测。

### 2026-08-26（裁决）：「回复中」保持隐式，不进步骤流

用户指出「回复中」不出现在进行中的 Current step，只在岛左翼显示。查证确认：`statusText` 把 `agentMessage` 映射成「回复中…」走 `.status` 通道到 `statusLabel`，而 `stepSnapshot` 的 `stepTypes` 白名单里没有它，故不成步骤 —— 这是 2026-07-29 的原始裁定，且**同样隐式的还有 `reasoning`（思考中）与 `plan`（规划中）**，不止「回复中」一个。

**裁决：维持现状不改。** 判断依据是「有无可见产物」：「回复中」发生时正文正在往外流，正文本身就是这个状态的产物，再补一行等于同一件事说两遍。（相比之下「思考中」没有可见产物，才是真正的信息空窗——但那是另一个话题，本轮不动。）

评估过的两条改法一并记下，日后若翻案不必重推：① 把 `agentMessage` 加进 `stepTypes` —— 代价是它会成为无 detail 的行夹进车道，且 rollout 里 `agent_message` 正是切 circle 的依据，变成步骤会与车道边界语义打架；② 只让 `AgentStepNowRow` 在 `liveSteps` 空且仍流式时兜一行 —— 纯 UI，不进 `steps`、不影响 resume 与切分，代价小但收益也只是填空白。

### 2026-08-27：交付确认

开发者真机手测通过（分批车道的展开/收起、跨 circle 连续拖选、详情窗输出）。状态 doing → done，移入 `docs/done/`。

摘要区结论未变，只更新状态与改动日期。三处遗留（车道高度靠约定与 `StepLaneRow` 对齐、长时进程跨 turn 的轮询块不回启动行、code mode 单调用父子行是否合并）留在摘要「遗留问题」，按需再立项。
