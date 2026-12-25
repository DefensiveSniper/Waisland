import AppKit
import Combine
import QuartzCore

/// 管理网页与文件预览的选区、回复气泡和草稿。引用随消息附上来源，方便会话定位原内容。
@MainActor
final class PageReply: ObservableObject {
    enum Target: Equatable {
        case text(String)
        case element(PageReplyWatcher.Element)
        /// 表格里选中的单元格:`label` 如「工作表「Sheet1」B2:D5」,`text` 是按行列排好的内容
        case range(label: String, text: String)
        /// 网页或文件预览里框出的一块:`image` 是这块的截图,`text` 是框内取得到的文字(可为空)
        case region(label: String, text: String, image: URL)
    }

    /// 回复的对象与它在网页视图里的位置(第一行、最后一行;元素两者相同)
    struct Anchor: Equatable {
        var target: Target
        var first: CGRect
        var last: CGRect

        var boxHidden = false

        var boxRect: CGRect? {
            guard !boxHidden else { return nil }
            switch target {
            case .region, .element: return first
            default: return nil
            }
        }
    }

    @Published private(set) var picking = false
    @Published private(set) var anchor: Anchor?
    /// 「引用」已变成气泡
    @Published var composing = false
    @Published var draft = ""
    /// 记录打开气泡时的来源，页面跳转后仍引用原内容。
    private var sourceAtOpen = ""
    @Published var draftTarget: ChatSession?

    /// 内置浏览器经它看网页;文件预览的选区由预览页自己报,没有它
    let watcher: PageReplyWatcher?
    /// 结束注释时释放原文选区。
    var clearsDocumentSelection: (() -> Void)?
    private var escapeMonitor: Any?

    init(cdp: CDPChannel) {
        let watcher = PageReplyWatcher(cdp: cdp)
        self.watcher = watcher
        watcher.onSelection = { [weak self] selection in
            self?.selected(selection.map { Anchor(target: .text($0.text), first: $0.first, last: $0.last) })
        }
        watcher.onMoved = { [weak self] in self?.pageMoved() }
        watcher.onPointerDown = { [weak self] in self?.pointerDown() }
    }

    /// 文件预览用
    init() {
        watcher = nil
    }

    // MARK: 选区与点选

    /// 文件预览的页面报上来的选区
    func documentSelected(_ selection: Anchor?) {
        selected(selection)
    }

    private func selected(_ selection: Anchor?) {
        guard !picking else { return }
        if composing {
            // 气泡开着:同一段内容滚动时跟着走,选区没了也不收(用户可能正在别处点)
            if let selection, selection.target == anchor?.target {
                anchor?.first = selection.first
                anchor?.last = selection.last
            }
            return
        }
        if selection?.target != anchor?.target { discardRegion() }
        anchor = selection
    }

    func finishPicking(_ selection: Anchor) {
        guard picking else { return }
        cancelPicking()
        anchor = selection
    }

    private func pointerDown() {
        guard !composing, !picking else { return }
        switch anchor?.target {
        case .element?, .region?: close()
        default: break
        }
    }

    private func pageMoved() {
        if case .region? = anchor?.target {
            if composing { anchor?.boxHidden = true } else { close() }
            return
        }
        guard case .element(let element)? = anchor?.target else { return }
        Task {
            let rect = await watcher?.rect(of: element.backendNodeId)
            guard anchor?.target == .element(element) else { return }
            if let rect {
                anchor = Anchor(target: .element(element), first: rect, last: rect)
            } else if !composing { anchor = nil }
        }
    }

    func togglePicking() {
        guard watcher != nil, !composing else { return }
        if picking { cancelPicking(); return }
        close()
        picking = true
        // 选取中按 Esc 退出(焦点在网页里,键盘事件先到这里)
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.picking else { return event }
            self.cancelPicking()
            return nil
        }
        Task { if picking { await watcher?.clearSelection() } }
    }

    func cancelPicking() {
        guard picking else { return }
        picking = false
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    /// 标签不在面板上了:只收「引用」按钮,写了一半的气泡留着
    func viewHidden() {
        cancelPicking()
        if !composing { close() }
    }

    /// 换了页面:网页上的位置都不作数了
    func pageChanged() {
        cancelPicking()
        if !composing { close() }
    }

    /// 离屏快照用:直接摆上一个对象
    func stage(_ anchor: Anchor, composing: Bool, draft: String = "") {
        self.anchor = anchor
        self.composing = composing
        self.draft = draft
    }

    func open(target: ChatSession, source: String) {
        guard anchor != nil else { return }
        sourceAtOpen = source
        draftTarget = target
        composing = true
    }

    func close() {
        discardRegion()
        reset()
    }

    // 选区取消时删除本次生成的图片，加入草稿后由引用持有。
    private func discardRegion() {
        if case .region(_, _, let image)? = anchor?.target { try? FileManager.default.removeItem(at: image) }
    }

    private func reset() {
        if composing {
            if let watcher {
                if case .text? = anchor?.target { Task { await watcher.clearSelection() } }
            } else {
                clearsDocumentSelection?()
            }
        }
        composing = false
        anchor = nil
        draft = ""
        sourceAtOpen = ""
        draftTarget = nil
    }

    enum Action { case add, send }

    /// 两个入口都先把当前选区交给目标会话，只有明确发送才提交整份草稿。
    func commit(_ action: Action, on surface: SurfaceState) {
        guard composing, let anchor, let chat = draftTarget,
              surface.center.chatSessions.contains(where: { $0 === chat }) else { return }
        var item: ReplyQuote
        switch anchor.target {
        case .text(let text):
            item = ReplyQuote(text: text)
        case .element(let element):
            item = ReplyQuote(text: [element.label, element.text].filter { !$0.isEmpty }.joined(separator: "\n"))
        case .range(let label, let text):
            item = ReplyQuote(text: text, label: label)
        case .region(let label, let text, let image):
            item = ReplyQuote(text: text, image: image, label: label)
        }
        item.source = sourceAtOpen
        item.note = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        reset()
        surface.switchTo(chat)
        surface.replyQuotes.append(item)
        if action == .send { surface.sendDraft() }
    }

    static func defaultTarget(_ surface: SurfaceState) -> ChatSession {
        let open = surface.selectedChat
        return surface.center.chatSessions.contains(where: { $0 === open }) ? open : surface.center.mainChat
    }
}

// MARK: - 纯 AppKit 回复浮层

/// 盖在网页/预览/终端视图上的纯 AppKit 叠层：点选元素虚线框、浮动「引用」胶囊与展开像素气泡。
/// 选取时拦截网页手势，平时仅胶囊与气泡接收鼠标。
@MainActor
final class PageReplyOverlayNSView: FlippedNSView, NSTextViewDelegate {
    nonisolated private static let pillSize = CGSize(width: 66, height: 28)
    nonisolated private static let bubbleHeight: CGFloat = 148
    nonisolated private static let gap: CGFloat = 6
    nonisolated private static let tailGap: CGFloat = 14

    let reply: PageReply
    let source: () -> String
    let surface: SurfaceState

    let picker: BrowserPickerView?
    private let pillButton = PageReplyPillButton()
    private let bubbleCard = PageReplyBubbleCardView()

    private var menuToken: UUID?
    private var keyMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []

    init(reply: PageReply, source: @escaping () -> String, surface: SurfaceState) {
        self.reply = reply
        picker = reply.watcher.map { BrowserPickerView(reply: reply, watcher: $0) }
        self.source = source
        self.surface = surface
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false

        if let picker { addSubview(picker) }

        pillButton.isHidden = true
        pillButton.action = { [weak self] in
            guard let self else { return }
            self.reply.open(target: PageReply.defaultTarget(self.surface), source: self.source())
        }
        addSubview(pillButton)

        bubbleCard.isHidden = true
        bubbleCard.onClose = { [weak self] in self?.reply.close() }
        bubbleCard.onCommit = { [weak self] action in
            guard let self else { return }
            self.reply.commit(action, on: self.surface)
        }
        bubbleCard.onPickTarget = { [weak self] anchorView in self?.presentTargets(from: anchorView) }
        bubbleCard.onDraftChanged = { [weak self] text in
            guard let self else { return }
            if self.reply.draft != text { self.reply.draft = text }
        }
        addSubview(bubbleCard)

        if reply.composing, reply.draftTarget == nil {
            reply.draftTarget = PageReply.defaultTarget(surface)
        }

        bindReply()
        syncState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        if !bubbleCard.isHidden, bubbleCard.alphaValue > 0.01, bubbleCard.frame.contains(local) {
            return bubbleCard.hitTest(local)
        }
        if !pillButton.isHidden, pillButton.alphaValue > 0.01, pillButton.frame.contains(local) {
            return pillButton.hitTest(local)
        }
        return reply.picking && bounds.contains(local) ? picker : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            pauseForHide()
        } else {
            resumeAfterShow()
        }
    }

    func pauseForHide() {
        removeKeyMonitor()
        if let menuToken { FloatingMenu.dismiss(token: menuToken) }
        menuToken = nil
        if bubbleCard.isEditorFocused {
            window?.makeFirstResponder(nil)
        }
    }

    func resumeAfterShow() {
        if window != nil, reply.composing {
            installKeyMonitor()
            bubbleCard.focusEditor()
        }
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func bindReply() {
        reply.$anchor.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncState()
        }.store(in: &cancellables)

        reply.$composing.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.syncState()
            if self.reply.composing {
                self.resumeAfterShow()
            } else {
                self.pauseForHide()
            }
        }.store(in: &cancellables)

        reply.$draft.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.bubbleCard.syncDraft(self.reply.draft)
        }.store(in: &cancellables)

        reply.$draftTarget.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncBubbleContent()
        }.store(in: &cancellables)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.reply.composing, self.menuToken == nil,
                  event.window === self.window, self.bubbleCard.isEditorFocused,
                  let editor = event.window?.firstResponder as? NSTextView, !editor.hasMarkedText() else { return event }
            if event.keyCode == 36 || event.keyCode == 76 {
                switch event.modifierFlags.intersection([.shift, .option, .control, .command]) {
                case []: self.reply.commit(.add, on: self.surface)
                case .command: self.reply.commit(.send, on: self.surface)
                case .shift, .option: editor.insertNewlineIgnoringFieldEditor(nil)
                default: return event
                }
                return nil
            }
            if event.keyCode == 53 {
                self.reply.close()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private var targetChat: ChatSession {
        reply.draftTarget ?? PageReply.defaultTarget(surface)
    }

    private static func singleLine(_ raw: String) -> String {
        raw.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private var summary: String {
        switch reply.anchor?.target {
        case .text(let text)?: return "「\(Self.singleLine(text))」"
        case .element(let element)?: return Self.singleLine(element.label)
        case .range(let label, _)?: return Self.singleLine(label)
        case .region(let label, _, _)?: return Self.singleLine(label)
        case nil: return ""
        }
    }

    private func syncBubbleContent() {
        bubbleCard.configure(
            summary: summary,
            draft: reply.draft,
            targetTitle: targetChat.displayTitle,
            menuOpen: menuToken != nil
        )
    }

    private func syncState() {
        guard let anchor = reply.anchor else {
            pillButton.isHidden = true
            bubbleCard.isHidden = true
            return
        }

        syncBubbleContent()
        layoutAnchor(anchor)
    }

    override func layout() {
        super.layout()
        picker?.frame = bounds
        if let anchor = reply.anchor {
            layoutAnchor(anchor)
        }
    }

    private func layoutAnchor(_ anchor: PageReply.Anchor) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let placement = Placement(anchor: anchor, size: bounds.size)
        if reply.composing {
            bubbleCard.setTail(below: placement.below, tailX: placement.tailX)
            bubbleCard.frame = placement.bubble
        } else {
            pillButton.frame = placement.pill
        }
        pillButton.isHidden = reply.composing || !placement.visible
        bubbleCard.isHidden = !reply.composing
    }

    private func presentTargets(from anchorView: NSView) {
        guard let window = anchorView.window else { return }
        if let token = menuToken {
            FloatingMenu.dismiss(token: token)
            menuToken = nil
            syncBubbleContent()
            return
        }
        let current = targetChat
        let items = surface.center.chatSessions.map { chat in
            DeskMenuItem(title: chat.displayTitle, icon: chat === current ? "checkmark" : "") { [weak self] in
                self?.reply.draftTarget = chat
            }
        }
        let anchor = window.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
        let token = UUID()
        menuToken = token
        syncBubbleContent()
        FloatingMenu.present(items, anchor: anchor, host: window, token: token) { [weak self] in
            if self?.menuToken == token {
                self?.menuToken = nil
                self?.syncBubbleContent()
            }
        }
    }

    private struct Placement {
        let pill: CGRect
        let bubble: CGRect
        let below: Bool
        let tailX: CGFloat
        let visible: Bool

        init(anchor: PageReply.Anchor, size: CGSize) {
            let w = size.width, h = size.height
            let pillSize = PageReplyOverlayNSView.pillSize
            let midX = anchor.first.midX
            let above = anchor.first.minY - PageReplyOverlayNSView.gap - pillSize.height
            let underneath = anchor.last.maxY + PageReplyOverlayNSView.gap
            let isRegion = anchor.boxRect != nil
            let py = isRegion
                ? (underneath + pillSize.height <= h - 4 ? underneath : anchor.last.maxY - pillSize.height - PageReplyOverlayNSView.gap)
                : above >= 4 ? above
                : underneath + pillSize.height <= h - 4 ? underneath
                : max(anchor.first.minY, 0) + PageReplyOverlayNSView.gap
            let preferredX = isRegion ? anchor.last.maxX - pillSize.width : midX - pillSize.width / 2
            let px = min(max(preferredX, 6), w - 6 - pillSize.width)
            pill = CGRect(x: px, y: min(max(py, 4), h - pillSize.height - 4), width: pillSize.width, height: pillSize.height)

            let bw = min(w - 20, 380), bh = PageReplyOverlayNSView.bubbleHeight
            var by = anchor.last.maxY + PageReplyOverlayNSView.tailGap
            below = by + bh <= h - 8 || anchor.first.minY - PageReplyOverlayNSView.tailGap - bh < 8
            if !below { by = anchor.first.minY - PageReplyOverlayNSView.tailGap - bh }
            let pointX = below ? anchor.last.midX : anchor.first.midX
            let bx = min(max(pointX - bw / 2, 10), w - 10 - bw)
            bubble = CGRect(x: bx, y: min(max(by, 8), max(8, h - bh - 8)), width: bw, height: bh)
            tailX = min(max(pointX - bx - 12, 14), bw - 38)
            visible = anchor.last.maxY > 0 && anchor.first.minY < h
        }
    }
}

// MARK: - 回复浮层子视图

private final class PageReplyPillButton: FlippedNSView {
    var action: (() -> Void)?

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "引用")
    private let overlayLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(white: 0.2, alpha: 0.98).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        overlayLayer.cornerRadius = 8
        overlayLayer.cornerCurve = .continuous
        layer?.addSublayer(overlayLayer)

        icon.image = waiSymbolImage("arrowshape.turn.up.left", pointSize: 11, weight: .semibold)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.frame = bounds
        CATransaction.commit()
        let lw = label.fittedWidth
        let lh = label.fittedHeight
        let totalW = 13 + 5 + lw
        let x = floor((bounds.width - totalW) / 2)
        icon.frame = NSRect(x: x, y: floor((bounds.height - 14) / 2), width: 13, height: 14)
        label.frame = NSRect(x: x + 13 + 5, y: floor((bounds.height - lh) / 2), width: lw, height: lh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // 留出阴影不裁切边界，用精确 bounds 跟踪
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        NSCursor.arrow.set()
        updateHighlight()
    }

    override func mouseMoved(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateHighlight()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateHighlight()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateHighlight()
        if fire { action?() }
    }

    private func updateHighlight() {
        let alpha: CGFloat = pressed ? 0.15 : hovering ? 0.09 : 0
        overlayLayer.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
    }
}

@MainActor
private final class PageReplyBubbleCardView: FlippedNSView, NSTextViewDelegate {
    var onClose: (() -> Void)?
    var onCommit: ((PageReply.Action) -> Void)?
    var onPickTarget: ((NSView) -> Void)?
    var onDraftChanged: ((String) -> Void)?

    private let bgView = PixelBubbleBgView()
    private let tailView = PixelSpeechTailNSView()
    private let spriteView = StaticSpriteNSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeBtn = PixelCloseButton()

    private let editorScroll = NSScrollView()
    private let textView = NSTextView()
    private let placeholderLabel = NSTextField(labelWithString: "添加注释（可选）")

    private let targetBtn = PageReplyTargetButton()
    private let addBtn = PageReplyActionButton(title: "添加注释", shortcut: "↩", primary: true)
    private let sendBtn = PageReplyActionButton(title: "发送", shortcut: "⌘↩", primary: false)

    private var tailBelow = true
    private var tailX: CGFloat = 20

    var isEditorFocused: Bool {
        window?.firstResponder === textView
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false

        addSubview(bgView)
        addSubview(tailView)
        addSubview(spriteView)

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(titleLabel)

        closeBtn.action = { [weak self] in self?.onClose?() }
        addSubview(closeBtn)

        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = NSColor.white.withAlphaComponent(0.9)
        textView.insertionPointColor = NSColor.white.withAlphaComponent(0.9)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 0, height: 0)

        editorScroll.documentView = textView
        editorScroll.drawsBackground = false
        editorScroll.hasVerticalScroller = true
        editorScroll.autohidesScrollers = true
        editorScroll.scrollerStyle = .overlay
        editorScroll.borderType = .noBorder
        addSubview(editorScroll)

        placeholderLabel.font = .systemFont(ofSize: 13)
        placeholderLabel.textColor = NSColor.white.withAlphaComponent(0.32)
        placeholderLabel.isEditable = false
        placeholderLabel.isSelectable = false
        addSubview(placeholderLabel)

        targetBtn.action = { [weak self] in
            guard let self else { return }
            self.onPickTarget?(self.targetBtn)
        }
        addSubview(targetBtn)

        addBtn.action = { [weak self] in self?.onCommit?(.add) }
        sendBtn.action = { [weak self] in self?.onCommit?(.send) }
        addSubview(addBtn)
        addSubview(sendBtn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTail(below: Bool, tailX: CGFloat) {
        tailBelow = below
        self.tailX = tailX
        tailView.pointingUp = below
        needsLayout = true
    }

    func configure(summary: String, draft: String, targetTitle: String, menuOpen: Bool) {
        titleLabel.stringValue = "引用 " + summary
        syncDraft(draft)
        targetBtn.configure(title: targetTitle, menuOpen: menuOpen)
        needsLayout = true
    }

    func syncDraft(_ draft: String) {
        if textView.string != draft, !textView.hasMarkedText() {
            textView.string = draft
        }
        placeholderLabel.isHidden = !draft.isEmpty
    }

    func focusEditor() {
        window?.makeFirstResponder(textView)
    }

    func textDidChange(_ notification: Notification) {
        let value = textView.string
        placeholderLabel.isHidden = !value.isEmpty
        onDraftChanged?(value)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        bgView.frame = bounds
        let tailY: CGFloat = tailBelow ? -12 : (h - 3)
        tailView.frame = NSRect(x: tailX, y: tailY, width: 24, height: 15)

        let pad: CGFloat = 12
        spriteView.frame = NSRect(x: pad, y: pad + 1, width: 16, height: 16)
        closeBtn.frame = NSRect(x: w - pad - 18, y: pad, width: 18, height: 18)
        let titleX = pad + 16 + 7
        let titleH = min(18, titleLabel.fittedHeight)
        titleLabel.frame = NSRect(x: titleX, y: pad + floor((18 - titleH) / 2),
                                  width: max(0, closeBtn.frame.minX - 4 - titleX), height: titleH)

        let bodyTop = pad + 18 + 8

        let footerH: CGFloat = 24
        let footerY = h - pad - footerH
        var trailing = w - pad
        for button in [sendBtn, addBtn] {
            let width = button.preferredWidth(compact: w < 278)
            button.frame = NSRect(x: trailing - width, y: footerY, width: width, height: footerH)
            trailing = button.frame.minX - 8
        }
        let targetW = min(max(0, trailing - pad), targetBtn.preferredWidth)
        targetBtn.frame = NSRect(x: pad, y: footerY, width: targetW, height: footerH)

        let editorH = max(20, footerY - 8 - bodyTop)
        let editorW = max(0, w - pad * 2)
        editorScroll.frame = NSRect(x: pad, y: bodyTop, width: editorW, height: editorH)
        textView.minSize = NSSize(width: editorW, height: editorH)
        if textView.frame.width != editorW || textView.frame.height < editorH {
            textView.frame = NSRect(x: 0, y: 0, width: editorW, height: max(editorH, textView.frame.height))
        }
        let ph = placeholderLabel.fittedHeight
        placeholderLabel.frame = NSRect(x: pad + 5, y: bodyTop, width: max(0, editorW - 5), height: ph)
    }
}

private final class PixelBubbleBgView: FlippedNSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.5
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -6)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let path = WaiPixelArt.windowPath(in: bounds.insetBy(dx: 0.75, dy: 0.75), step: 4, stairs: 2)
        ctx.addPath(path)
        ctx.setFillColor(MarkdownTableStyle.bg.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(MarkdownTableStyle.border.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
    }
}

private final class PixelSpeechTailNSView: FlippedNSView {
    var pointingUp = true { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        WaiPixelArt.drawSpeechTail(in: ctx, border: MarkdownTableStyle.border, fill: MarkdownTableStyle.bg,
                                   pointingUp: pointingUp, cell: 3)
    }
}

private final class StaticSpriteNSView: FlippedNSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        WaiPixelArt.drawStaticSprite(in: ctx, size: min(bounds.width, bounds.height), tint: WaiNSInk.standby)
    }
}

private final class PixelCloseButton: FlippedNSView {
    var action: (() -> Void)?
    private let icon = NSImageView()
    private var tracking: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        icon.image = waiSymbolImage("xmark", pointSize: 9, weight: .bold)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() { super.layout(); icon.frame = bounds }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.addPath(WaiPixelArt.windowPath(in: bounds, step: 2, stairs: 1))
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
        ctx.fillPath()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
}

private final class PageReplyTargetButton: FlippedNSView {
    var action: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var menuOpen = false

    var preferredWidth: CGFloat {
        label.fittedWidth + 4 + 10
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        label.font = .systemFont(ofSize: 11.5)
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)

        chevron.image = waiSymbolImage("chevron.down", pointSize: 8.5, weight: .bold)
        chevron.imageScaling = .scaleNone
        chevron.imageAlignment = .alignCenter
        addSubview(chevron)
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, menuOpen: Bool) {
        label.stringValue = title
        self.menuOpen = menuOpen
        updateTint()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let lh = ceil(label.intrinsicContentSize.height)
        let lw = max(0, min(label.fittedWidth, bounds.width - 14))
        label.frame = NSRect(x: 0, y: floor((bounds.height - lh) / 2), width: lw, height: lh)
        chevron.frame = NSRect(x: lw + 4, y: floor((bounds.height - 10) / 2), width: 10, height: 10)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateTint()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateTint()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }

    private func updateTint() {
        let color = NSColor.white.withAlphaComponent(hovering || menuOpen ? 0.85 : 0.55)
        label.textColor = color
        chevron.contentTintColor = color
    }
}

private final class PageReplyActionButton: FlippedNSView {
    var action: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let title: String
    private let shortcut: String
    private let primary: Bool

    init(title: String, shortcut: String, primary: Bool) {
        self.title = title
        self.shortcut = shortcut
        self.primary = primary
        super.init(frame: .zero)
        toolTip = (primary ? "添加到会话草稿" : "发送当前引用和会话草稿") + "  " + shortcut
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = (primary ? NSColor.black : NSColor.white).withAlphaComponent(0.88)
        label.alignment = .center
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func accessibilityPerformPress() -> Bool {
        action?()
        return true
    }

    func preferredWidth(compact: Bool) -> CGFloat {
        let text = compact ? title : title + "  " + shortcut
        if label.stringValue != text { label.stringValue = text }
        return label.fittedWidth + (compact ? 10 : 16)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 0, y: floor((bounds.height - lh) / 2), width: bounds.width, height: lh)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.addPath(WaiPixelArt.windowPath(in: bounds, step: 3, stairs: 1))
        ctx.setFillColor((primary ? WaiNSInk.standby : NSColor.white.withAlphaComponent(0.12)).cgColor)
        ctx.fillPath()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
}

extension BrowserSession {
    /// 回复的来源一行:标签号让 WAI 能用 browser_* 回到这里
    var replySource: String {
        var parts = ["来自内置浏览器"]
        if let id = tabID { parts.append("标签 \(BrowserTools.label(for: id))") }
        if let title, !title.isEmpty { parts.append("「\(title)」") }
        parts.append(currentURL?.absoluteString ?? "")
        return parts.joined(separator: " ")
    }
}
