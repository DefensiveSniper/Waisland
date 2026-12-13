import SwiftUI
import AppKit

/// 「/」指令面板的键盘导航意图——输入框把按键翻译成这些动作交给上层（ViewModel）处理，
/// 上层返回是否已消费（true 则输入框不再走默认行为，如插入换行/移动光标）。
enum SlashNav { case up, down, complete, accept, dismiss }

/// 可纵向增长、到达上限后用鼠标滚轮 / 拖动滚动回看的多行文本输入框。
///
/// 为什么自绘而不用 SwiftUI 的 `TextField(axis: .vertical)`：
///   1. 原生纵向 TextField 在内容超长时**不肯撑满父级宽度**——文字会在约 60% 处
///      就提前换行，加 `.frame(maxWidth:.infinity)` 也无效（SwiftUI 已知限制）。
///   2. 原生 TextField **不支持鼠标滚轮 / 拖动回看**，只能跟随光标。
/// 用 `NSScrollView + NSTextView` 才能完全掌控：换行宽度贴右边缘、滚轮/拖动滚动、
/// 行高与窗口增高、以及回车语义（发送 / 软换行 / 输入法保护）。
///
/// **skill chip（原子 token）**：匹配 `codeTokens`（可用 skill slug）的整词被替换成一个
/// `SkillTokenAttachment` 附件字符——占一个字符位、自绘成圆角等宽 chip。于是它是**一个整体**：
/// 光标进不去、按一次删除即整块删掉。底层 `text`（发送给模型的）在「附件 ↔ slug 纯文本」之间
/// 换算，所以发送内容仍是裸 slug，不受影响。
struct GrowingTextView: NSViewRepresentable {
    @Binding var text: String
    /// 当前内容所需高度（点，已封顶到 `maxLines` 行）。父视图据此设框高并增高窗口。
    @Binding var contentHeight: CGFloat
    /// 最多增长到几行；超出后高度封顶、框内滚动。
    var maxLines: Int = 4
    /// 纯回车（非组字态、无修饰键）触发，用于发送。
    var onSubmit: () -> Void = {}
    /// 每次文本变化把**完整内容**回报上层，由其判定「/」指令面板是否开启与过滤。
    var onSlashUpdate: (String) -> Void = { _ in }
    /// 询问上层「/」指令面板当前是否开启（开启时才拦截方向键等导航键）。
    var isSlashOpen: () -> Bool = { false }
    /// 把导航键意图交给上层处理；返回 true = 已消费（输入框不再走默认行为）。
    var onSlashNav: (SlashNav) -> Bool = { _ in false }
    /// 需要渲染成「原子代码 chip」的 token 集合（当前是已可用 skill 的 slug）。
    var codeTokens: Set<String> = []
    /// 点了输入框里的路径小标签(主窗口交给右侧面板);nil 时小标签只是个整体,点了不开
    var openPath: ((URL) -> Void)? = nil
    /// 点了输入框里的网页标签小标签
    var openWeb: ((URL) -> Void)? = nil
    /// 点了输入框里的空间小标签
    var openSpace: ((URL) -> Void)? = nil
    /// 主窗口:打「@」引用右侧面板的标签、空间与系统应用窗口;岛上没有
    var tabMentions: TabMentionPicker? = nil
    /// 展开内容常驻后，输入框只在业务目标为展开态时允许编辑；真实聚焦仍由窗口
    /// 转场完成回调显式执行，避免隐藏 Host 在启动或收起后抢 first responder。
    var isActive = true
    /// 现取的可编辑判定(优先于 `isActive`)。★ `isActive` 是构建视图时捕获的值:展开转场的
    /// sink 在 `$mode` 的 willSet 里跑,SwiftUI 可能在那一刻按旧值(收起)求值并缓存,之后的
    /// 布局轮次一直拿这个陈旧的 false 调 updateNSView —— 输入框点了没反应、打不了字。
    /// 闭包每次现读,陈旧值活不过下一次更新。
    var isActiveNow: (() -> Bool)? = nil
    /// 右键菜单的「添加文件…」;不给就没有这一项
    var onAttachFile: (() -> Void)? = nil
    /// 粘贴时先问:剪贴板里的文件、图片收成附件了就不再往框里贴
    var pasteAttachment: (() -> Bool)? = nil

    fileprivate var active: Bool { isActiveNow?() ?? isActive }

    fileprivate let font = NSFont.systemFont(ofSize: 15)
    fileprivate let textColor = NSColor.white
    fileprivate var baseAttrs: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: textColor] }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScrollView(for: self, coordinator: context.coordinator)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        Self.updateScrollView(scroll, for: self, coordinator: context.coordinator)
    }

    @MainActor
    fileprivate static func makeScrollView(for config: GrowingTextView, coordinator: Coordinator) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false       // 不显示滚动条，但保留滚轮 / 拖动滚动
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .allowed
        scroll.autohidesScrollers = true

        let textView = SubmittableTextView()
        textView.coordinator = coordinator
        textView.delegate = coordinator
        textView.font = config.font
        textView.textColor = config.textColor
        textView.insertionPointColor = NSColor.white.withAlphaComponent(0.9)
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isRichText = true             // 需承载 skill chip 附件（纯文本路径仍按 slug 还原）
        textView.isEditable = config.active
        textView.isSelectable = config.active
        textView.allowsUndo = true
        textView.smartInsertDeleteEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false   // 别把直引号换成弯引号
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.usesFontPanel = false
        textView.displaysLinkToolTips = false
        // 关键的尺寸设置：随滚动视图宽度变化、纵向可增长、文字贴边换行。
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 0)
        textView.textContainer?.lineFragmentPadding = 0        // 去掉左右内缩，文字真正顶到边缘
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.typingAttributes = config.baseAttrs
        textView.textStorage?.setAttributedString(coordinator.tokenized(config.text))
        textView.refreshTooltips()

        scroll.documentView = textView
        coordinator.bindMentions(to: textView)
        return scroll
    }

    @MainActor
    fileprivate static func updateScrollView(_ scroll: NSScrollView, for config: GrowingTextView,
                                             coordinator: Coordinator) {
        guard let textView = scroll.documentView as? SubmittableTextView else { return }
        coordinator.parent = config                      // 刷新闭包/绑定，避免发送旧值
        coordinator.bindMentions(to: textView)
        let isActive = config.active
        if textView.isEditable != isActive { textView.isEditable = isActive }
        if textView.isSelectable != isActive { textView.isSelectable = isActive }
        if !isActive, textView.window?.firstResponder === textView {
            textView.window?.makeFirstResponder(nil)
        }
        // 外部把 `text` 改了（语音 / 清空 / 新建 / 选 skill）才回灌：tokenized 重建（slug 整词 → chip 附件），
        // 光标置末尾。★只认「绑定值离开了输入框最后一次报上去的值」,不拿框里的现文去比:
        // 拼音组字中的字母已在框里、却不发 textDidChange,一比就不等 —— 会话里每来一次工具更新、
        // 界面重算一遍,正在组的字就被冲掉、光标跳到末尾。
        var textReplaced = false
        if let storage = textView.textStorage, config.text != coordinator.syncedText {
            if textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
            }
            storage.setAttributedString(coordinator.tokenized(config.text))
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.typingAttributes = config.baseAttrs
            textView.refreshTooltips()
            coordinator.syncedText = config.text
            textReplaced = true
        }
        if textReplaced || textView.hasMarkedText() || !coordinator.heightCacheMatches(textView, text: config.text, maxLines: config.maxLines) {
            coordinator.recomputeHeight(textView)
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingTextView
        /// 输入框与绑定最后一次对齐时的内容(初始化、回灌、打字上报)。
        var syncedText: String
        private weak var boundMentionPicker: TabMentionPicker?
        private weak var boundMentionTextView: NSTextView?
        private var lastMeasuredText: String?
        private var lastMeasuredWidth: CGFloat = -1
        private var lastMeasuredMaxLines: Int = -1
        private var lastMeasuredMarked = false
        private var shouldScanPathsOnNextChange = false

        init(_ parent: GrowingTextView) {
            self.parent = parent
            syncedText = parent.text
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                      replacementString: String?) -> Bool {
            if let rep = replacementString {
                if rep.isEmpty || rep.count > 1 || Self.containsPathDelimiter(rep) {
                    shouldScanPathsOnNextChange = true
                }
            } else {
                shouldScanPathsOnNextChange = true
            }
            return true
        }

        private static func containsPathDelimiter(_ s: String) -> Bool {
            for scalar in s.unicodeScalars {
                if !scalar.isASCII { return true }
                if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
                switch scalar.value {
                case 0x22, 0x27, 0x28, 0x29, 0x2C, 0x3A, 0x3B, 0x3C, 0x3E, 0x5B, 0x5D, 0x60, 0x7B, 0x7D:
                    return true
                default:
                    break
                }
            }
            return false
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, let storage = tv.textStorage else { return }
            let plain = plainString(storage)                 // 附件 → slug，得到要发送/驱动面板的纯文本
            syncedText = plain
            if parent.text != plain { parent.text = plain }
            parent.onSlashUpdate(plain)                       // 驱动「/」指令面板的开启/过滤
            recomputeHeight(tv, now: true)
            let scanPaths = shouldScanPathsOnNextChange
            shouldScanPathsOnNextChange = false
            if scanPaths, storage.string.contains("/") {
                convertPaths(in: tv, includingCaretWord: false)  // 打完的路径(光标已离开)收成小标签
            }
            updateMention(tv)
        }

        /// 光标挪开「@词」就收起候选。选区也会在视图更新途中变,下一拍再报
        func textViewDidChangeSelection(_ notification: Notification) {
            guard parent.tabMentions != nil, let tv = notification.object as? NSTextView else { return }
            DispatchQueue.main.async { [weak self, weak tv] in
                if let self, let tv { self.updateMention(tv) }
            }
        }

        /// 点了路径小标签:交给右侧面板
        func textView(_ textView: NSTextView, clickedOn cell: NSTextAttachmentCellProtocol,
                      in cellFrame: NSRect, at charIndex: Int) {
            guard let token = cell.attachment as? PathTokenAttachment else { return }
            switch token.kind {
            case .webTab: parent.openWeb?(token.url)
            case .file: parent.openPath?(token.url)
            case .space: parent.openSpace?(token.url)
            case .appWindow, .terminal: break
            }
        }

        // MARK: 「@」引用标签

        func bindMentions(to tv: NSTextView) {
            guard let picker = parent.tabMentions else { return }
            guard boundMentionPicker !== picker || boundMentionTextView !== tv else { return }
            boundMentionPicker = picker
            boundMentionTextView = tv
            picker.insert = { [weak self, weak tv] mention in
                if let self, let tv { self.insertMention(mention, in: tv) }
            }
            picker.dismissLocation = { [weak self, weak tv] in
                guard let self, let tv else { return nil }
                return self.mentionTrigger(in: tv)?.range.location
            }
        }

        private func updateMention(_ tv: NSTextView) {
            // 拼音组字中不动,字确认后再按新内容筛
            guard let picker = parent.tabMentions, !tv.hasMarkedText() else { return }
            picker.update(mentionTrigger(in: tv).map { ($0.range.location, $0.query) })
        }

        /// 光标紧跟在「@词」后面。`a@b` 这种邮箱写法不算
        private func mentionTrigger(in tv: NSTextView) -> (range: NSRange, query: String)? {
            let ns = tv.string as NSString
            let caret = tv.selectedRange()
            guard caret.length == 0, caret.location <= ns.length else { return nil }
            var i = caret.location
            while i > 0, caret.location - i <= 40 {
                let c = ns.character(at: i - 1)
                if c == 0x40 {
                    if i >= 2, let before = Unicode.Scalar(ns.character(at: i - 2)),
                       before.isASCII, CharacterSet.alphanumerics.contains(before) { return nil }
                    let range = NSRange(location: i - 1, length: caret.location - i + 1)
                    return (range, ns.substring(with: NSRange(location: i, length: caret.location - i)))
                }
                if c == 0xFFFC || isWhitespace(c) { return nil }
                i -= 1
            }
            return nil
        }

        private func insertMention(_ mention: TabMention, in tv: NSTextView) {
            guard let picker = parent.tabMentions, let storage = tv.textStorage else { return }
            if tv.hasMarkedText() {
                tv.inputContext?.discardMarkedText()
                tv.unmarkText()
            }
            guard let trigger = mentionTrigger(in: tv) else { return }
            let plain = picker.plainText(of: mention)
            let refKind: PathTokenAttachment.Kind = switch mention.kind {
            case .window: .appWindow
            case .terminal: .terminal
            case .space: .space
            default: .webTab
            }
            let chip = NSMutableAttributedString(attributedString: mention.kind == .file
                ? pathChip(plain, url: mention.url)
                : referenceChip(plain, title: mention.title, url: mention.url, kind: refKind))
            chip.append(NSAttributedString(string: " ", attributes: parent.baseAttrs))
            guard tv.shouldChangeText(in: trigger.range, replacementString: chip.string) else { return }
            converting = true
            defer { converting = false }
            storage.replaceCharacters(in: trigger.range, with: chip)
            tv.setSelectedRange(NSRange(location: trigger.range.location + chip.length, length: 0))
            tv.typingAttributes = parent.baseAttrs
            tv.didChangeText()
            tv.window?.makeFirstResponder(tv)
        }

        private func referenceChip(_ plain: String, title: String, url: URL,
                                   kind: PathTokenAttachment.Kind) -> NSAttributedString {
            let token = PathTokenAttachment(reference: plain, url: url, title: title, kind: kind)
            let chip = NSMutableAttributedString(attachment: token)
            chip.addAttributes(parent.baseAttrs.merging([.waiTooltip: kind == .webTab ? url.absoluteString : plain]) { $1 },
                               range: NSRange(location: 0, length: chip.length))
            return chip
        }

        // MARK: 路径小标签

        private var converting = false

        /// 把盘上确有的绝对路径与 `~/` 路径收成小标签(一个附件字符,整体删除);
        /// 光标还停在上面的那个词正在打,`includingCaretWord` 为 false 时不动它。走 shouldChangeText,撤销照常。
        func convertPaths(in tv: NSTextView, includingCaretWord: Bool) {
            guard !converting, !tv.hasMarkedText(), let storage = tv.textStorage,
                  storage.string.contains("/") else { return }
            let caret = tv.selectedRange()
            let matches = PathSlugScanner.matches(in: storage.string).compactMap { match -> (range: NSRange, path: String, url: URL)? in
                if !includingCaretWord, caret.length == 0,
                   caret.location >= match.range.location, caret.location <= NSMaxRange(match.range) {
                    return nil
                }
                return (match.range, match.text, match.url)
            }
            replace(matches, in: tv)
        }

        /// 粘贴进来的整段正好是一条路径(含空格的那种按词切不出来):整段收成小标签
        func convertPastedPath(_ pasted: String, in tv: NSTextView) {
            let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains(where: \.isWhitespace), !tv.hasMarkedText(),
                  let url = PathTokenAttachment.resolve(trimmed) else { return }
            let length = (trimmed as NSString).length
            let end = tv.selectedRange().location
            guard end >= length, let storage = tv.textStorage,
                  (storage.string as NSString).substring(with: NSRange(location: end - length, length: length)) == trimmed
            else { return }
            replace([(NSRange(location: end - length, length: length), trimmed, url)], in: tv)
        }

        private func replace(_ matches: [(range: NSRange, path: String, url: URL)], in tv: NSTextView) {
            guard !matches.isEmpty, let storage = tv.textStorage else { return }
            converting = true
            defer { converting = false }
            var selection = tv.selectedRange()
            for match in matches.reversed() {
                let chip = pathChip(match.path, url: match.url)
                guard tv.shouldChangeText(in: match.range, replacementString: chip.string) else { continue }
                storage.replaceCharacters(in: match.range, with: chip)
                tv.didChangeText()
                let shrink = match.range.length - chip.length
                if selection.location >= NSMaxRange(match.range) {
                    selection.location -= shrink
                } else if selection.location > match.range.location {
                    selection.location = match.range.location + chip.length
                }
            }
            tv.setSelectedRange(NSRange(location: selection.location, length: 0))
            tv.typingAttributes = parent.baseAttrs
        }

        fileprivate func pathChip(_ path: String, url: URL) -> NSAttributedString {
            let chip = NSMutableAttributedString(attachment: PathTokenAttachment(path: path, url: url))
            chip.addAttributes(parent.baseAttrs.merging([.waiTooltip: url.path]) { $1 },
                               range: NSRange(location: 0, length: chip.length))
            return chip
        }

        /// 把纯文本里匹配 `codeTokens`（可用 skill slug）的**整词**换成 `SkillTokenAttachment` 附件
        /// （原子 chip），其余文字带基础样式。用于初始化与外部回灌。组字态由 NSTextView 自理。
        func tokenized(_ text: String) -> NSAttributedString {
            let out = NSMutableAttributedString()
            let ns = text as NSString
            var cursor = 0
            // 网页标签与应用窗口的引用里有空格,先整段认出来,其余按词走
            for match in TabReference.matches(in: text) {
                out.append(tokenizedWords(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
                let plain = ns.substring(with: match.range)
                switch match.target {
                case .web(let url):
                    out.append(referenceChip(plain, title: match.title, url: url, kind: .webTab))
                case .terminal(let session):
                    let url = URL(string: "wai-terminal:\(session)") ?? URL(string: "wai-terminal:")!
                    out.append(referenceChip(plain, title: match.title, url: url, kind: .terminal))
                case .space(let id):
                    let url = URL(string: "\(SpaceFiles.scheme)://\(id)") ?? URL(string: "\(SpaceFiles.scheme)://")!
                    out.append(referenceChip(plain, title: match.title, url: url, kind: .space))
                case .window:
                    out.append(referenceChip(plain, title: match.title, url: URL(string: "wai-window:")!, kind: .appWindow))
                }
                cursor = NSMaxRange(match.range)
            }
            out.append(tokenizedWords(ns.substring(from: cursor)))
            return out
        }

        private func tokenizedWords(_ text: String) -> NSAttributedString {
            let out = NSMutableAttributedString()
            let ns = text as NSString
            var cursor = 0
            for match in PathSlugScanner.matches(in: text) {
                if match.range.location > cursor {
                    appendTokenizedSlice(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), into: out)
                }
                out.append(pathChip(match.text, url: match.url))
                cursor = NSMaxRange(match.range)
            }
            if cursor < ns.length {
                appendTokenizedSlice(ns.substring(from: cursor), into: out)
            }
            return out
        }

        private func appendTokenizedSlice(_ text: String, into out: NSMutableAttributedString) {
            let ns = text as NSString
            let tokens = parent.codeTokens
            var i = 0
            let n = ns.length
            while i < n {
                let wsStart = i
                while i < n, isWhitespace(ns.character(at: i)) { i += 1 }   // 连续空白原样保留
                if i > wsStart {
                    out.append(NSAttributedString(string: ns.substring(with: NSRange(location: wsStart, length: i - wsStart)),
                                                  attributes: parent.baseAttrs))
                }
                let tStart = i
                while i < n, !isWhitespace(ns.character(at: i)) { i += 1 } // 一个整词
                if i > tStart {
                    let tok = ns.substring(with: NSRange(location: tStart, length: i - tStart))
                    if tokens.contains(tok) {
                        out.append(NSAttributedString(attachment: SkillTokenAttachment(slug: tok)))
                    } else {
                        out.append(NSAttributedString(string: tok, attributes: parent.baseAttrs))
                    }
                }
            }
        }

        /// 把带 skill chip 附件的富文本还原成纯文本：附件 → 其 slug，其余 → 原字符。
        /// 这就是要发送给模型、以及喂给「/」面板判定的内容（裸 slug，不含 U+FFFC 占位符）。
        func plainString(_ storage: NSAttributedString) -> String {
            var out = ""
            let full = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
                if let token = value as? SkillTokenAttachment {
                    out += token.slug
                } else if let token = value as? PathTokenAttachment {
                    out += token.path
                } else {
                    out += storage.attributedSubstring(from: range).string
                }
            }
            return out
        }

        private func isWhitespace(_ c: unichar) -> Bool {
            guard let s = Unicode.Scalar(c) else { return false }   // 代理项(emoji)视作非空白
            return CharacterSet.whitespacesAndNewlines.contains(s)
        }

        func heightCacheMatches(_ tv: NSTextView, text: String, maxLines: Int) -> Bool {
            guard !lastMeasuredMarked, lastMeasuredMaxLines == maxLines, lastMeasuredText == text,
                  let tc = tv.textContainer else { return false }
            return abs(tc.containerSize.width - lastMeasuredWidth) <= 0.5
        }

        /// 用 layoutManager 量出文字内容真实高度，封顶到 `maxLines` 行后回报父视图。
        /// 单行恒等于一行行高 → 父视图算出的"额外高度"为 0，窗口保持基准高度。
        /// `now`:打字、组字这类事件里直接写回,同一轮布局就长高(换行那一下不露出半截);
        /// 视图更新里调用时下一拍再写,免得在视图更新中改状态。
        func recomputeHeight(_ tv: NSTextView, now: Bool = false) {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let lineH = lm.defaultLineHeight(for: parent.font)
            let used = lm.usedRect(for: tc).height
            let capped = min(max(used, lineH), CGFloat(parent.maxLines) * lineH)
            let h = ceil(capped)
            lastMeasuredText = syncedText
            lastMeasuredWidth = tc.containerSize.width
            lastMeasuredMaxLines = parent.maxLines
            lastMeasuredMarked = tv.hasMarkedText()
            if abs(h - parent.contentHeight) > 0.5 {
                if now {
                    parent.contentHeight = h
                } else {
                    // 避免"在视图更新中改状态"的告警：下一拍再写回。
                    DispatchQueue.main.async { self.parent.contentHeight = h }
                }
            }
        }
    }
}

/// 纯 AppKit 多行输入框宿主:直接持有 `NSScrollView` + `SubmittableTextView` 与 `GrowingTextView.Coordinator`。
@MainActor
final class GrowingTextHost {
    let scrollView: NSScrollView
    private let coordinator: GrowingTextView.Coordinator
    private(set) var contentHeight: CGFloat
    var onHeightChanged: ((CGFloat) -> Void)?

    private var textValue: String
    private var onTextChanged: (String) -> Void

    init(initialText: String, maxLines: Int = 4, onTextChanged: @escaping (String) -> Void) {
        self.textValue = initialText
        self.onTextChanged = onTextChanged
        self.contentHeight = ceil(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 15)))
        var placeholder = GrowingTextView(
            text: .constant(initialText),
            contentHeight: .constant(self.contentHeight),
            maxLines: maxLines
        )
        let coord = GrowingTextView.Coordinator(placeholder)
        self.coordinator = coord
        self.scrollView = GrowingTextView.makeScrollView(for: placeholder, coordinator: coord)
        placeholder = makeConfig(text: initialText, maxLines: maxLines, onSubmit: {}, onSlashUpdate: { _ in },
                                 isSlashOpen: { false }, onSlashNav: { _ in false }, codeTokens: [],
                                 openPath: nil, openWeb: nil, openSpace: nil, tabMentions: nil, isActive: true,
                                 isActiveNow: nil, onAttachFile: nil, pasteAttachment: nil)
        coord.parent = placeholder
    }

    var textView: SubmittableTextView? { scrollView.documentView as? SubmittableTextView }
    var onMarkedTextChanged: (() -> Void)? {
        didSet { textView?.onMarkedTextChanged = onMarkedTextChanged }
    }

    func syncTextViewFrame() {
        guard let tv = textView else { return }
        let contentSize = scrollView.contentSize
        guard contentSize.width > 0, contentSize.height > 0 else { return }
        tv.minSize = NSSize(width: 0, height: contentSize.height)
        let targetH = max(contentSize.height, tv.frame.height)
        if abs(tv.frame.width - contentSize.width) > 0.5 || abs(tv.frame.height - targetH) > 0.5 {
            tv.setFrameSize(NSSize(width: contentSize.width, height: targetH))
        }
        if let tc = tv.textContainer, abs(tc.containerSize.width - contentSize.width) > 0.5 {
            tc.containerSize = NSSize(width: contentSize.width, height: .greatestFiniteMagnitude)
        }
    }

    func update(
        text: String,
        maxLines: Int = 4,
        onSubmit: @escaping () -> Void,
        onSlashUpdate: @escaping (String) -> Void,
        isSlashOpen: @escaping () -> Bool,
        onSlashNav: @escaping (SlashNav) -> Bool,
        codeTokens: Set<String>,
        openPath: ((URL) -> Void)?,
        openWeb: ((URL) -> Void)?,
        openSpace: ((URL) -> Void)? = nil,
        tabMentions: TabMentionPicker?,
        isActive: Bool,
        isActiveNow: (() -> Bool)?,
        onAttachFile: (() -> Void)?,
        pasteAttachment: (() -> Bool)?
    ) {
        textValue = text
        let config = makeConfig(
            text: text, maxLines: maxLines, onSubmit: onSubmit, onSlashUpdate: onSlashUpdate,
            isSlashOpen: isSlashOpen, onSlashNav: onSlashNav, codeTokens: codeTokens,
            openPath: openPath, openWeb: openWeb, openSpace: openSpace, tabMentions: tabMentions,
            isActive: isActive, isActiveNow: isActiveNow, onAttachFile: onAttachFile,
            pasteAttachment: pasteAttachment
        )
        GrowingTextView.updateScrollView(scrollView, for: config, coordinator: coordinator)
    }

    func recomputeHeightNow() {
        if let tv = textView {
            coordinator.recomputeHeight(tv, now: true)
        }
    }

    private func makeConfig(
        text: String,
        maxLines: Int,
        onSubmit: @escaping () -> Void,
        onSlashUpdate: @escaping (String) -> Void,
        isSlashOpen: @escaping () -> Bool,
        onSlashNav: @escaping (SlashNav) -> Bool,
        codeTokens: Set<String>,
        openPath: ((URL) -> Void)?,
        openWeb: ((URL) -> Void)?,
        openSpace: ((URL) -> Void)?,
        tabMentions: TabMentionPicker?,
        isActive: Bool,
        isActiveNow: (() -> Bool)?,
        onAttachFile: (() -> Void)?,
        pasteAttachment: (() -> Bool)?
    ) -> GrowingTextView {
        GrowingTextView(
            text: Binding(
                get: { [weak self] in self?.textValue ?? text },
                set: { [weak self] next in
                    guard let self else { return }
                    self.textValue = next
                    self.onTextChanged(next)
                }
            ),
            contentHeight: Binding(
                get: { [weak self] in self?.contentHeight ?? 20 },
                set: { [weak self] next in
                    guard let self, abs(self.contentHeight - next) > 0.5 else { return }
                    self.contentHeight = next
                    self.onHeightChanged?(next)
                }
            ),
            maxLines: maxLines,
            onSubmit: onSubmit,
            onSlashUpdate: onSlashUpdate,
            isSlashOpen: isSlashOpen,
            onSlashNav: onSlashNav,
            codeTokens: codeTokens,
            openPath: openPath,
            openWeb: openWeb,
            openSpace: openSpace,
            tabMentions: tabMentions,
            isActive: isActive,
            isActiveNow: isActiveNow,
            onAttachFile: onAttachFile,
            pasteAttachment: pasteAttachment
        )
    }
}

// MARK: - 路径小标签附件（原子 token）

/// 输入框里的一条路径:占一个字符位,画成和会话正文里一样的蓝色小标签(图标 + 文件名,太长从中间省略,
/// 停一会儿显示完整路径);发送时还原成原文。
final class PathTokenAttachment: NSTextAttachment {
    /// 原文(`~/…` 或绝对路径,照用户打的样子发出去)
    enum Kind { case file, webTab, appWindow, terminal, space }

    let path: String
    let url: URL
    /// 「@」引用的网页标签与应用窗口:`path` 是发出去的那行定位,小标签上显示标题
    let kind: Kind

    init(path: String, url: URL) {
        self.path = path
        self.url = url
        kind = .file
        super.init(data: nil, ofType: nil)
        attachmentCell = PathTokenCell(label: url.lastPathComponent, symbol: PathSlugIcon.symbol(for: url))
    }

    init(reference: String, url: URL, title: String, kind: Kind) {
        path = reference
        self.url = url
        self.kind = kind
        super.init(data: nil, ofType: nil)
        let symbol: String = switch kind {
        case .appWindow: "macwindow"
        case .terminal: "apple.terminal"
        case .space: SpaceLibrary.defaultIcon
        default: "globe"
        }
        attachmentCell = PathTokenCell(label: title, symbol: symbol)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 绝对路径或 `~/` 开头、盘上确有(文件或文件夹)才算;相对路径输入框不知道该从哪找,不认
    static func resolve(_ word: String) -> URL? {
        PathSlugScanner.resolve(word)
    }
}

private final class PathTokenCell: NSTextAttachmentCell {
    private let label: String
    private let symbol: String
    private static let textFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private static let baseFont = NSFont.systemFont(ofSize: 15)
    /// 太长的路径从中间省略,不让一个小标签占满一整行
    private static let maxTextWidth: CGFloat = 300
    private static var textAttrs: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        return [.font: textFont, .foregroundColor: PathSlugStyle.text, .paragraphStyle: paragraph]
    }

    init(label: String, symbol: String) {
        self.label = label
        self.symbol = symbol
        super.init()
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var textWidth: CGFloat {
        min(ceil((label as NSString).size(withAttributes: Self.textAttrs).width), Self.maxTextWidth)
    }

    override func cellSize() -> NSSize {
        let h = Self.baseFont.ascender - Self.baseFont.descender
        return NSSize(
            width: PathSlugStyle.leftPad + PathSlugStyle.iconWidth + PathSlugStyle.iconGap
                + textWidth + PathSlugStyle.rightPad,
            height: ceil(h)
        )
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: Self.baseFont.descender)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let bg = cellFrame.insetBy(dx: 0, dy: 1.5)
        PathSlugStyle.fill.setFill()
        NSBezierPath(roundedRect: bg, xRadius: PathSlugStyle.cornerRadius, yRadius: PathSlugStyle.cornerRadius).fill()
        if let icon = PathSlugIcon.image(symbol: symbol, pointSize: 10.5) {
            let size = icon.size
            icon.draw(in: NSRect(
                x: cellFrame.minX + PathSlugStyle.leftPad + (PathSlugStyle.iconWidth - size.width) / 2,
                y: cellFrame.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
        let textHeight = (label as NSString).size(withAttributes: Self.textAttrs).height
        (label as NSString).draw(in: NSRect(
            x: cellFrame.minX + PathSlugStyle.leftPad + PathSlugStyle.iconWidth + PathSlugStyle.iconGap,
            y: cellFrame.minY + (cellFrame.height - textHeight) / 2,
            width: textWidth,
            height: textHeight
        ), withAttributes: Self.textAttrs)
    }
}

// MARK: - skill chip 附件（原子 token）

/// 承载一个 skill slug 的附件——在文本里占**一个字符位**，自绘成圆角等宽 chip。
/// 因为是一个字符，所以天然“原子”：光标无法进入其内部、按一次删除即整块删除。
final class SkillTokenAttachment: NSTextAttachment {
    let slug: String
    init(slug: String) {
        self.slug = slug
        super.init(data: nil, ofType: nil)
        attachmentCell = SkillTokenCell(slug: slug)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 绘制 chip：圆角灰底 + 居中等宽 slug 文本。尺寸≈正文行高（不撑高单行），垂直随基线对齐。
private final class SkillTokenCell: NSTextAttachmentCell {
    private let slug: String
    private static let textFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private static let baseFont = NSFont.systemFont(ofSize: 15)
    private static let hPad: CGFloat = 6        // 文本左右留白
    private static let textAttrs: [NSAttributedString.Key: Any] =
        [.font: textFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92)]

    init(slug: String) { self.slug = slug; super.init() }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func cellSize() -> NSSize {
        let w = (slug as NSString).size(withAttributes: Self.textAttrs).width
        let h = Self.baseFont.ascender - Self.baseFont.descender    // ≈ 正文行内高度，避免撑高单行
        return NSSize(width: ceil(w) + Self.hPad * 2, height: ceil(h))
    }

    /// 单元下缘相对基线的偏移：放到字体下缘，使 chip 纵向覆盖正文字符区间（视觉居中）。
    /// 若实测偏上/下，调这里的 y 即可。
    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: Self.baseFont.descender)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let bg = cellFrame.insetBy(dx: 0, dy: 1.5)                  // 竖直略收，chip 不贴满行高更精致
        NSColor.white.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5).fill()
        let size = (slug as NSString).size(withAttributes: Self.textAttrs)
        let p = NSPoint(x: cellFrame.minX + (cellFrame.width - size.width) / 2,
                        y: cellFrame.minY + (cellFrame.height - size.height) / 2)
        (slug as NSString).draw(at: p, withAttributes: Self.textAttrs)
    }
}

extension SubmittableTextView: TextMenuProviding {
    func menuItems(at point: NSPoint, standard: [DeskMenuItem]) -> [DeskMenuItem] {
        guard let attach = coordinator?.parent.onAttachFile else { return standard }
        return standard + [DeskMenuItem(title: "添加文件…", icon: "paperclip",
                                        separatorBefore: !standard.isEmpty, action: attach)]
    }
}

/// 处理回车语义的 NSTextView：纯回车 = 发送；Shift/Option+回车 = 软换行；
/// 输入法组字中（拼音预编辑）一律放行让回车去确认候选，绝不误触发送。
final class SubmittableTextView: NSTextView {
    weak var coordinator: GrowingTextView.Coordinator?
    var onMarkedTextChanged: (() -> Void)?

    // MARK: - 粘贴/拖入一律纯文本
    //
    // `isRichText = true` 只为承载 skill chip 附件，输入框本身没有富文本语义（发给模型的是
    // `plainString`）。默认粘贴会优先读 RTF/HTML，把来源字体字号颜色带进来；富文本里的图片
    // 还会插成附件，被 `plainString` 还原为 U+FFFC 混进正文。故把这些"带样式"的类型摘掉，
    // 只留纯文本与 URL/文件名（文件与图片由 ComposerView 的 ⌘V 监听先一步收成附件）。

    /// NSTextView 报的是 NeXT/NS 时代的**旧类型名**（与现代 UTI 常量不相等），故两种拼写都列。
    private static let styledTypes: Set<String> = Set(
        [NSPasteboard.PasteboardType.rtf, .rtfd, .html, .color, .font, .ruler].map(\.rawValue)
        + ["NeXT Rich Text Format v1.0 pasteboard type", "NeXT RTFD pasteboard type",
           "Apple HTML pasteboard type", "NSColor pasteboard type",
           "NeXT font pasteboard type", "NeXT ruler pasteboard type"])

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes.filter { !Self.styledTypes.contains($0.rawValue) }
    }

    /// 拼音组字不发 textDidChange:预编辑把文字挤到第二行时也要立刻重算高度,
    /// 否则框还是一行高,滚动区为了露出光标滚到第二行,第一行就看不见了。
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        coordinator?.recomputeHeight(self, now: true)
        onMarkedTextChanged?()
    }

    override func unmarkText() {
        super.unmarkText()
        coordinator?.recomputeHeight(self, now: true)
        onMarkedTextChanged?()
    }

    override func paste(_ sender: Any?) {
        if coordinator?.parent.pasteAttachment?() == true { return }
        // 光标停在 chip 之后时 typingAttributes 未必是基础样式，先钉回来再插入。
        if let base = coordinator?.parent.baseAttrs { typingAttributes = base }
        let pasted = NSPasteboard.general.string(forType: .string)
        pasteAsPlainText(sender)
        // 粘进来的路径马上收成小标签(打字时要等光标离开那个词)
        if let pasted { coordinator?.convertPastedPath(pasted, in: self) }
        coordinator?.convertPaths(in: self, includingCaretWord: true)
    }

    // 岛是 nonactivating 面板（点击不激活 app），系统不采用非活跃 app 的 cursor rect，
    // 于是鼠标移到输入框上默认不变成 I 形文本光标。用 always-active 的 cursorUpdate
    // 跟踪区在悬停时强制置 `.iBeam`。
    private var cursorTracking: NSTrackingArea?
    private lazy var tooltipOverlay = RichTextTooltipOverlay(textView: self)
    private var hadAttachmentTooltips = false

    func refreshTooltips() {
        guard window != nil, let storage = textStorage else { return }
        let hasAttachments = storage.string.contains("\u{FFFC}")
        guard hasAttachments || hadAttachmentTooltips else { return }
        hadAttachmentTooltips = hasAttachments
        tooltipOverlay.reload(from: storage)
    }

    override func didChangeText() {
        super.didChangeText()
        refreshTooltips()
    }

    override func layout() {
        super.layout()
        tooltipOverlay.layout()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if cursorTracking == nil {
            let t = NSTrackingArea(rect: .zero,
                                   options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
                                   owner: self, userInfo: nil)
            addTrackingArea(t)
            cursorTracking = t
        }
    }

    override func mouseEntered(with event: NSEvent) {
        tooltipOverlay.handleMouseEntered(event)
    }

    override func mouseExited(with event: NSEvent) {
        tooltipOverlay.handleMouseExited(event)
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(event)
    }

    /// 能点开的路径小标签上是小手,其余是 I 形
    private func updateCursor(_ event: NSEvent) {
        let token = pathToken(at: convert(event.locationInWindow, from: nil))
        let clickable: Bool = switch token?.kind {
        case .file: coordinator?.parent.openPath != nil
        case .webTab: coordinator?.parent.openWeb != nil
        case .space: coordinator?.parent.openSpace != nil
        case .appWindow, .terminal, nil: false
        }
        (clickable ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }

    private func pathToken(at point: NSPoint) -> PathTokenAttachment? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              lm.numberOfGlyphs > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = lm.glyphIndex(for: p, in: tc)
        guard glyph < lm.numberOfGlyphs,
              lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).contains(p) else { return nil }
        let index = lm.characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return nil }
        return storage.attribute(.attachment, at: index, effectiveRange: nil) as? PathTokenAttachment
    }

    /// 加入窗口后自动聚焦并把光标放到末尾（展开岛即可直接输入；保留草稿不被全选覆盖）。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            tooltipOverlay.dismiss()
        } else {
            refreshTooltips()
        }
        guard let window, coordinator?.parent.active == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window === window else { return }
            window.makeFirstResponder(self)
            self.setSelectedRange(NSRange(location: (self.string as NSString).length, length: 0))
        }
    }

    override func keyDown(with event: NSEvent) {
        // 「/」指令面板开启时优先吃掉导航键（不组字态下）：↑↓ 移动、Tab 补全、Esc 关闭。
        // 回车的处理并入下方既有逻辑，避免与软换行/发送语义打架。
        if let p = coordinator?.parent, p.isSlashOpen(), !hasMarkedText() {
            switch event.keyCode {
            case 126: if p.onSlashNav(.up)      { return }   // ↑
            case 125: if p.onSlashNav(.down)    { return }   // ↓
            case 48:  if p.onSlashNav(.complete) { return }  // Tab
            case 53:  if p.onSlashNav(.dismiss) { return }   // Esc
            default: break
            }
        }

        let isReturn = event.keyCode == 36 || event.keyCode == 76   // Return / 小键盘 Enter
        if isReturn {
            if hasMarkedText() {                 // 组字中 → 交系统确认候选
                super.keyDown(with: event)
                return
            }
            // 面板开启且有候选 → 回车 = 确认选中项（不发送、不换行）。
            if event.modifierFlags.isDisjoint(with: [.shift, .option]),
               let p = coordinator?.parent, p.isSlashOpen(), p.onSlashNav(.accept) {
                return
            }
            if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
                insertNewlineIgnoringFieldEditor(self)            // 软换行
                return
            }
            coordinator?.parent.onSubmit()                        // 发送
            return
        }
        super.keyDown(with: event)
    }
}
