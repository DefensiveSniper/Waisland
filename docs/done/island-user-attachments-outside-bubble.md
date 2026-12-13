# 用户附件移出气泡外侧、贴最右

对应 `docs/bug-record/bug-record.md` §「用户上传显示问题」。

## 状态

doing —— 代码与离屏快照验证已完成，等待用户在真机手测确认。

## 问题

用户发出的图片/文件缩略图被包在用户气泡（半透明圆角背景）内部，跟正文挤在同一个框里；
且受气泡内边距影响，附件条并没有贴到消息的最右缘。期望形态与 WAI 侧镜像：WAI 的图片
是平铺在正文下方、贴最左；用户的附件应当挂在气泡**外侧下方**、贴**最右**。

## 改动

`Sources/Waisland/Views/Components.swift`

1. `MessageRow.messageBody`：附件 URL 上提到这一层统一计算。用户消息把附件从 `bubble()`
   里摘出来，放到气泡下方（`.padding(.top, 5)`），由外层 `VStack(alignment: .trailing)`
   完成贴右；WAI 消息保持原样（仍在平铺正文内，贴左）。
2. 气泡只包正文：`if !isUser || !visibleText.isEmpty` —— 纯附件的用户消息不再渲染一个
   只裹着缩略图的空气泡背景。
3. `bubble(text:attachments:)` 改为显式收附件参数（用户侧传空），去掉函数内部再读一次
   `imagePaths/filePaths` 的重复计算；「思考中…」的兜底判定同步改看该参数。
4. `BubbleAttachments` 加实测内容宽（`onGeometryChange` 量 HStack 宽度）：原先用
   「文件 chip 按上界 152」估算宽度并写死 `.frame(width:)`，靠左挂时多出的空隙看不见，
   一旦改成贴右就会在右侧留一段空白。ScrollView 在滚动轴上是贪心的，必须由外部钳宽，
   所以这里改成量到真实宽度再钳；估算值退为首帧兜底。超宽仍钳到
   `Layout.bubbleAttachmentsMaxWidth` 并转为横向滚动，行为不变。

## 验证

`WAI_SNAPSHOT_DIR=… ./.build/debug/Waisland` 离屏出图（`sent-attachments.png`），逐像素量右缘：

- 用户「正文 + 1 图 + 1 文件」：气泡右缘 x=1285，附件条右缘 x=1285 —— 完全对齐，附件已在
  气泡背景之外。
- 用户「纯附件无正文」（临时快照场景，验完已回退）：只出缩略图，无空气泡。
- WAI「正文 + 图」：仍是平铺正文 + 下方贴左的缩略图，未受影响。

`swift build` 通过。

完成时间：2026-08-06

## 追加：会话区附件块统一 32×32（2026-08-06）

开发者要求把会话区里显示附件的方块固定成 32×32，图片与文件同尺寸，WAI 发回的图片一并生效。

- `AttachmentThumb` 加 `size` 参数（默认 48）：圆角与 `doc.fill` 图标按边长等比缩放
  （`size*3/16`、`size*5/16` —— 48 时仍是原来的 9 / 15，输入框外观零变化）。
  边长 < 48 时不再画文件名（32 见方放不下），退成纯图标方块，与图片块同形；
  文件名/路径仍在原有的 `.help(url.path)` 悬停提示里。
- `BubbleAttachments` 的块尺寸 48 → 32，并把上一节加的 `onGeometryChange` 实测宽度**撤掉**：
  两种附件现在等宽，自然宽可精确算出，贴右不会留空隙，不必再多带一份 @State。
- 输入框（composer）的附件条保持 48 + 显示文件名不变：那是发送前的确认位，需要看清文件名，
  且其行高写死在 composer 布局里。

验证：`sent-attachments.png` 逐像素量——两个块各 32pt 见方、间隔 6pt，整条右缘 x=1285，
与气泡右缘一致；`composer-attachments.png` 与改动前一致（48 块 + README.md 名字）。

完成时间：2026-08-06

## 追加：输入框附件条同步 32×32（2026-08-06）

开发者确认「文档图标 + 悬停提示」可接受，并要求输入框（composer）的附件条一并改成 32。
两处尺寸一致后，上一节加的 `size` 参数和「边长 ≥ 48 才画文件名」分支都没有调用方了，
按「不留投机配置」一并删掉，改为一个常量：

- `Layout.attachmentThumbSize = 32`（附件方块边长，输入框与会话气泡共用）；
  `Layout.attachmentStripHeight = attachmentThumbSize + 4`（方块 + 上下 1pt 内边距 + 2pt 松弛）。
- `AttachmentThumb` 去掉 `size` 参数与文件名分支：图片走缩略图，文件是同尺寸的纯图标方块，
  圆角/图标按边长等比（`side*3/16`、`side*5/16` → 6 / 10）；文件名和完整路径仍在 `.help(url.path)`。
- `IslandWindowController.targetFrame` 里附件条的窗口让位由写死的 `62` 改成
  `Layout.attachmentStripHeight + 10`（10 = composer 竖排间距），`SnapshotRenderer` 的
  快照窗口高度同步走同一公式——改块尺寸不会再漏改窗口高度。

验证：`composer-attachments.png` 输入框附件条为两个 32 方块、窗口高度同步收窄，正文与工具栏
未被裁切；`sent-attachments.png` 会话区维持 32 方块、右缘 x=1285 与气泡对齐。`swift build` 通过。

完成时间：2026-08-06

## 收尾（2026-08-06）

- 附件删除按钮（hover 才出现的 ✕）14pt → 12pt：32 的方块上 14 太压角。
- 本文档顶部的「doing」状态到此作废，本线交付完成，文档移入 `docs/done/`；
  真机手测由开发者自行打包验证。

最终形态（用户与 WAI 两侧一致）：
- 用户附件挂在气泡**外侧下方、贴最右**；纯附件消息不出空气泡；WAI 附件仍平铺贴最左。
- 附件块统一 `Layout.attachmentThumbSize = 32` 见方，图片是缩略图、文件是纯图标方块，
  文件名/路径走 `.help(url.path)` 悬停提示；输入框附件条同尺寸，条高与窗口让位统一走
  `Layout.attachmentStripHeight`。

完成时间：2026-08-06
