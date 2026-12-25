# 岛前端：选区取消不掉 / 选错行，与一轮性能修复

Status: implemented

## Problem

- 选中一段回复后点别处取消不掉，且有时选 A 行却高亮了别处。每条回复各是一个 `NSTextView`。
  点另一条消息时新视图接手焦点，旧视图的选区却**保留并照常画出**。点空白处没有视图接手焦点，
  选区也不清。离屏实测复现：点了 B 之后 A 的选区仍是 `{2,10}`，点空白后 A 依旧是第一响应者。
- 流式中拖选：每 100ms 的贴底 `scrollTo` 把内容从指针下推走，尾巴 `replaceCharacters`
  又让锚点处的字整体漂移，选区会扩到别的行。
- 代码块横滚后，字形被平移了 `scrollX`，命中测试却没跟着平移，点中的是横滚前那个位置的字。
- 用户气泡用 SwiftUI `Text.textSelection`，同样点别处取消不掉，并且和相邻回复的选区互不知会。
- 收缩/展开拖尾：mask 是独立 `CAShapeLayer`，窗口逐帧改尺寸时每帧都起一段 0.25s 隐式动画，
  底部圆角一直追着窗口边缘跑。展开落定那一帧还要同步消化积压的布局、整树重画，
  外加两次无效的微滚。
- 会话内卡顿：
  - 流式尾巴每 80ms 整段重解析重排，O(n²)。12k 字时单次约 13ms 渲染加 11ms 排版（debug 构建）。
  - 步骤车道每次刷新都整批重建 `NSHostingView`。
  - 每个懒加载行先按参考宽渲一遍，再按真宽重渲一遍。
  - `ResponseArea` 把流式 revision 当作 body 依赖。
  - 后台会话的每个事件都触发整个 VM 重算。
  - 助手行也跟踪 hover。
  - 悬停小窗每次都新建 `NSPanel`。
  - 滚动时所有可见文本视图每帧整块标脏。

## Decision

- **选区**
  - `SelectableMarkdownTextView.resignFirstResponder` 在普通失焦时收起选区。桌面会话的[引用气泡](2026-11-14-selection-reply.md)接手焦点时保留对应选区，直到注释结束。
  - `IslandPanel.sendEvent` 判断按下点是否落在当前持有选区的文本视图之外，是就收起
    （焦点留在原处）。
  - 拖选期间 `isTrackingMouse` 闸住 storage 更新：推迟的参数存在 `Coordinator.pending`，
    松手后补上并 `invalidateIntrinsicContentSize`。
  - 贴底跟随看 `isAnySelectionDragActive` 暂停。
  - `MarkdownLayoutManager` 同时覆写 `glyphIndex(for:)` 和 `characterIndex(for:)`，
    给代码窗内的点加 `scrollX`，用 `hitShiftApplied` 防止转调时平移两次。
- **用户气泡**：新增 `PlainSelectableText`，复用同一个文本视图类。自然宽用
  `boundingRect` 量，不经文本容器量，因为容器跟视图宽走，量出来的是旧宽。
- **转场**
  - mask 改 frame/path 时包 `CATransaction.setDisableActions(true)`。
  - 隐藏的 Host 在转场中不跟着挪。
  - 展开前先 `prepareExpandedContent()`，落定时那次保留，只吃增量。
  - `refreshTranscriptDisplay` 去掉微滚，只标脏可见区。
- **流式**
  - `StreamingTailChunker` 把长尾巴切块。写完的块并入封板部分，各自缓存、原地不动。
  - 切点只取空行，且要求前文的围栏 / `$$` / `<details>` 已闭合，下一行顶格且不是
    列表 / 引用 / 表格。
  - 含引用角标的回复整段不切。
  - turn 收尾回到整段渲染。
  - 切块渲染与整段渲染的 `string` 逐字一致：块间隔与块内空行同高，只差复制剔除标记。
- **其余**
  - 车道 `reload` 结构没变就跳过，变了就复用宿主。
  - 理想尺寸探测（宽 nil/∞）不触发组合，首次组合等真宽。
  - `ResponseArea` 改用 `onReceive($revision)`。
  - 后台会话只在状态点 / 标题签名变化时转发。
  - 助手行不响应 hover。
  - 悬停小窗只 orderOut 不销毁。
  - 滚动只标脏块级窗体与可见区的交集（几何未算时保守整块）。
  - 胶囊两只像素精灵（左翼 PixelLogo、右翼 PixelEye）用 `PixelBeatSchedule`，只在眨眼起止、等待慢闪翻转、踏步换脚时出帧，
    不按固定帧率空转。每一帧都让整个岛窗口走一遍布局与渲染，空转会挤占同一主线程上设置窗等其它窗口的滚动；
    空闲时主线程占用约从 8.5% 降到 1% 以下（`sample` 4 秒对比）。

## 展开、输入与裁决

窗口形变期间保持正文布局稳定，动画完成回调必须属于当前过渡。展开审批详情时将新增高度计入面板边界。文件改动展示路径和变更规模，权限请求展示具体范围及理由。拒绝本次请求和中止整轮是不同操作，回包按原始请求种类编码。

粘贴只取纯文本，附件走独立入口。语音识别结果进入可编辑草稿，由用户决定是否发送。验证按键组合、焦点改变与录音取消时，检查原草稿和快捷键响应。

## Alternatives considered

- **选区高亮画到相邻行**:第一轮用离屏 `drawBackground` 扫 1590 例零误差而误排除;第二轮按用户截图
  在真窗口回放拖选复现 —— 像素对齐后系统交来的高亮矩形比行高略高、探进下一行,`fillBackgroundRectArray`
  按矩形反推行就把下一行同区间也涂上。已修:只认含选中字符且纵向过半落在矩形内的行
  (回归 `testHighlightRectBleedingIntoNextLineIsIgnored`,去掉修复即失败)。
- **点空白时 `makeFirstResponder(nil)`**：能清选区，但 Cmd+C 失去目标，焦点也悬空；
  改为只收起选区。
- **流式尾巴做前缀 diff + 增量 `replaceCharacters`**：要处理行内样式跨越切点等问题，
  复杂度远高于按块切。
- **转场改由 render server 跑外壳动画（窗口一次落定、layer 生长）**：根治主线程掉帧，
  但要重写协调器与自检不变量，本轮不做。

## Consequences

- 流式期间跨块复制时，块间只带一个换行（段间隔带复制剔除）；turn 收尾后恢复整段语义。
- `<details>`、`$$` 之外，其他跨空行的 HTML 块理论上可能被切开，目前未见。
- 回归测试：`IslandSelectionAndStreamingTests`，覆盖失焦清选区、点空白清选区、代码横滚命中、
  切块与整段等价、切点安全、切块随增长稳定、引用不切、每行只渲染一次、用户气泡收拢宽度。
- 交互与帧率离屏测不了，需要真机手测。
- 未做（已记录）：
  - PixelLogo/PixelEye 空闲 6fps 与 `drawingGroup`。
  - SessionStateDot 阴影动画。
  - GrowingTextView 无条件重算高度。
  - AgentTurnTextAssembler 每个 delta 都 join。
  - 「本轮对话」窗未接点空白清选区。
  - 窗口逐帧 resize 的架构问题。
