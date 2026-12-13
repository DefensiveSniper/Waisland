import AppKit
import Combine
import JavaScriptCore

enum FileEditorInk {
    static let background = NSColor(red: 0x15 / 255, green: 0x15 / 255, blue: 0x15 / 255, alpha: 1)
    static let text = NSColor.white.withAlphaComponent(0.88)
    static let lineNumber = NSColor.white.withAlphaComponent(0.3)
    static let currentLineNumber = NSColor.white.withAlphaComponent(0.75)
    static let currentLine = NSColor.white.withAlphaComponent(0.05)
    static let caret = NSColor(red: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 1)
    static let selection = NSColor(red: 65 / 255, green: 143 / 255, blue: 222 / 255, alpha: 0.35)
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let lineHeight: CGFloat = 12 * 1.7
    static let topInset: CGFloat = 12
    static let gutterLead: CGFloat = 8
    static let gutterMinWidth: CGFloat = 26
    static let gutterGap: CGFloat = 12
    static let gutterPad: CGFloat = 6

    static let digitWidth: CGFloat = ("0" as NSString).size(withAttributes: [.font: font]).width
    static let spaceWidth: CGFloat = (" " as NSString).size(withAttributes: [.font: font]).width
    static let lineNumberAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: lineNumber,
    ]
    static let currentLineNumberAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: currentLineNumber,
    ]
    static let lineNumberHeight: CGFloat = ("0" as NSString).size(withAttributes: lineNumberAttributes).height

    static let baseAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.tabStops = []
        paragraph.defaultTabInterval = spaceWidth * 4
        let natural = font.ascender - font.descender
        return [.font: font, .foregroundColor: text, .paragraphStyle: paragraph,
                .baselineOffset: max(0, (lineHeight - natural) / 2)]
    }()

    static func numberEdge(lines: Int) -> CGFloat {
        let digits = digitCount(max(lines, 1))
        return gutterLead + max(gutterMinWidth, CGFloat(digits) * digitWidth)
    }

    static func digitCount(_ value: Int) -> Int {
        if value < 10 { return 1 }
        if value < 100 { return 2 }
        if value < 1000 { return 3 }
        if value < 10_000 { return 4 }
        if value < 100_000 { return 5 }
        return String(value).count
    }

    static func color(forScope scope: String) -> NSColor? {
        let head = scope.split(separator: ".").first.map(String.init) ?? scope
        if scope == "variable.language_" { return keyword }
        if scope == "char.escape_" { return string }
        switch head {
        case "comment", "quote": return NSColor.white.withAlphaComponent(0.5)
        case "keyword", "literal", "selector-pseudo": return keyword
        case "string", "regexp", "symbol", "addition", "code": return string
        case "title", "type", "built_in", "section", "name", "selector-tag", "selector-class", "selector-id", "link":
            return NSColor(red: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 1)
        case "number", "meta", "attr", "attribute", "bullet":
            return NSColor(red: 0xFF / 255, green: 0xB9 / 255, blue: 0x90 / 255, alpha: 1)
        case "deletion": return NSColor(red: 0xFF / 255, green: 0x5A / 255, blue: 0x5F / 255, alpha: 1)
        default: return nil
        }
    }

    private static let keyword = NSColor(red: 0xC5 / 255, green: 0xB4 / 255, blue: 0xE3 / 255, alpha: 1)
    private static let string = NSColor(red: 0xA2 / 255, green: 0xD9 / 255, blue: 0xAE / 255, alpha: 1)
}

/// 编辑器的语法高亮：highlight.js 跑在后台 JavaScriptCore 串行队列，只回 UTF-16 颜色区间。
final class SyntaxHighlighter: @unchecked Sendable {
    static let shared = SyntaxHighlighter()

    struct Run: Sendable {
        let location: Int
        let length: Int
        let scope: String
    }

    private let queue = DispatchQueue(label: "wai.file-editor.highlight", qos: .userInitiated)
    private var function: JSValue?
    private var context: JSContext?

    func runs(for text: String, language: String) async -> [Run] {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.compute(text, language))
            }
        }
    }

    private func compute(_ text: String, _ language: String) -> [Run] {
        if function == nil { setUp() }
        guard let function,
              let result = function.call(withArguments: [text, language]),
              let flat = result.toArray() else { return [] }
        var runs: [Run] = []
        runs.reserveCapacity(flat.count / 3)
        var index = 0
        while index + 2 < flat.count {
            if let location = (flat[index] as? NSNumber)?.intValue,
               let length = (flat[index + 1] as? NSNumber)?.intValue,
               let scope = flat[index + 2] as? String {
                runs.append(Run(location: location, length: length, scope: scope))
            }
            index += 3
        }
        return runs
    }

    private func setUp() {
        guard let root = AppPaths.highlightRoot(),
              let source = try? String(contentsOf: root.appendingPathComponent("highlight.min.js"), encoding: .utf8),
              let context = JSContext() else { return }
        context.evaluateScript("var window = this; var self = this;")
        context.evaluateScript(source)
        context.evaluateScript("""
            function waiRuns(text, language) {
              if (!hljs.getLanguage(language)) return [];
              var result = hljs.highlight(text, { language: language, ignoreIllegals: true });
              var out = [], position = 0;
              function walk(node, scope) {
                if (typeof node === 'string') {
                  if (scope) out.push(position, node.length, scope);
                  position += node.length;
                  return;
                }
                var own = node.scope || scope;
                var children = node.children || [];
                for (var i = 0; i < children.length; i++) walk(children[i], own);
              }
              walk(result._emitter.rootNode, null);
              return out;
            }
            """)
        self.context = context
        function = context.objectForKeyedSubscript("waiRuns")
    }
}

/// 纯 AppKit 内置代码编辑器：TextKit 1 文本框 + 自绘行号栏 + 异步语法高亮。
@MainActor
final class FileEditorNSView: FlippedNSView, NSTextViewDelegate {
    let session: FileTabSession
    let url: URL
    let language: String?
    private(set) var textView: EditorTextView!
    private let scrollView = NSScrollView()
    private weak var reply: PageReply?

    private var loadedToken = -1
    private var highlightVersion = 0
    private var highlightTask: Task<Void, Never>?
    private(set) var lineStarts: [Int] = [0]
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var tokenCancellable: AnyCancellable?
    private var isEditorVisible = true
    private var pendingScrollY: CGFloat?
    private var scrollSaveWorkItem: DispatchWorkItem?

    init(session: FileTabSession, url: URL, language: String?, reply: PageReply?, visible: Bool) {
        self.session = session
        self.url = url
        self.language = language
        self.reply = reply
        self.isEditorVisible = visible
        super.init(frame: .zero)

        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                     height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layout.addTextContainer(container)

        let tv = EditorTextView(frame: .zero, textContainer: container)
        tv.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.drawsBackground = true
        tv.backgroundColor = FileEditorInk.background
        tv.insertionPointColor = FileEditorInk.caret
        tv.selectedTextAttributes = [.backgroundColor: FileEditorInk.selection]
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainerInset = NSSize(width: FileEditorInk.numberEdge(lines: 1) + FileEditorInk.gutterGap,
                                       height: FileEditorInk.topInset)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width, .height]
        tv.typingAttributes = baseAttributes
        tv.defaultParagraphStyle = baseAttributes[.paragraphStyle] as? NSParagraphStyle
        tv.onSave = { [weak session] in session?.save() }
        tv.lines = self
        self.textView = tv

        scrollView.documentView = tv
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = FileEditorInk.background
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        tv.installGutter(in: scrollView)
        addSubview(scrollView)

        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.textView.layoutGutter() }
        }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.textView.layoutGutter()
                if self.isEditorVisible {
                    self.scheduleScrollSave(self.scrollView.contentView.bounds.origin.y)
                    self.reportSelection()
                }
            }
        }

        tokenCancellable = session.$loadToken
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromSession() }

        syncFromSession()
        isHidden = !visible
        bindReply(reply)

        if visible {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEditorVisible else { return }
                self.scroll(to: self.session.scrollY)
                if let window = self.textView.window { window.makeFirstResponder(self.textView) }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        textView.layoutGutter()
    }

    var baseAttributes: [NSAttributedString.Key: Any] { FileEditorInk.baseAttributes }

    private func scheduleScrollSave(_ y: CGFloat) {
        pendingScrollY = y
        scrollSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushPendingScrollY() }
        }
        scrollSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func flushPendingScrollY() {
        scrollSaveWorkItem?.cancel()
        scrollSaveWorkItem = nil
        if let y = pendingScrollY {
            pendingScrollY = nil
            session.scrollY = y
        }
    }

    func bindReply(_ reply: PageReply?) {
        self.reply = reply
        if isEditorVisible, let reply {
            reply.clearsDocumentSelection = { [weak self] in
                guard let tv = self?.textView else { return }
                let loc = tv.selectedRange().location
                tv.setSelectedRange(NSRange(location: loc, length: 0))
            }
        }
    }

    func setVisible(_ visible: Bool) {
        guard visible != isEditorVisible else { return }
        isEditorVisible = visible
        isHidden = !visible
        if visible {
            bindReply(reply)
            scroll(to: session.scrollY)
            textView.layoutGutter()
            textView.window?.makeFirstResponder(textView)
            reportSelection()
        } else {
            flushPendingScrollY()
            reply?.documentSelected(nil)
            if textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
        }
    }

    func showFindInterface() {
        guard isEditorVisible else { return }
        textView.window?.makeFirstResponder(textView)
        textView.finder(.showFindInterface)
    }

    private func scroll(to y: CGFloat) {
        let clip = scrollView.contentView
        if y > 0, let layout = textView.layoutManager {
            let line = Int((y + clip.bounds.height) / FileEditorInk.lineHeight) + 1
            let end = line < lineStarts.count ? lineStarts[line] : textView.textStorage?.length ?? 0
            layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: end))
            textView.sizeToFit()
        }
        let maxY = max(0, (scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(0, y), maxY)))
        scrollView.reflectScrolledClipView(clip)
    }

    func syncFromSession() {
        guard let textView, loadedToken != session.loadToken, !textView.hasMarkedText() else { return }
        loadedToken = session.loadToken
        let selection = textView.selectedRange()
        textView.string = session.text
        if let storage = textView.textStorage {
            storage.setAttributes(baseAttributes, range: NSRange(location: 0, length: storage.length))
        }
        textView.typingAttributes = baseAttributes
        let length = (session.text as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        rebuildLineStarts()
        updateCaret()
        textView.resetCurrentLineTracking()
        scheduleHighlight(delay: 0)
    }

    func tearDown() {
        flushPendingScrollY()
        highlightTask?.cancel()
        highlightTask = nil
        tokenCancellable?.cancel()
        tokenCancellable = nil
        if let tv = textView {
            session.undoManager.removeAllActions(withTarget: tv)
            if let storage = tv.textStorage {
                session.undoManager.removeAllActions(withTarget: storage)
            }
        }
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        boundsObserver = nil
        frameObserver = nil
    }

    deinit {
        highlightTask?.cancel()
        scrollSaveWorkItem?.cancel()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? { session.undoManager }

    func textDidChange(_ notification: Notification) {
        session.editorDidChange(textView.string)
        rebuildLineStarts()
        updateCaret()
        textView.resetCurrentLineTracking()
        textView.needsDisplay = true
        textView.layoutGutter()
        scheduleHighlight(delay: 0.15)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        updateCaret()
        textView.invalidateCurrentLineIfNeeded()
        reportSelection()
    }

    func reportSelection() {
        guard isEditorVisible, let reply, let textView,
              let layout = textView.layoutManager, let container = textView.textContainer else { return }
        if textView.isDraggingSelection {
            reply.documentSelected(nil)
            return
        }
        let range = textView.selectedRange()
        guard range.length > 0 else {
            reply.documentSelected(nil)
            return
        }
        let ns = textView.string as NSString
        guard NSMaxRange(range) <= ns.length else {
            reply.documentSelected(nil)
            return
        }
        let raw = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            reply.documentSelected(nil)
            return
        }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else {
            reply.documentSelected(nil)
            return
        }
        var firstRect: NSRect?
        var lastRect: NSRect?
        let origin = textView.textContainerOrigin
        layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs,
                                       in: container) { rect, _ in
            guard rect.width > 0, rect.height > 0 else { return }
            let inText = rect.offsetBy(dx: origin.x, dy: origin.y)
            var inScroll = textView.convert(inText, to: self.scrollView)
            if !self.scrollView.isFlipped {
                inScroll.origin.y = self.scrollView.bounds.height - inScroll.maxY
            }
            if firstRect == nil { firstRect = inScroll }
            lastRect = inScroll
        }
        guard let first = firstRect, let last = lastRect else {
            reply.documentSelected(nil)
            return
        }
        let startLine = lineIndex(of: range.location) + 1
        let endLine = lineIndex(of: max(range.location, NSMaxRange(range) - 1)) + 1
        let label = startLine == endLine ? "第 \(startLine) 行" : "第 \(startLine)–\(endLine) 行"
        reply.documentSelected(PageReply.Anchor(target: .range(label: label, text: raw), first: first, last: last))
    }

    // MARK: 行与光标

    private func rebuildLineStarts() {
        let text = textView.string as NSString
        let length = text.length
        var starts = [0]
        var buffer = [unichar](repeating: 0, count: 4096)
        var offset = 0
        while offset < length {
            let count = min(buffer.count, length - offset)
            text.getCharacters(&buffer, range: NSRange(location: offset, length: count))
            for index in 0..<count where buffer[index] == 0x0A {
                starts.append(offset + index + 1)
            }
            offset += count
        }
        lineStarts = starts
        textView.updateGutter(lines: starts.count)
    }

    func lineIndex(of location: Int) -> Int {
        var low = 0, high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= location { low = mid } else { high = mid - 1 }
        }
        return low
    }

    var currentLineIndex: Int { lineIndex(of: textView.selectedRange().location) }

    private func updateCaret() {
        let location = textView.selectedRange().location
        let line = lineIndex(of: location)
        let length = (textView.string as NSString).length
        let endsWithNewline = length > 0 && lineStarts.last == length
        let caret = session.caret
        let lineCount = length == 0 ? 0 : (endsWithNewline ? lineStarts.count - 1 : lineStarts.count)
        if caret.line != line + 1 { caret.line = line + 1 }
        if caret.column != location - lineStarts[line] + 1 { caret.column = location - lineStarts[line] + 1 }
        if caret.lineCount != lineCount { caret.lineCount = lineCount }
    }

    // MARK: 高亮

    private func scheduleHighlight(delay: TimeInterval) {
        guard let language else { return }
        highlightVersion += 1
        let version = highlightVersion
        highlightTask?.cancel()
        highlightTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled, version == highlightVersion else { return }
            let text = textView.string
            let runs = await SyntaxHighlighter.shared.runs(for: text, language: language)
            guard !Task.isCancelled, version == highlightVersion else { return }
            guard !textView.hasMarkedText() else {
                scheduleHighlight(delay: 0.3)
                return
            }
            apply(runs)
        }
    }

    private func apply(_ runs: [SyntaxHighlighter.Run]) {
        guard let layout = textView.layoutManager, let storage = textView.textStorage else { return }
        let length = storage.length
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
        for run in runs where run.location + run.length <= length {
            guard let color = FileEditorInk.color(forScope: run.scope) else { continue }
            layout.addTemporaryAttribute(.foregroundColor, value: color,
                                         forCharacterRange: NSRange(location: run.location, length: run.length))
        }
    }
}

extension EditorTextView: TextMenuProviding {
    func menuItems(at point: NSPoint, standard: [DeskMenuItem]) -> [DeskMenuItem] {
        standard + [DeskMenuItem(title: "查找", icon: "magnifyingglass") { [weak self] in
            self?.finder(.showFindInterface)
        }]
    }
}

final class EditorTextView: NSTextView {
    var onSave: (() -> Void)?
    weak var lines: FileEditorNSView?
    private(set) var isDraggingSelection = false
    private(set) var numberEdge = FileEditorInk.numberEdge(lines: 1)
    private let gutter = EditorGutterView()
    private var lastCurrentLineRect: NSRect?
    private var lastCurrentLineIndex = -1

    func resetCurrentLineTracking() {
        lastCurrentLineRect = currentLineRect()
        lastCurrentLineIndex = lines?.currentLineIndex ?? -1
    }

    /// 光标移动时只重绘新旧两行高亮区域，同行左右移动免重绘。
    func invalidateCurrentLineIfNeeded() {
        let nextRect = currentLineRect()
        let nextIndex = lines?.currentLineIndex ?? -1
        let rectChanged = nextRect != lastCurrentLineRect
        if rectChanged {
            if let old = lastCurrentLineRect { setNeedsDisplay(old, avoidAdditionalLayout: true) }
            if let next = nextRect { setNeedsDisplay(next, avoidAdditionalLayout: true) }
            lastCurrentLineRect = nextRect
        }
        if rectChanged || nextIndex != lastCurrentLineIndex {
            lastCurrentLineIndex = nextIndex
            gutter.needsDisplay = true
        }
    }

    func updateGutter(lines count: Int) {
        numberEdge = FileEditorInk.numberEdge(lines: count)
        let inset = NSSize(width: numberEdge + FileEditorInk.gutterGap, height: FileEditorInk.topInset)
        if textContainerInset != inset { textContainerInset = inset }
        layoutGutter()
    }

    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    func installGutter(in scrollView: NSScrollView) {
        gutter.textView = self
        gutter.wantsLayer = true
        gutter.clipsToBounds = true
        scrollView.addSubview(gutter, positioned: .above, relativeTo: scrollView.contentView)
        layoutGutter()
    }

    func layoutGutter() {
        guard gutter.superview != nil, let clip = enclosingScrollView?.contentView else { return }
        let frame = NSRect(x: clip.frame.minX + max(0, -clip.bounds.minX), y: clip.frame.minY,
                           width: numberEdge + FileEditorInk.gutterPad, height: clip.frame.height)
        if gutter.frame != frame { gutter.frame = frame }
        gutter.needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingSelection = true
        super.mouseDown(with: event)
        isDraggingSelection = false
        lines?.reportSelection()
    }

    fileprivate func drawLineNumbers(in gutter: NSView) {
        guard let lines, let layout = layoutManager, let container = textContainer,
              let storage = textStorage, let clip = enclosingScrollView?.contentView else { return }
        let top = clip.bounds.minY
        if let line = currentLineRect() {
            FileEditorInk.currentLine.setFill()
            NSRect(x: 0, y: line.minY - top, width: gutter.bounds.width, height: line.height).fill()
        }
        let origin = textContainerOrigin
        let band = NSRect(x: 0, y: top - origin.y, width: 10_000_000, height: clip.bounds.height)
        let glyphs = layout.glyphRange(forBoundingRect: band, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let starts = lines.lineStarts
        let length = storage.length
        let current = lines.currentLineIndex
        var index = lines.lineIndex(of: characters.location)
        while index < starts.count {
            let start = starts[index]
            if start > NSMaxRange(characters), index > 0 { break }
            let fragment = start >= length
                ? layout.extraLineFragmentRect
                : layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: start), effectiveRange: nil)
            if fragment.height > 0 {
                let lineNumber = index + 1
                let label = "\(lineNumber)" as NSString
                let attributes = index == current
                    ? FileEditorInk.currentLineNumberAttributes
                    : FileEditorInk.lineNumberAttributes
                let labelW = CGFloat(FileEditorInk.digitCount(lineNumber)) * FileEditorInk.digitWidth
                let labelH = FileEditorInk.lineNumberHeight
                label.draw(at: NSPoint(x: numberEdge - labelW,
                                       y: fragment.minY + origin.y - top + (fragment.height - labelH) / 2),
                           withAttributes: attributes)
            }
            index += 1
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "s"):
            onSave?()
            return true
        case (.command, "f"):
            finder(.showFindInterface)
            return true
        case (.command, "g"):
            finder(.nextMatch)
            return true
        case ([.command, .shift], "g"):
            finder(.previousMatch)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    fileprivate func finder(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let line = currentLineRect() else { return }
        FileEditorInk.currentLine.setFill()
        line.intersection(rect).fill()
    }

    private func currentLineRect() -> NSRect? {
        guard selectedRange().length == 0, let layout = layoutManager, let storage = textStorage else { return nil }
        let location = selectedRange().location
        let length = storage.length
        let fragment: NSRect
        if length == 0 || (location >= length && (string as NSString).character(at: length - 1) == 0x0A) {
            fragment = layout.extraLineFragmentRect
        } else {
            let glyph = layout.glyphIndexForCharacter(at: min(location, length - 1))
            fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        guard fragment.height > 0 else { return nil }
        return NSRect(x: 0, y: fragment.minY + textContainerOrigin.y, width: bounds.width, height: fragment.height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let clip = enclosingScrollView?.contentView { size.width = max(size.width, clip.bounds.width) }
        super.setFrameSize(size)
        layoutGutter()
    }
}

private final class EditorGutterView: NSView {
    weak var textView: EditorTextView?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        FileEditorInk.background.setFill()
        bounds.intersection(dirtyRect).fill()
        textView?.drawLineNumbers(in: self)
    }
}
