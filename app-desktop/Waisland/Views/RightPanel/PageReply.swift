import AppKit
import Combine
import QuartzCore

/// 内置浏览器里的「回复」:在网页上选中文字、或用工具条的选取按钮点选一个元素,旁边弹出「回复」;
/// 点它就地变形成像素气泡,写一句话发进选定的会话。
///
/// 发出去的格式同会话区的回复(`ReplyQuote`):引用是选中的文字或元素,末行带上来源(标签号、标题、网址),
/// WAI 据此能用 browser_* 回到这个标签看、接着操作。
@MainActor
final class PageReply: ObservableObject {
    enum Target: Equatable {
        case text(String)
        case element(PageReplyWatcher.Element)
        /// 表格里选中的单元格:`label` 如「工作表「Sheet1」B2:D5」,`text` 是按行列排好的内容
        case range(label: String, text: String)
        /// 文件预览里框出的一块:`image` 是这块的截图,`text` 是框内取得到的文字(可为空)
        case region(label: String, text: String, image: URL)
    }

    /// 回复的对象与它在网页视图里的位置(第一行、最后一行;元素两者相同)
    struct Anchor: Equatable {
        var target: Target
        var first: CGRect
        var last: CGRect
    }

    @Published private(set) var picking = false
    @Published private(set) var anchor: Anchor?
    /// 「回复」已变成气泡
    @Published var composing = false
    @Published var draft = ""
    /// 发出去后气泡上显示一下「已发到…」
    @Published private(set) var sentTo: String?
    /// 这次发到哪个会话:打开气泡时定成当时正打开的会话,在气泡里可以改。
    /// 记在这里而不是视图上:切标签、收起面板再回来,写了一半的气泡还发到原来选的会话
    @Published var sendTarget: ChatSession?

    /// 内置浏览器经它看网页;文件预览的选区由预览页自己报,没有它
    let watcher: PageReplyWatcher?
    /// 文件预览:发出去后清掉页面上的选区
    var clearsDocumentSelection: (() -> Void)?
    private var escapeMonitor: Any?
    /// 每关一次气泡加一:发送后延时收起时核对,用户已经关掉又选了新的就不去收新的
    private var generation = 0

    init(cdp: CDPChannel) {
        let watcher = PageReplyWatcher(cdp: cdp)
        self.watcher = watcher
        watcher.onSelection = { [weak self] selection in
            self?.selected(selection.map { Anchor(target: .text($0.text), first: $0.first, last: $0.last) })
        }
        watcher.onPicked = { [weak self] element in self?.picked(element) }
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
        anchor = selection
    }

    private func picked(_ element: PageReplyWatcher.Element) {
        endPicking()
        Task {
            guard let rect = await watcher?.rect(of: element.backendNodeId) else { return }
            anchor = Anchor(target: .element(element), first: rect, last: rect)
            composing = false
        }
    }

    /// 点选元素后在网页上点了别处:收起「回复」(文字选区点别处时选区没了,自己就收)
    private func pointerDown() {
        guard !composing, !picking, case .element? = anchor?.target else { return }
        anchor = nil
    }

    private func pageMoved() {
        guard case .element(let element)? = anchor?.target else { return }
        Task {
            guard let rect = await watcher?.rect(of: element.backendNodeId) else { return }
            anchor?.first = rect
            anchor?.last = rect
        }
    }

    func togglePicking() {
        guard let watcher else { return }
        if picking { cancelPicking(); return }
        if !composing { anchor = nil }
        picking = true
        // 选取中按 Esc 退出(焦点在网页里,键盘事件先到这里)
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.picking else { return event }
            self.cancelPicking()
            return nil
        }
        Task {
            do { try await watcher.startPicking() } catch { cancelPicking() }
            // 开的途中又点了一下:退出的命令可能先到,这里再关一次,免得选取模式留在网页上
            if !picking { await watcher.stopPicking() }
        }
    }

    /// 切走标签、收起面板、换页、WAI 要驱动这个标签时都退出选取:选取中的点击不会落到网页上
    func cancelPicking() {
        guard picking else { return }
        endPicking()
        Task { await watcher?.stopPicking() }
    }

    private func endPicking() {
        picking = false
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    /// 标签不在面板上了:只收「回复」按钮,写了一半的气泡留着
    func viewHidden() {
        cancelPicking()
        if !composing { anchor = nil }
    }

    /// 换了页面:网页上的位置都不作数了
    func pageChanged() {
        cancelPicking()
        if !composing { anchor = nil }
    }

    /// 离屏快照用:直接摆上一个对象
    func stage(_ anchor: Anchor, composing: Bool, draft: String = "") {
        self.anchor = anchor
        self.composing = composing
        self.draft = draft
    }

    func open(target: ChatSession) {
        guard anchor != nil else { return }
        sentTo = nil
        sendTarget = target
        composing = true
    }

    func close() {
        generation += 1
        composing = false
        anchor = nil
        draft = ""
        sentTo = nil
        sendTarget = nil
    }

    // MARK: 发出去

    /// 引用:选中的文字或元素,末行是来源(WAI 靠它找回这个标签)
    func quote(source: String) -> String {
        switch anchor?.target {
        case .text(let text)?:
            return text + "\n" + source
        case .element(let element)?:
            return ([element.label, element.text].filter { !$0.isEmpty } + [source]).joined(separator: "\n")
        case .range(let label, let text)?:
            return text + "\n" + source + " " + label
        case .region(let label, let text, _)?:
            return (text.isEmpty ? "" : text + "\n") + source + " " + label
        case nil:
            return source
        }
    }

    func send(source: String, to chat: ChatSession, center: SessionCenter) {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, anchor != nil else { return }
        var attached: [Attachment] = []
        if case .region(_, _, let image)? = anchor?.target { attached = [Attachment(url: image)] }
        center.sendPageReply(ReplyQuote.compose(quote: quote(source: source), body: typed), to: chat, attached: attached)
        SoundPlayer.shared.play(.submit)
        sentTo = chat.displayTitle
        if let watcher {
            if case .text? = anchor?.target { Task { await watcher.clearSelection() } }
        } else {
            clearsDocumentSelection?()
        }
        let sent = generation
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard generation == sent else { return }
            close()
        }
    }

    static func defaultTarget(_ surface: SurfaceState) -> ChatSession {
        let open = surface.selectedChat
        return open.role == .main || open.role == .side ? open : surface.center.mainChat
    }
}

extension SessionCenter {
    /// 网页「回复」发进选定的会话:空闲就起一轮,忙就照输入框的规则插话或排队
    func sendPageReply(_ text: String, to chat: ChatSession, attached: [Attachment] = []) {
        if chat.isBusy || chat.isReconfiguring || !chat.isIdle {
            sendWhileBusy(text: text, attached: attached, on: chat)
            return
        }
        let payload = agentPayload(text: text, attached: attached)
        runAgentTurn(on: chat, userBubble: text, agentInput: payload.input,
                     imagePaths: payload.imagePaths, filePaths: payload.filePaths)
    }

    /// 能收网页回复的会话:主会话与侧聊
    var pageReplyTargets: [ChatSession] {
        chatSessions.filter { $0.role == .main || $0.role == .side }
    }
}

// MARK: - 去处

// MARK: - 纯 AppKit 回复浮层

/// 盖在网页/预览/终端视图上的纯 AppKit 叠层：点选元素虚线框、浮动「回复」胶囊与展开像素气泡。
/// 仅胶囊与气泡区域接鼠标，其余区域穿透到底层视图。
@MainActor
final class PageReplyOverlayNSView: FlippedNSView, NSTextViewDelegate {
    nonisolated private static let pillSize = CGSize(width: 66, height: 28)
    nonisolated private static let bubbleHeight: CGFloat = 148
    nonisolated private static let gap: CGFloat = 6
    nonisolated private static let tagLift: CGFloat = 20
    nonisolated private static let tailGap: CGFloat = 14

    let reply: PageReply
    let source: () -> String
    let surface: SurfaceState

    private let elementFrameView = PageReplyElementFrameView()
    private let pillButton = PageReplyPillButton()
    private let bubbleCard = PageReplyBubbleCardView()

    private var menuToken: UUID?
    private var keyMonitor: Any?
    private var wasComposing = false
    private var cancellables: Set<AnyCancellable> = []

    init(reply: PageReply, source: @escaping () -> String, surface: SurfaceState) {
        self.reply = reply
        self.source = source
        self.surface = surface
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false

        elementFrameView.isHidden = true
        addSubview(elementFrameView)

        pillButton.isHidden = true
        pillButton.action = { [weak self] in
            guard let self else { return }
            self.reply.open(target: PageReply.defaultTarget(self.surface))
        }
        addSubview(pillButton)

        bubbleCard.isHidden = true
        bubbleCard.onClose = { [weak self] in self?.reply.close() }
        bubbleCard.onSend = { [weak self] in self?.send() }
        bubbleCard.onPickTarget = { [weak self] anchorView in self?.presentTargets(from: anchorView) }
        bubbleCard.onDraftChanged = { [weak self] text in
            guard let self else { return }
            if self.reply.draft != text { self.reply.draft = text }
        }
        addSubview(bubbleCard)

        if reply.composing, reply.sendTarget == nil {
            reply.sendTarget = PageReply.defaultTarget(surface)
        }

        bindReply()
        syncState(animated: false)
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
        return nil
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
            focusEditor()
        }
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func bindReply() {
        reply.$anchor.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncState(animated: false)
        }.store(in: &cancellables)

        reply.$composing.receive(on: DispatchQueue.main).sink { [weak self] composing in
            guard let self else { return }
            let changed = composing != self.wasComposing
            self.wasComposing = composing
            self.syncState(animated: changed && self.window != nil)
            if composing {
                self.installKeyMonitor()
                self.focusEditor()
            } else {
                self.removeKeyMonitor()
            }
        }.store(in: &cancellables)

        reply.$draft.receive(on: DispatchQueue.main).sink { [weak self] draft in
            self?.bubbleCard.syncDraft(draft)
        }.store(in: &cancellables)

        reply.$sentTo.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncBubbleContent()
        }.store(in: &cancellables)

        reply.$sendTarget.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncBubbleContent()
        }.store(in: &cancellables)
    }

    private func focusEditor() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.reply.composing, self.reply.sentTo == nil else { return }
            self.bubbleCard.focusEditor()
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.reply.composing, self.bubbleCard.isEditorFocused else { return event }
            if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
            if self.menuToken != nil { return event }
            if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.contains(.command) {
                self.send()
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
        reply.sendTarget ?? PageReply.defaultTarget(surface)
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
            sentTo: reply.sentTo,
            targetTitle: targetChat.displayTitle,
            menuOpen: menuToken != nil
        )
    }

    private func syncState(animated: Bool) {
        guard let anchor = reply.anchor else {
            elementFrameView.isHidden = true
            pillButton.isHidden = true
            bubbleCard.isHidden = true
            return
        }

        if case .element(let element) = anchor.target {
            elementFrameView.isHidden = false
            let short = element.label.split(separator: "「").first.map(String.init) ?? element.label
            elementFrameView.configure(label: short, rect: anchor.first)
        } else {
            elementFrameView.isHidden = true
        }

        syncBubbleContent()
        layoutAnchor(anchor, animated: animated)
    }

    override func layout() {
        super.layout()
        elementFrameView.frame = bounds
        if let anchor = reply.anchor {
            layoutAnchor(anchor, animated: false)
        }
    }

    private func layoutAnchor(_ anchor: PageReply.Anchor, animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let placement = Placement(anchor: anchor, size: bounds.size)
        let composing = reply.composing
        let visible = placement.visible || composing

        bubbleCard.setTail(below: placement.below, tailX: placement.tailX)

        if !visible {
            pillButton.isHidden = true
            bubbleCard.isHidden = true
            return
        }

        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if composing {
            pillButton.isHidden = true
            bubbleCard.isHidden = false
            if animate {
                bubbleCard.frame = placement.pill
                bubbleCard.alphaValue = 0.2
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    bubbleCard.animator().frame = placement.bubble
                    bubbleCard.animator().alphaValue = 1
                }
            } else {
                bubbleCard.frame = placement.bubble
                bubbleCard.alphaValue = 1
            }
        } else {
            bubbleCard.isHidden = true
            pillButton.isHidden = false
            if animate {
                pillButton.frame = placement.pill
                pillButton.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    pillButton.animator().alphaValue = 1
                }
            } else {
                pillButton.frame = placement.pill
                pillButton.alphaValue = 1
            }
        }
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
        let items = surface.center.pageReplyTargets.map { chat in
            DeskMenuItem(title: chat.displayTitle, icon: chat === current ? "checkmark" : "") { [weak self] in
                self?.reply.sendTarget = chat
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

    private func send() {
        reply.send(source: source(), to: targetChat, center: surface.center)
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
            var lift: CGFloat = 0
            if case .element = anchor.target { lift = PageReplyOverlayNSView.tagLift }
            let above = anchor.first.minY - PageReplyOverlayNSView.gap - lift - pillSize.height
            let underneath = anchor.last.maxY + PageReplyOverlayNSView.gap
            var isRegion = false
            if case .region = anchor.target { isRegion = true }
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

private final class PageReplyElementFrameView: FlippedNSView {
    private var labelText = ""
    private var targetRect = CGRect.zero

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(label: String, rect: CGRect) {
        labelText = label
        targetRect = rect
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !targetRect.isEmpty else { return }
        let box = CGRect(x: targetRect.minX - 3, y: targetRect.minY - 3,
                         width: targetRect.width + 6, height: targetRect.height + 6)
        ctx.saveGState()
        ctx.setStrokeColor(WaiNSInk.running.cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.stroke(box.insetBy(dx: 0.75, dy: 0.75))
        ctx.restoreGState()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let ns = labelText as NSString
        let textSize = ns.size(withAttributes: attrs)
        let tagRect = CGRect(x: targetRect.minX - 3, y: max(targetRect.minY - 22, 0),
                             width: ceil(textSize.width) + 10, height: 16)
        ctx.saveGState()
        ctx.addPath(WaiPixelArt.windowPath(in: tagRect, step: 2, stairs: 1))
        ctx.setFillColor(WaiNSInk.running.withAlphaComponent(0.85).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ns.draw(at: NSPoint(x: tagRect.minX + 5, y: tagRect.minY + floor((tagRect.height - textSize.height) / 2)),
                withAttributes: attrs)
    }
}

private final class PageReplyPillButton: FlippedNSView {
    var action: (() -> Void)?

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "回复")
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
    var onSend: (() -> Void)?
    var onPickTarget: ((NSView) -> Void)?
    var onDraftChanged: ((String) -> Void)?

    private let bgView = PixelBubbleBgView()
    private let tailView = PixelSpeechTailNSView()
    private let spriteView = StaticSpriteNSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeBtn = PixelCloseButton()

    private let sentIcon = NSImageView()
    private let sentLabel = NSTextField(labelWithString: "")

    private let editorScroll = NSScrollView()
    private let textView = NSTextView()
    private let placeholderLabel = NSTextField(labelWithString: "想让 WAI 怎么处理这里")

    private let targetBtn = PageReplyTargetButton()
    private let hintLabel = NSTextField(labelWithString: "⌘⏎")
    private let sendBtn = PageReplySendButton()

    private var tailBelow = true
    private var tailX: CGFloat = 20
    private var isSent = false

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

        sentIcon.image = waiSymbolImage("checkmark", pointSize: 11, weight: .bold)
        sentIcon.contentTintColor = WaiNSInk.done
        sentIcon.imageScaling = .scaleNone
        sentIcon.imageAlignment = .alignCenter
        sentIcon.isHidden = true
        addSubview(sentIcon)

        sentLabel.font = .systemFont(ofSize: 12.5)
        sentLabel.textColor = WaiNSInk.done
        sentLabel.configureSingleLine(truncation: .byTruncatingTail)
        sentLabel.isHidden = true
        addSubview(sentLabel)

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

        hintLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        addSubview(hintLabel)

        sendBtn.action = { [weak self] in self?.onSend?() }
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

    func configure(summary: String, draft: String, sentTo: String?, targetTitle: String, menuOpen: Bool) {
        titleLabel.stringValue = "回复 " + summary
        syncDraft(draft)
        targetBtn.configure(title: "发到 \(targetTitle)", menuOpen: menuOpen)

        if let sentTo {
            isSent = true
            sentLabel.stringValue = "已发到 \(sentTo)"
            sentIcon.isHidden = false
            sentLabel.isHidden = false
            editorScroll.isHidden = true
            placeholderLabel.isHidden = true
            targetBtn.isHidden = true
            hintLabel.isHidden = true
            sendBtn.isHidden = true
        } else {
            isSent = false
            sentIcon.isHidden = true
            sentLabel.isHidden = true
            editorScroll.isHidden = false
            placeholderLabel.isHidden = !draft.isEmpty
            targetBtn.isHidden = false
            hintLabel.isHidden = false
            sendBtn.isHidden = false
        }
        needsLayout = true
    }

    func syncDraft(_ draft: String) {
        if textView.string != draft, !textView.hasMarkedText() {
            textView.string = draft
        }
        placeholderLabel.isHidden = isSent || !draft.isEmpty
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendBtn.alphaValue = empty ? 0.45 : 1
    }

    func focusEditor() {
        window?.makeFirstResponder(textView)
    }

    func textDidChange(_ notification: Notification) {
        let value = textView.string
        placeholderLabel.isHidden = !value.isEmpty
        let empty = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendBtn.alphaValue = empty ? 0.45 : 1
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
        if isSent {
            let sw = sentLabel.fittedWidth
            let sh = sentLabel.fittedHeight
            let total = 14 + 6 + sw
            let cy = bodyTop + floor((h - pad - bodyTop - sh) / 2)
            let sx = floor((w - total) / 2)
            sentIcon.frame = NSRect(x: sx, y: cy + floor((sh - 14) / 2), width: 14, height: 14)
            sentLabel.frame = NSRect(x: sx + 14 + 6, y: cy, width: sw, height: sh)
            return
        }

        let footerH: CGFloat = 24
        let footerY = h - pad - footerH
        let sendSize = sendBtn.intrinsicContentSize
        let sendX = w - pad - sendSize.width
        sendBtn.frame = NSRect(x: sendX, y: footerY + floor((footerH - sendSize.height) / 2),
                               width: sendSize.width, height: sendSize.height)

        let hintW = hintLabel.fittedWidth
        let hintH = hintLabel.fittedHeight
        let hintX = sendX - 10 - hintW
        hintLabel.frame = NSRect(x: hintX, y: footerY + floor((footerH - hintH) / 2), width: hintW, height: hintH)

        let targetMaxW = max(40, hintX - 6 - pad)
        let targetW = min(targetMaxW, targetBtn.preferredWidth)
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

private final class PageReplySendButton: FlippedNSView {
    var action: (() -> Void)?
    private let label = NSTextField(labelWithString: "发送")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = NSColor.black.withAlphaComponent(0.85)
        label.alignment = .center
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 24, height: label.fittedHeight + 8)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 0, y: floor((bounds.height - lh) / 2), width: bounds.width, height: lh)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.addPath(WaiPixelArt.windowPath(in: bounds, step: 3, stairs: 1))
        ctx.setFillColor(WaiNSInk.standby.cgColor)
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
