# 输入框粘贴一律纯文本

对应 `docs/bug-record/bug-record.md` §「输入框原格式问题」。

## 状态

doing —— 代码与自动化回归已完成，等待用户在真机手测确认。

## 问题

从网页 / Word / 备忘录复制的文本粘进岛的输入框，会**保留来源格式**：字体、字号、颜色
各不相同，输入框看上去一团花。

成因在 `Sources/Waisland/Views/GrowingTextView.swift`：`textView.isRichText = true`
（skill chip 是 `NSTextAttachment`，需要富文本承载），于是 NSTextView 默认粘贴会优先读
剪贴板里的 RTF/RTFD/HTML 表示，把来源样式一并带进来。ComposerView 的 ⌘V 监听只拦文件与
图片，纯文本走 `return event` 交还系统默认粘贴——就是这条路径。

**顺带修掉的一个内容级问题**：粘贴的富文本若含图片，会在输入框插入普通
`NSTextAttachment`；`Coordinator.plainString` 对非 skill-chip 的附件取
`attributedSubstring().string`，结果是 `U+FFFC`（OBJ 替换字符）**混进真正发给模型的正文**。

## 参考：ChatGPT 桌面端怎么做

`/Applications/ChatGPT.app` 的 `app.asar` 里，composer 是 ProseMirror，启动时
`view.setProps({ clipboardTextSerializer, transformPastedHTML })`；`transformPastedHTML`
用 TreeWalker 遍历粘贴进来的 DOM，逐条清掉 inline 样式：

```js
e.style.color=``; e.style.backgroundColor=``; e.style.fontFamily=``;
e.style.fontSize=``; e.style.lineHeight=``; e.style.textDecoration=``; e.style.textShadow=``
```

即**保留 schema 内的结构（段落/列表/粗体），来源字体字号颜色一律丢弃**。
Claude.app 是壳加载 claude.ai，composer 在远端网页里，本地扒不到实现。

岛这边没有富文本 schema——发给模型的是 `plainString()` 还原的纯文本，富文本唯一用途是
skill chip。所以「留结构、清样式」在这里没有落点，**直接纯文本粘贴**即等价且更省。
（开发者 2026-08-07 拍板：一律纯文本，文件与图片不受影响。）

## 改动

`Sources/Waisland/Views/GrowingTextView.swift` · `SubmittableTextView`

1. `readablePasteboardTypes`：摘掉带样式的类型（rtf / rtfd / html / color / font / ruler），
   保留纯文本与 URL / 文件名。粘贴与**拖入**共用这张表，两个门一起堵。
2. `paste(_:)`：先把 `typingAttributes` 钉回输入框基础样式（光标停在 chip 之后时它未必是
   基础样式），再 `pasteAsPlainText`。
3. 文件与图片路径完全没动：ComposerView 的 ⌘V 本地事件监听在事件进入 responder chain
   **之前**就把文件 URL / 图片收成附件并消费掉，根本走不到上面两处。

★ 坑：NSTextView 的 `readablePasteboardTypes` 报的是 **NeXT/NS 时代的旧类型名**
（`"NeXT Rich Text Format v1.0 pasteboard type"`、`"NSStringPboardType"` …），与现代 UTI
常量（`public.rtf`、`public.utf8-plain-text`）**不相等**。只按 `NSPasteboard.PasteboardType`
常量过滤会一条都匹配不上（第一版就是这么写的，测试直接抓出来）。故两种拼写都要列。

## 验证

`Tests/WaislandTests/ComposerPasteTests.swift`（用**私有粘贴板**，不碰系统剪贴板）：

- `testStyledPasteLandsAsPlainText`：往私有粘贴板同时放 RTF（Courier 24 红字）与纯文本，
  `readSelection(from:)` 后断言正文只剩字，字体 = 输入框基础 15pt、颜色 = 白、且不带任何附件。
- `testReadableTypesDropStyledButKeepPlainAndFiles`：可读类型表里已无 rtf/html/color/font/ruler，
  纯文本与文件/URL 类型仍在。

`swift test` 115 项全绿。

待手测：从网页/Word 复制带格式的文字粘进输入框 → 字体字号颜色应与手打完全一致；
⌘V 粘文件、粘截图 → 仍落成附件条；skill chip（`/` 面板选技能）显示与删除照旧。

完成时间：2026-08-07

## 手测结论（2026-08-07）

用户真机验过：带格式文字粘进来与手打一致，⌘V 粘文件/截图仍落附件条，skill chip 照旧。
本线交付完成，状态 doing 作废，文档移入 `docs/done/`。
