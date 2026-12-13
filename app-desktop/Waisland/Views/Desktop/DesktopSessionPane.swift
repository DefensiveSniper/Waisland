import AppKit
import Combine
import QuartzCore

/// 主窗口会话页常量与目录解析工具。
enum DesktopSessionPane {
    static let contentWidth: CGFloat = 700

    /// 会话的工作目录:工单取登记表里的 cwd,其余取内核桥的启动目录。
    @MainActor
    static func workingDirectory(of chat: ChatSession, cluster: BotCluster) -> String? {
        if let id = chat.ticketID, let ticket = cluster.ticket(id) { return ticket.directory }
        return (chat.agent as? AppServerBridge)?.workingDirectory.path
    }
}

// MARK: - 纯 AppKit 宽版审批卡与邮件预览

/// 宽版审批卡:命令/邮件预览、来源与工作目录一屏看全,⌘⏎ 允许、⌘. 拒绝。
@MainActor
final class DesktopApprovalCardNSView: FlippedNSView, SessionPendingCardView {
    let request: ApprovalRequest
    var onDeny: () -> Void
    var onAllow: () -> Void
    var onHeightInvalidated: (() -> Void)?

    private let logoView = PixelLogoNSView(state: .waiting, size: 18)
    private let titleLabel = NSTextField(labelWithString: "")
    private var tagContainer: FlippedNSView?
    private var tagLabel: NSTextField?

    private var emailPreview: ApprovalEmailPreviewNSView?
    private var commandContainer: FlippedNSView?
    private var commandAccentBar: FlippedNSView?
    private var commandTextView: ApprovalCommandTextNSView?

    private var detailLabel: NSTextField?
    private var cwdLabel: NSTextField?
    private let kbdLabel = NSTextField(labelWithString: "⌘↩ 允许，⌘. 拒绝")
    private let denyButton: PixelCardButtonNSView
    private let allowButton: PixelCardButtonNSView

    private var source: (tag: String?, detail: String?) {
        guard let reason = request.reason, !reason.isEmpty else { return (nil, nil) }
        guard reason.hasPrefix("来自") else { return (nil, reason) }
        if let colon = reason.firstIndex(of: "：") {
            let detail = String(reason[reason.index(after: colon)...])
            return (String(reason[..<colon]), detail.isEmpty ? nil : detail)
        }
        return (reason, nil)
    }

    private var cwdText: String? {
        guard let cwd = request.cwd, !cwd.isEmpty else { return nil }
        let home = NSHomeDirectory()
        return cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd
    }

    init(request: ApprovalRequest, onDeny: @escaping () -> Void, onAllow: @escaping () -> Void) {
        self.request = request
        self.onDeny = onDeny
        self.onAllow = onAllow
        self.denyButton = PixelCardButtonNSView(
            title: "拒绝",
            style: .plain(restAlpha: 0.10, hoverAlpha: 0.16),
            shape: .rounded(8),
            font: .systemFont(ofSize: 13, weight: .semibold),
            horizontalPadding: 16,
            fixedHeight: 32
        )
        self.allowButton = PixelCardButtonNSView(
            title: "允许",
            style: .solid(color: WaiNSInk.waiting, textColor: PixelCardNSInk.deskOnAccent),
            shape: .rounded(8),
            font: .systemFont(ofSize: 13, weight: .semibold),
            horizontalPadding: 16,
            fixedHeight: 32
        )
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = WaiNSInk.waiting.withAlphaComponent(0.06).cgColor
        layer?.borderColor = WaiNSInk.waiting.withAlphaComponent(0.45).cgColor
        layer?.borderWidth = 1

        addSubview(logoView)

        titleLabel.stringValue = ApprovalBanner.title(for: request)
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = PixelCardNSInk.deskPrimary
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(titleLabel)

        let src = source
        if let tag = src.tag {
            let pill = FlippedNSView()
            pill.wantsLayer = true
            pill.layer?.cornerCurve = .continuous
            pill.layer?.borderColor = WaiNSInk.waiting.withAlphaComponent(0.4).cgColor
            pill.layer?.borderWidth = 1
            let lbl = NSTextField(labelWithString: tag)
            lbl.font = .systemFont(ofSize: 11.5)
            lbl.textColor = WaiNSInk.waiting
            lbl.configureSingleLine(truncation: .byTruncatingTail)
            pill.addSubview(lbl)
            addSubview(pill)
            tagContainer = pill
            tagLabel = lbl
        }

        if case .email(let mail)? = request.preview {
            let preview = ApprovalEmailPreviewNSView(mail: mail)
            addSubview(preview)
            emailPreview = preview
        } else {
            let box = FlippedNSView()
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
            box.layer?.cornerRadius = 8
            box.layer?.cornerCurve = .continuous
            let bar = FlippedNSView()
            bar.wantsLayer = true
            bar.layer?.backgroundColor = WaiNSInk.waiting.cgColor
            bar.layer?.cornerRadius = 2
            let cmd = ApprovalCommandTextNSView(request: request, size: 13,
                                                color: PixelCardNSInk.deskPrimary, lines: 8)
            box.addSubview(bar)
            box.addSubview(cmd)
            addSubview(box)
            commandContainer = box
            commandAccentBar = bar
            commandTextView = cmd
        }

        if let detail = src.detail {
            let lbl = DetailTextFactory.label(detail, font: .systemFont(ofSize: 12),
                                              color: PixelCardNSInk.deskMuted)
            addSubview(lbl)
            detailLabel = lbl
        }

        if let cwdText {
            let lbl = NSTextField(labelWithString: cwdText)
            lbl.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            lbl.textColor = PixelCardNSInk.deskSecondary
            lbl.configureSingleLine(truncation: .byTruncatingMiddle)
            addSubview(lbl)
            cwdLabel = lbl
        }

        kbdLabel.font = .systemFont(ofSize: 12)
        kbdLabel.textColor = PixelCardNSInk.deskSecondary
        kbdLabel.configureSingleLine()
        addSubview(kbdLabel)

        denyButton.action = { [weak self] in self?.onDeny() }
        allowButton.action = { [weak self] in self?.onAllow() }
        addSubview(denyButton)
        addSubview(allowButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        if let tv = window?.firstResponder as? NSTextView, tv.hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command {
            if event.keyCode == 36 || event.keyCode == 76 {
                onAllow()
                return true
            } else if event.charactersIgnoringModifiers == "." {
                onDeny()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(160, width)
        let innerW = max(60, w - 32)
        var y: CGFloat = 14 + 20 + 12
        if let email = emailPreview {
            y += email.measureHeight(width: innerW)
        } else if let cmd = commandTextView {
            let cmdW = max(40, innerW - 24 - 3 - 10)
            y += cmd.measureHeight(width: cmdW) + 20
        }
        if let detail = detailLabel {
            y += 12 + DetailTextFactory.measure(detail, width: innerW)
        }
        y += 12 + 32 + 14
        return ceil(y)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 32 else { return }
        let innerW = w - 32
        var y: CGFloat = 14

        // 1. 标题行
        let headerH: CGFloat = 20
        logoView.frame = NSRect(x: 16, y: y + 1, width: 18, height: 18)
        let titleW = min(titleLabel.fittedWidth, max(40, innerW - 27))
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 16 + 18 + 9, y: y + floor((headerH - titleH) / 2),
                                  width: titleW, height: titleH)
        if let pill = tagContainer, let lbl = tagLabel {
            let pillX = titleLabel.frame.maxX + 9
            let maxPillW = max(0, w - 16 - pillX)
            let lh = lbl.fittedHeight
            let pillH = lh + 2
            let pillW = min(maxPillW, lbl.fittedWidth + 16)
            pill.frame = NSRect(x: pillX, y: y + floor((headerH - pillH) / 2), width: pillW, height: pillH)
            pill.layer?.cornerRadius = pillH / 2
            lbl.frame = NSRect(x: 8, y: 1, width: max(0, pillW - 16), height: lh)
        }
        y += headerH + 12

        // 2. 邮件预览或命令原文块
        if let email = emailPreview {
            let eh = email.measureHeight(width: innerW)
            email.frame = NSRect(x: 16, y: y, width: innerW, height: eh)
            y += eh
        } else if let box = commandContainer, let bar = commandAccentBar, let cmd = commandTextView {
            let cmdW = max(40, innerW - 24 - 3 - 10)
            let cmdH = cmd.measureHeight(width: cmdW)
            let boxH = cmdH + 20
            box.frame = NSRect(x: 16, y: y, width: innerW, height: boxH)
            bar.frame = NSRect(x: 12, y: 10, width: 3, height: 16)
            cmd.frame = NSRect(x: 12 + 3 + 10, y: 10, width: cmdW, height: cmdH)
            y += boxH
        }

        // 3. 说明行
        if let detail = detailLabel {
            y += 12
            let dh = DetailTextFactory.measure(detail, width: innerW)
            detail.frame = NSRect(x: 16, y: y, width: innerW, height: dh)
            y += dh
        }

        // 4. 页脚
        y += 12
        let allowS = allowButton.intrinsicContentSize
        let denyS = denyButton.intrinsicContentSize
        allowButton.frame = NSRect(x: w - 16 - allowS.width, y: y, width: allowS.width, height: 32)
        denyButton.frame = NSRect(x: allowButton.frame.minX - 10 - denyS.width, y: y, width: denyS.width, height: 32)

        let leftMaxX = denyButton.frame.minX - 8
        let kbdW = kbdLabel.fittedWidth
        let kbdH = kbdLabel.fittedHeight
        if let cwd = cwdLabel {
            let cwdH = cwd.fittedHeight
            let maxCwdW = max(0, leftMaxX - 16 - kbdW - 10)
            let cwdW = min(cwd.fittedWidth, maxCwdW)
            cwd.frame = NSRect(x: 16, y: y + floor((32 - cwdH) / 2), width: cwdW, height: cwdH)
            let kx = cwd.frame.maxX + (cwdW > 0 ? 10 : 0)
            kbdLabel.frame = NSRect(x: kx, y: y + floor((32 - kbdH) / 2),
                                    width: max(0, leftMaxX - kx), height: kbdH)
        } else {
            kbdLabel.frame = NSRect(x: 16, y: y + floor((32 - kbdH) / 2),
                                    width: max(0, leftMaxX - 16), height: kbdH)
        }
    }
}

/// 审批卡里的一封信:收件人、抄送、主题一行一项,下面是完整正文(高了在框里滚)。
@MainActor
final class ApprovalEmailPreviewNSView: FlippedNSView {
    private static let maxBodyHeight: CGFloat = 240

    private let mail: EmailDraft
    private var fieldRows: [(label: NSTextField, value: NSTextField)] = []
    private let hairline = NSView()
    private let scrollView = NSScrollView()
    private let bodyTextView = NSTextView()
    private var cachedBodyWidth: CGFloat = 0
    private var bodyContentHeight: CGFloat = 0

    init(mail: EmailDraft) {
        self.mail = mail
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        addField("收件人", mail.to.isEmpty ? "（未填）" : mail.to.joined(separator: ", "))
        if !mail.cc.isEmpty { addField("抄送", mail.cc.joined(separator: ", ")) }
        if !mail.bcc.isEmpty { addField("密送", mail.bcc.joined(separator: ", ")) }
        addField("主题", mail.subject.isEmpty ? "（无主题）" : mail.subject, strong: true)
        if mail.attachments > 0 { addField("附件", "\(mail.attachments) 个") }

        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        addSubview(hairline)

        let bodyText = mail.body.isEmpty ? "（正文为空）" : mail.body
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: mail.body.isEmpty ? PixelCardNSInk.deskSecondary : PixelCardNSInk.deskPrimary,
            .paragraphStyle: para,
        ]
        _ = bodyTextView.layoutManager
        bodyTextView.isEditable = false
        bodyTextView.isSelectable = true
        bodyTextView.drawsBackground = false
        bodyTextView.textContainerInset = NSSize(width: 0, height: 10)
        bodyTextView.textContainer?.lineFragmentPadding = 0
        bodyTextView.textContainer?.widthTracksTextView = false
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.isVerticallyResizable = true
        bodyTextView.minSize = .zero
        bodyTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        bodyTextView.textStorage?.setAttributedString(NSAttributedString(string: bodyText, attributes: attrs))

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = bodyTextView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func addField(_ label: String, _ value: String, strong: Bool = false) {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = .systemFont(ofSize: 12)
        lbl.textColor = PixelCardNSInk.deskSecondary
        lbl.configureSingleLine()

        let val = DetailTextFactory.label(
            value,
            font: .systemFont(ofSize: 13, weight: strong ? .semibold : .regular),
            color: PixelCardNSInk.deskPrimary,
            selectable: true,
            maxLines: 2
        )
        addSubview(lbl)
        addSubview(val)
        fieldRows.append((lbl, val))
    }

    private func measureBody(innerWidth: CGFloat) -> CGFloat {
        let w = max(20, innerWidth)
        if abs(w - cachedBodyWidth) > 0.5 || bodyContentHeight == 0 {
            cachedBodyWidth = w
            if let tc = bodyTextView.textContainer, let lm = bodyTextView.layoutManager {
                tc.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                bodyContentHeight = ceil(lm.usedRect(for: tc).height) + 20
            } else {
                bodyContentHeight = 36
            }
        }
        return bodyContentHeight
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let innerW = max(60, width - 24)
        let valW = max(20, innerW - 50)
        var y: CGFloat = 10
        for (i, row) in fieldRows.enumerated() {
            if i > 0 { y += 5 }
            y += max(row.label.fittedHeight, DetailTextFactory.measure(row.value, width: valW))
        }
        y += 10 + 1
        let visibleBody = min(measureBody(innerWidth: innerW), Self.maxBodyHeight)
        return ceil(y + visibleBody)
    }

    override func layout() {
        super.layout()
        let innerW = max(60, bounds.width - 24)
        let valW = max(20, innerW - 50)
        var y: CGFloat = 10
        for (i, row) in fieldRows.enumerated() {
            if i > 0 { y += 5 }
            let lh = row.label.fittedHeight
            let vh = DetailTextFactory.measure(row.value, width: valW)
            let rowH = max(lh, vh)
            row.label.frame = NSRect(x: 12, y: y + 1, width: 40, height: lh)
            row.value.frame = NSRect(x: 12 + 50, y: y, width: valW, height: vh)
            y += rowH
        }
        y += 10
        hairline.frame = NSRect(x: 12, y: y, width: innerW, height: 1)
        y += 1

        let fullBodyH = measureBody(innerWidth: innerW)
        let visibleBodyH = min(fullBodyH, Self.maxBodyHeight)
        scrollView.hasVerticalScroller = fullBodyH > Self.maxBodyHeight + 0.5
        scrollView.frame = NSRect(x: 12, y: y, width: innerW, height: visibleBodyH)
        bodyTextView.frame = NSRect(x: 0, y: 0, width: innerW, height: max(visibleBodyH, fullBodyH))
    }
}

// MARK: - 纯 AppKit 主窗口会话页(零 NSHostingView)

@MainActor
private final class EmptyHeroHaloNSView: FlippedNSView {
    private var glowAccent: CGColor = NSColor.clear.cgColor
    private var glowSecondary: CGColor = NSColor.clear.cgColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme() {
        let store = ThemeStore.shared
        guard let spec = store.active.slot(.chatEmptyHero),
              store.isOrnamentActive(for: spec.requiredLevel) else {
            isHidden = true
            return
        }
        let scale = store.ornamentLevel == .subtle ? 0.72 : 1.0
        let opacity = min(0.45, max(0, spec.opacity ?? 0.24)) * scale
        glowAccent = store.active.tokens.accent.withAlpha(opacity).cgColor
        glowSecondary = store.active.tokens.accentSecondary.withAlpha(opacity * 0.45).cgColor
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden, let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 1, bounds.height > 1 else { return }
        let colors = [glowAccent, glowSecondary, NSColor.clear.cgColor] as CFArray
        guard let grad = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 0.52, 1]
        ) else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        ctx.drawRadialGradient(
            grad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: min(bounds.width, bounds.height) * 0.5,
            options: []
        )
    }
}

@MainActor
private final class ComposerGlowNSView: FlippedNSView {
    static let spread: CGFloat = 16
    private var glowColor: CGColor = NSColor.clear.cgColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme(active: Bool) {
        guard active else {
            isHidden = true
            return
        }
        let store = ThemeStore.shared
        let scale = store.ornamentLevel == .subtle ? 0.68 : 1.0
        glowColor = store.active.tokens.composerGlow.withAlpha(store.active.tokens.composerGlow.a * scale).cgColor
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let inner = bounds.insetBy(dx: Self.spread, dy: Self.spread)
        guard inner.width > 2, inner.height > 2 else { return }
        let path = CGPath(roundedRect: inner, cornerWidth: 20, cornerHeight: 20, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 14, color: glowColor)
        ctx.addPath(path)
        ctx.setFillColor(glowColor)
        ctx.fillPath()
        ctx.restoreGState()
    }
}

@MainActor
private final class HeroSpriteButtonNSView: FlippedNSView {
    let logoView: PixelLogoNSView
    var isInteractive: Bool {
        didSet {
            guard isInteractive != oldValue else { return }
            if !isInteractive { hovering = false; pressed = false; cancelTooltip() }
            updateAppearance()
            window?.invalidateCursorRects(for: self)
        }
    }
    var isIncognito = false {
        didSet {
            guard isIncognito != oldValue else { return }
            logoView.incognito = isIncognito
            updateAppearance()
            if hovering { WaiTooltip.shared.updateText(token: tooltipToken, text: tooltipText) }
            needsLayout = true
        }
    }
    var onToggle: (() -> Void)?

    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    private var tooltipText: String {
        isIncognito ? "点击切回普通会话" : "点击小精灵切换无痕模式"
    }

    init(logoView: PixelLogoNSView, isInteractive: Bool) {
        self.logoView = logoView
        self.isInteractive = isInteractive
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.addSublayer(dashedBorder)
        addSubview(logoView)
        setAccessibilityRole(.button)
        setAccessibilityLabel("切换无痕模式")
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        DispatchQueue.main.async { WaiTooltip.shared.cancel(token: token) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isInteractive }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelTooltip() }
    }

    override func resetCursorRects() {
        if isInteractive {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateAppearance()
        WaiTooltip.shared.schedule(token: tooltipToken, text: tooltipText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering || pressed else { return }
        hovering = false
        pressed = false
        cancelTooltip()
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return }
        pressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        cancelTooltip()
        updateAppearance()
        if inside {
            triggerToggle()
        }
    }

    func triggerToggle() {
        guard isInteractive else { return }
        animatePopIfAllowed()
        onToggle?()
    }

    private func cancelTooltip() {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    private func animatePopIfAllowed() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else { return }
        let anim = CAKeyframeAnimation(keyPath: "transform.scale")
        anim.values = [0.90, 1.08, 1.0]
        anim.keyTimes = [0, 0.55, 1]
        anim.duration = 0.28
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(anim, forKey: "incognitoPop")
    }

    private func updateAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isIncognito {
            let fillAlpha: CGFloat = pressed ? 0.14 : (hovering ? 0.11 : 0.065)
            layer?.backgroundColor = IncognitoInk.silver.withAlphaComponent(fillAlpha).cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
            DashedBorderHelper.sync(
                dashedBorder, in: bounds, cornerRadius: 16,
                color: IncognitoInk.silver.withAlphaComponent(hovering ? 0.52 : 0.36),
                visible: true
            )
        } else if isInteractive && (hovering || pressed) {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(pressed ? 0.08 : 0.045).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 16, color: .clear, visible: false)
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
            DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 16, color: .clear, visible: false)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let logoSize = isIncognito ? NSSize(width: 32, height: 40) : NSSize(width: 28, height: 28)
        logoView.frame = NSRect(
            x: floor((bounds.width - logoSize.width) / 2),
            y: floor((bounds.height - logoSize.height) / 2),
            width: logoSize.width,
            height: logoSize.height
        )
        if isIncognito {
            DashedBorderHelper.sync(
                dashedBorder, in: bounds, cornerRadius: 16,
                color: IncognitoInk.silver.withAlphaComponent(hovering ? 0.52 : 0.36),
                visible: true
            )
        }
    }
}

@MainActor
private final class IncognitoHeroHintPillNSView: FlippedNSView {
    private let badge = IncognitoHatBadgeNSView(size: 11)
    private let label = NSTextField(labelWithString: "已开启无痕 · 再次点击精灵切回普通模式")
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [3, 2.5], lineWidth: 1)
    private var hovering = false
    private var tracking: NSTrackingArea?
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.addSublayer(dashedBorder)

        label.font = .systemFont(ofSize: 11, weight: .regular)
        label.textColor = IncognitoInk.silver.withAlphaComponent(0.76)
        label.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(badge)
        addSubview(label)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    var preferredSize: NSSize {
        let lw = ceil(label.fittedWidth)
        let lh = ceil(label.fittedHeight)
        return NSSize(width: 10 + 11 + 6 + lw + 7, height: max(24, lh + 8))
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = IncognitoInk.silver.withAlphaComponent(hovering ? 0.12 : 0.06).cgColor
        DashedBorderHelper.sync(
            dashedBorder, in: bounds, cornerRadius: bounds.height * 0.5,
            color: IncognitoInk.silver.withAlphaComponent(hovering ? 0.44 : 0.26),
            visible: true
        )
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true
        applyAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        layer?.cornerRadius = h * 0.5
        applyAppearance()
        badge.frame = NSRect(x: 10, y: floor((h - 11) / 2), width: 11, height: 11)
        let lh = ceil(label.fittedHeight)
        let tx: CGFloat = 10 + 11 + 6
        label.frame = NSRect(x: tx, y: floor((h - lh) / 2), width: max(1, bounds.width - tx - 10), height: lh)
    }
}

@MainActor
private final class ComposerCardNSView: FlippedNSView {
    var onBackgroundClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onBackgroundClick?()
    }
}

@MainActor
final class DesktopSessionPaneNSView: FlippedNSView {
    private let surface: SurfaceState
    private let chat: ChatSession
    private let rightPanel: RightPanelModel
    private let stepPresenter: (AgentStep) -> Void
    private let openInIsland: (ChatSession) -> Void
    private let tabMentions: TabMentionPicker

    private let headerView: DesktopSessionHeaderNSView
    private let headerHairline = FlippedNSView()
    private let headerHairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let headerDashedHairline = DashedHairlineNSView(color: IncognitoInk.headerDash)
    private let headerGarlandView = ThemeSlotNSView(slotID: .chatHeaderGarland)
    private let backdropPatternView = ThemeSlotNSView(slotID: .chatBackdropPattern)
    private let incognitoBackdrop = IncognitoBackdropNSView()
    private let snowfallView = ThemeSnowfallNSView(slotID: .chatSideMargins)

    // 空态视图
    private let emptyContainer = FlippedNSView()
    private let emptyHeroHaloView = EmptyHeroHaloNSView()
    private let emptyLogo = PixelLogoNSView(state: .idle, size: 28)
    private let heroSpriteButton: HeroSpriteButtonNSView
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptySubtitle = NSTextField(labelWithString: "有问题，尽管问")
    private let emptyIncognitoHint = IncognitoHeroHintPillNSView()

    // 会话滚动区与定位栅栏
    private let transcriptView = TranscriptContainerNSView()
    private let fenceRail = UserFenceRailNSView(style: .desktop)
    private let fenceGeometry = FenceGeometryStore()
    private let pager = EarlierHistoryPager()
    private let actionBridge = TranscriptActionBridge()

    // 底部输入区(待答交互卡 + 任务卡 + 输入圆角卡 + @ 候选浮层)
    private var pendingCardView: (NSView & SessionPendingCardView)?
    private var pendingCardKey: String?
    private let subagentDock = SubagentDockNSView()
    private let backgroundDock = BackgroundCommandDockNSView()
    private let composerGlowView = ComposerGlowNSView()
    private let composerCard = ComposerCardNSView()
    private let composerDashedBorder = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)
    private let composerBar: ComposerBarNSView
    private let snowLedgeView = ThemeSnowLedgeNSView(slotID: .chatSideMargins)
    private let composerCharmView = ThemeSlotNSView(slotID: .composerCornerCharm)
    private let mentionPanel = TabMentionPanelNSView()
    private let slashPanel = DesktopSlashPanelNSView()

    // 壳层动画参数(由 DesktopWindowContentView.applyLayout 直推,不经 SwiftUI)
    private var shellSidebarProgress: CGFloat = 0
    private var shellSidebarSettled = false
    private var shellSidebarFullScreen = false
    private var shellRightCenterShift: CGFloat = 0
    private var shellRightTrailingBleed: CGFloat = 0

    private struct TranscriptSyncKey: Equatable {
        let transcriptRevision: UInt64
        let count: Int
        let firstID: UUID?
        let lastID: UUID?
        let windowAnchorID: UUID?
        let paneWidth: CGFloat?
        let routerCwd: String?
    }

    private struct FenceSyncKey: Equatable {
        let transcriptRevision: UInt64
        let count: Int
        let firstID: UUID?
        let lastID: UUID?
        let windowAnchorID: UUID?
    }

    private var pinnedToBottom = true
    private let jumpToBottomChip = FlippedNSView()
    private lazy var jumpToBottomButton = WaiIconButton(
        symbol: "arrow.down", help: "回到底部", pointSize: 13, weight: .semibold, side: 32
    ) { [weak self] in
        self?.transcriptView.jumpToBottom()
        self?.setJumpToBottomVisible(false)
    }
    private var jumpToBottomVisible = false
    private var scrollPending = false
    private var didInitialScroll = false
    private var lastRoundedPaneWidth: CGFloat = 0
    private var lastRoundedPaneHeight: CGFloat = 0
    private var refreshScheduled = false
    private var transcriptRevision: UInt64 = 0
    private var lastRouterCwd: String?
    private var cachedLinkRouter: TranscriptLinkRouter?
    private var lastIsEmpty: Bool?
    private var lastMemoryEnabled: Bool?
    private var lastEmptyDotState: SessionDotState?
    private var lastEmptyTitle: String?
    private var lastTranscriptSyncKey: TranscriptSyncKey?
    private var lastFenceSyncKey: FenceSyncKey?
    private var composerHeightGen: UInt64 = 0
    private var cachedComposerWidth: CGFloat = -1
    private var cachedComposerGen: UInt64 = .max
    private var cachedComposerHeight: CGFloat = 0
    private var pendingCardHeightGen: UInt64 = 0
    private var cachedPendingCardWidth: CGFloat = -1
    private var cachedPendingCardGen: UInt64 = .max
    private var cachedPendingCardHeight: CGFloat = 0
    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []

    init(surface: SurfaceState, chat: ChatSession, rightPanel: RightPanelModel,
         spaces: SpacesModel? = nil,
         stepPresenter: @escaping (AgentStep) -> Void,
         openInIsland: @escaping (ChatSession) -> Void) {
        self.surface = surface
        self.chat = chat
        self.rightPanel = rightPanel
        self.stepPresenter = stepPresenter
        self.openInIsland = openInIsland

        let picker = TabMentionPicker(panel: rightPanel, spaces: spaces)
        picker.attach = { [weak surface] shot in surface?.attach(urls: [shot]) }
        self.tabMentions = picker

        self.headerView = DesktopSessionHeaderNSView(surface: surface, chat: chat,
                                                     rightPanel: rightPanel,
                                                     openInIsland: openInIsland)
        let initialCwd = DesktopSessionPane.workingDirectory(of: chat, cluster: surface.center.botCluster)
        let router = Self.makeLinkRouter(cwd: initialCwd, rightPanel: rightPanel)
        self.lastRouterCwd = initialCwd
        self.cachedLinkRouter = router
        self.composerBar = ComposerBarNSView(vm: surface, chat: chat, slashPalette: true,
                                             tabMentions: picker, linkRouter: router)
        self.heroSpriteButton = HeroSpriteButtonNSView(logoView: emptyLogo, isInteractive: chat.role == .side)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false

        headerHairline.wantsLayer = true
        headerHairline.layer?.backgroundColor = DeskNSInk.hairline.cgColor
        headerDashedHairline.isHidden = true
        incognitoBackdrop.isHidden = true

        heroSpriteButton.onToggle = { [weak surface, weak chat] in
            guard let chat else { return }
            surface?.toggleNewSideChatPrivacy(on: chat)
        }
        emptyIncognitoHint.onClick = { [weak surface, weak chat] in
            guard let chat else { return }
            surface?.toggleNewSideChatPrivacy(on: chat)
        }
        emptyIncognitoHint.isHidden = true

        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyTitle.textColor = NSColor.white.withAlphaComponent(0.92)
        emptyTitle.alignment = .center
        emptyTitle.configureSingleLine(truncation: .byTruncatingTail)

        emptySubtitle.font = .systemFont(ofSize: 12.5)
        emptySubtitle.textColor = NSColor.white.withAlphaComponent(0.58)
        emptySubtitle.alignment = .center
        emptySubtitle.configureSingleLine(truncation: .byClipping)

        emptyContainer.addSubview(emptyHeroHaloView)
        emptyContainer.addSubview(heroSpriteButton)
        emptyContainer.addSubview(emptyTitle)
        emptyContainer.addSubview(emptySubtitle)
        emptyContainer.addSubview(emptyIncognitoHint)

        composerCard.wantsLayer = true
        composerCard.clipsToBounds = true
        composerCard.layer?.cornerRadius = 20
        composerCard.layer?.cornerCurve = .continuous
        composerCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        composerCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        composerCard.layer?.borderWidth = 1
        composerCard.layer?.addSublayer(composerDashedBorder)
        composerCard.onBackgroundClick = { [weak composerBar] in composerBar?.focusInput() }
        composerCard.addSubview(composerBar)

        actionBridge.turnRetry = { [weak center = surface.center] id in
            center?.retryFailedTurn(id)
        }
        actionBridge.desktopStepPresenter = stepPresenter

        transcriptView.onPinnedChange = { [weak self] pinned in
            self?.pinnedToBottom = pinned
        }
        transcriptView.onScrollMotion = { [weak self] delta, distance in
            self?.handleScrollMotion(delta: delta, distanceToBottom: distance)
        }
        jumpToBottomChip.wantsLayer = true
        jumpToBottomChip.layer?.cornerRadius = 16
        jumpToBottomChip.layer?.backgroundColor = DeskNSInk.sidebar.cgColor
        jumpToBottomChip.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        jumpToBottomChip.layer?.borderWidth = 1
        jumpToBottomChip.isHidden = true
        jumpToBottomChip.alphaValue = 0
        jumpToBottomButton.cornerRadius = 16
        jumpToBottomChip.addSubview(jumpToBottomButton)
        subagentDock.onHeightChanged = { [weak self] in
            self?.needsLayout = true
        }
        backgroundDock.onOpen = { [weak self] id in self?.rightPanel.openBackgroundTasks(focus: id) }
        backgroundDock.onHeightChanged = { [weak self] in
            self?.needsLayout = true
        }
        composerBar.onHeightChanged = { [weak self] in
            self?.composerHeightGen &+= 1
            self?.needsLayout = true
        }
        mentionPanel.onLayoutChanged = { [weak self] in
            self?.needsLayout = true
        }
        mentionPanel.bind(picker: picker)
        slashPanel.onLayoutChanged = { [weak self] in
            self?.needsLayout = true
        }
        slashPanel.bind(surface: surface, mentionPicker: picker)
        subagentDock.configure(vm: surface, chat: chat)
        backgroundDock.configure(vm: surface, chat: chat)

        snowfallView.onParticleNearLedge = { [weak self] x, y in
            guard let self else { return false }
            let pt = self.snowLedgeView.convert(NSPoint(x: x, y: y), from: self.snowfallView)
            return self.snowLedgeView.acceptParticle(atX: pt.x, y: pt.y)
        }

        // 微点底纹与飘雪置底、雪檐与挂件低于待答卡与候选浮层，保证阅读与高风险审批不受遮挡
        addSubview(backdropPatternView)
        addSubview(incognitoBackdrop)
        addSubview(snowfallView)
        addSubview(emptyContainer)
        addSubview(transcriptView)
        addSubview(fenceRail)
        addSubview(headerView)
        addSubview(headerHairline)
        addSubview(headerHairlineTheme)
        addSubview(headerDashedHairline)
        addSubview(headerGarlandView)
        addSubview(subagentDock)
        addSubview(backgroundDock)
        addSubview(jumpToBottomChip)
        addSubview(composerGlowView)
        addSubview(composerCard)
        addSubview(snowLedgeView)
        addSubview(composerCharmView)
        addSubview(mentionPanel)
        addSubview(slashPanel)

        observeModels()
        applyTheme()
        syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func tearDown() {
        if surface.slashOpen { surface.slashClose() }
        transcriptView.teardown()
        cancellables.removeAll()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    func applyShellMotion(_ motion: DesktopShellMotionState) {
        let changed = shellSidebarProgress != motion.sidebar.progress
            || shellSidebarSettled != motion.sidebar.settled
            || shellSidebarFullScreen != motion.sidebar.fullScreen
            || shellRightCenterShift != motion.rightPanel.centerShift
            || shellRightTrailingBleed != motion.rightPanel.trailingBleed
        guard changed else { return }
        shellSidebarProgress = motion.sidebar.progress
        shellSidebarSettled = motion.sidebar.settled
        shellSidebarFullScreen = motion.sidebar.fullScreen
        shellRightCenterShift = motion.rightPanel.centerShift
        shellRightTrailingBleed = motion.rightPanel.trailingBleed
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !didInitialScroll else { return }
        didInitialScroll = true
        pinnedToBottom = true
        chat.transcript.noteViewport(atBottom: true)
        DispatchQueue.main.async { [weak self] in
            self?.transcriptView.scrollToBottom()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "i",
           rightPanel.isCollapsed {
            rightPanel.isCollapsed = false
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Observations

    private func observeModels() {
        chat.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        chat.transcript.objectWillChange
            .sink { [weak self] _ in
                self?.transcriptRevision &+= 1
                self?.scheduleRefresh()
            }
            .store(in: &cancellables)
        chat.transcript.streaming.$revision
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.handleStreamingTick() }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        notificationTokens = [
            center.addObserver(forName: .islandTranscriptScrollToTop, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.transcriptView.scrollToTop() }
            },
            center.addObserver(forName: .islandTranscriptRevealMessage, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let id = note.object as? UUID,
                          self.chat.transcript.window.messages.contains(where: { $0.id == id }) else { return }
                    self.pinnedToBottom = false
                    self.chat.transcript.noteViewport(atBottom: false)
                    self.transcriptView.scrollToMessage(id, anchor: .center)
                }
            },
            center.addObserver(forName: .islandTranscriptNeedsRebuild, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.transcriptView.rebuildAll() }
            },
            center.addObserver(forName: .waiThemeDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyTheme() }
            },
        ]
    }

    private func applyTheme() {
        applySurfaceChrome()
    }

    private func applySurfaceChrome() {
        let store = ThemeStore.shared
        let theme = store.active
        let subtleActive = store.isOrnamentActive(for: .subtle)
        let isIncognito = !chat.memoryEnabled

        incognitoBackdrop.isHidden = !isIncognito
        backdropPatternView.alphaValue = isIncognito ? 0 : 1

        heroSpriteButton.isIncognito = isIncognito
        emptyIncognitoHint.isHidden = !(isIncognito && chat.role == .side)

        let greeting: String
        if isIncognito {
            greeting = "对话内容不作为记忆、画像或知识库素材"
            emptySubtitle.textColor = IncognitoInk.silver.withAlphaComponent(0.68)
            emptyHeroHaloView.alphaValue = 0
        } else {
            greeting = (subtleActive ? theme.copy.emptyHeroGreeting : nil)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "有问题，尽管问"
            emptySubtitle.textColor = NSColor.white.withAlphaComponent(0.58)
            emptyHeroHaloView.alphaValue = 1
            emptyHeroHaloView.applyTheme()
        }
        if emptySubtitle.stringValue != greeting {
            emptySubtitle.stringValue = greeting
            needsLayout = true
        }

        if isIncognito {
            headerDashedHairline.isHidden = false
            headerHairline.isHidden = true
            headerHairlineTheme.alphaValue = 0
        } else {
            headerDashedHairline.isHidden = true
            headerHairlineTheme.alphaValue = 1
            headerHairlineTheme.applyTheme()
            headerHairline.isHidden = !headerHairlineTheme.isHidden
        }

        let shellSpec = theme.slot(.composerShell)
        let shellActive = !isIncognito && (shellSpec.map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isIncognito {
            composerCard.layer?.backgroundColor = IncognitoInk.composerFill.cgColor
            composerCard.layer?.borderWidth = 0
            composerCard.layer?.borderColor = nil
        } else if shellActive {
            composerCard.layer?.backgroundColor = theme.tokens.composerFill.cgColor
            composerCard.layer?.borderWidth = 1
            composerCard.layer?.borderColor = theme.tokens.composerBorder.cgColor
        } else {
            composerCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            composerCard.layer?.borderWidth = 1
            composerCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        }
        CATransaction.commit()
        DashedBorderHelper.sync(
            composerDashedBorder, in: composerCard.bounds, cornerRadius: 20,
            color: IncognitoInk.composerBorder, visible: isIncognito
        )
        composerGlowView.applyTheme(active: shellActive)
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.syncAll()
        }
    }

    private func handleStreamingTick() {
        guard pinnedToBottom, !scrollPending, !chat.transcript.messages.isEmpty else { return }
        scrollPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.scrollPending = false
            if self.pinnedToBottom, !SelectableMarkdownTextView.isAnySelectionDragActive {
                self.transcriptView.scrollToBottom()
            }
        }
    }

    // MARK: - Sync

    private static func makeLinkRouter(cwd: String?, rightPanel: RightPanelModel) -> TranscriptLinkRouter {
        let bases = TranscriptLinkRouter.baseDirectories(
            cwd: cwd, home: FileManager.default.homeDirectoryForCurrentUser)
        return TranscriptLinkRouter(baseDirectories: bases, panel: rightPanel)
    }

    private func syncAll() {
        let cwd = DesktopSessionPane.workingDirectory(of: chat, cluster: surface.center.botCluster)
        let router: TranscriptLinkRouter
        if let cached = cachedLinkRouter, cwd == lastRouterCwd {
            router = cached
        } else {
            router = Self.makeLinkRouter(cwd: cwd, rightPanel: rightPanel)
            lastRouterCwd = cwd
            cachedLinkRouter = router
            composerBar.setLinkRouter(router)
        }

        let messages = chat.transcript.messages
        let isEmpty = messages.isEmpty
        var layoutDirty = lastIsEmpty != isEmpty
        lastIsEmpty = isEmpty
        if lastMemoryEnabled != chat.memoryEnabled {
            lastMemoryEnabled = chat.memoryEnabled
            applySurfaceChrome()
            layoutDirty = true
        }
        if emptyContainer.isHidden != !isEmpty { emptyContainer.isHidden = !isEmpty }
        if transcriptView.isHidden != isEmpty { transcriptView.isHidden = isEmpty }

        if isEmpty {
            let dotState = chat.dotState
            let title = chat.displayTitle
            if lastEmptyDotState != dotState {
                lastEmptyDotState = dotState
                emptyLogo.state = dotState
            }
            if lastEmptyTitle != title {
                lastEmptyTitle = title
                emptyTitle.stringValue = title
                layoutDirty = true
            }
            if !fenceRail.isHidden {
                fenceRail.isHidden = true
                layoutDirty = true
            }
            lastTranscriptSyncKey = nil
            lastFenceSyncKey = nil
        } else {
            if lastEmptyDotState != .idle {
                lastEmptyDotState = .idle
                emptyLogo.state = .idle
            }
            let paneW: CGFloat? = lastRoundedPaneWidth > 0 ? lastRoundedPaneWidth : nil
            let firstID = messages.first?.id
            let lastID = messages.last?.id
            let anchorID = chat.transcript.windowAnchorID
            let syncKey = TranscriptSyncKey(
                transcriptRevision: transcriptRevision,
                count: messages.count,
                firstID: firstID,
                lastID: lastID,
                windowAnchorID: anchorID,
                paneWidth: paneW,
                routerCwd: cwd
            )
            if syncKey != lastTranscriptSyncKey {
                lastTranscriptSyncKey = syncKey
                let env = TranscriptRowEnvSnapshot(
                    linkRouter: router,
                    typography: .desktop,
                    liveStepsExpanded: true,
                    liveTurnSession: chat,
                    quoteReplyTarget: surface,
                    hasTurnRetry: true,
                    hasDesktopStepPresenter: true,
                    conversationPaneWidth: paneW
                )
                transcriptView.configure(
                    transcript: chat.transcript,
                    bottomInset: 0,
                    fenceStyle: .desktop,
                    contentWidth: DesktopSessionPane.contentWidth,
                    fenceGeometry: fenceGeometry,
                    pager: pager,
                    actionBridge: actionBridge,
                    envSnapshot: env,
                    pinnedBinding: nil
                )
                layoutDirty = true
            }

            let fenceKey = FenceSyncKey(
                transcriptRevision: transcriptRevision,
                count: messages.count,
                firstID: firstID,
                lastID: lastID,
                windowAnchorID: anchorID
            )
            if fenceKey != lastFenceSyncKey {
                lastFenceSyncKey = fenceKey
                let fenceItems = UserFenceRail.items(from: chat.transcript.window.messages)
                let showFence = fenceItems.count >= 2
                if fenceRail.isHidden != !showFence {
                    fenceRail.isHidden = !showFence
                    layoutDirty = true
                }
                if showFence {
                    fenceRail.configure(items: fenceItems, state: fenceGeometry) { [weak self] id in
                        guard let self else { return }
                        self.pinnedToBottom = false
                        self.chat.transcript.noteViewport(atBottom: false)
                        self.transcriptView.scrollToMessage(id, anchor: .top)
                    }
                    layoutDirty = true
                }
            }
        }

        if syncPendingCard() {
            layoutDirty = true
        }
        if layoutDirty {
            needsLayout = true
        }
    }

    /// 纯 AppKit 按需挂载待答问答/凭证/审批卡（无 NSHostingView），无卡即卸载。
    @discardableResult
    private func syncPendingCard() -> Bool {
        let paneH = lastRoundedPaneHeight > 0 ? lastRoundedPaneHeight : 800
        let maxQ = max(140, paneH * 0.62 - 104)

        let nextKey: String?
        if let ask = chat.pendingUserInput, ask.credential != nil {
            nextKey = "cred:\(ask.id.uuidString)"
        } else if let ask = chat.pendingUserInput {
            nextKey = "ask:\(ask.id.uuidString)"
        } else if let approval = chat.pendingApproval {
            nextKey = "approval:\(approval.id)"
        } else {
            nextKey = nil
        }

        guard let nextKey else {
            if let card = pendingCardView {
                card.removeFromSuperview()
                pendingCardView = nil
                pendingCardKey = nil
                pendingCardHeightGen &+= 1
                return true
            }
            return false
        }

        if pendingCardKey == nextKey, let card = pendingCardView {
            if let askCard = card as? DesktopAskCardNSView, abs(askCard.maxQuestionsHeight - maxQ) > 0.5 {
                askCard.maxQuestionsHeight = maxQ
                pendingCardHeightGen &+= 1
                return true
            }
            return false
        }

        pendingCardView?.removeFromSuperview()
        let newCard: NSView & SessionPendingCardView
        if let ask = chat.pendingUserInput, let credential = ask.credential {
            newCard = CredentialCardNSView(prompt: credential, style: .desktop) { [weak surface] ans in
                surface?.resolveUserInput(ans)
            }
        } else if let ask = chat.pendingUserInput {
            newCard = DesktopAskCardNSView(request: ask, maxQuestionsHeight: maxQ) { [weak surface] ans in
                surface?.resolveUserInput(ans)
            }
        } else if let approval = chat.pendingApproval {
            newCard = DesktopApprovalCardNSView(
                request: approval,
                onDeny: { [weak surface] in surface?.resolveApproval(approve: false) },
                onAllow: { [weak surface] in surface?.resolveApproval(approve: true) }
            )
        } else {
            return false
        }
        newCard.onHeightInvalidated = { [weak self] in
            self?.pendingCardHeightGen &+= 1
            self?.needsLayout = true
        }
        addSubview(newCard, positioned: .below, relativeTo: mentionPanel)
        pendingCardView = newCard
        pendingCardKey = nextKey
        pendingCardHeightGen &+= 1
        return true
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let roundedW = (w / 10).rounded() * 10
        let roundedH = (h / 40).rounded() * 40
        var resyncNeeded = false
        if roundedW != lastRoundedPaneWidth {
            lastRoundedPaneWidth = roundedW
            resyncNeeded = true
        }
        if roundedH != lastRoundedPaneHeight {
            lastRoundedPaneHeight = roundedH
            if pendingCardView != nil { syncPendingCard() }
        }
        if resyncNeeded, !chat.transcript.messages.isEmpty {
            syncAll()
        }

        let sidebarH = SidebarMotion.horizontal(shellSidebarProgress)
        let leftBleed: CGFloat = shellSidebarSettled ? 0 : -DesktopSidebar.width * sidebarH
        let rightBleed: CGFloat = shellRightTrailingBleed
        let fillW = max(1, w - leftBleed - rightBleed)
        let headerLeading = 24 + (SidebarMotion.clearance(fullScreen: shellSidebarFullScreen) - 24) * sidebarH
        let centerShift = (shellSidebarSettled ? 0 : -(DesktopSidebar.width / 2) * sidebarH) + shellRightCenterShift

        // 1. 顶栏与 1px 底线(与右侧面板 y = 52 像素对齐)；飘雪底画布与顶栏共用 y = 0 原点无缝接光
        headerView.leadingInset = headerLeading
        headerView.frame = NSRect(x: leftBleed, y: 0, width: fillW, height: 52)
        let hairlineFrame = NSRect(x: leftBleed, y: 52, width: fillW, height: 1)
        headerHairline.frame = hairlineFrame
        if headerHairlineTheme.frame != hairlineFrame {
            headerHairlineTheme.frame = hairlineFrame
            headerHairlineTheme.needsDisplay = true
        }
        if headerDashedHairline.frame != hairlineFrame {
            headerDashedHairline.frame = hairlineFrame
            headerDashedHairline.needsDisplay = true
        }
        headerGarlandView.frame = NSRect(x: leftBleed, y: 53, width: fillW, height: 20)
        let backdropFrame = NSRect(x: leftBleed, y: 53, width: fillW, height: max(0, h - 53))
        if backdropPatternView.frame != backdropFrame {
            backdropPatternView.frame = backdropFrame
            backdropPatternView.needsDisplay = true
        }
        if incognitoBackdrop.frame != backdropFrame {
            incognitoBackdrop.frame = backdropFrame
            incognitoBackdrop.needsDisplay = true
        }
        snowfallView.frame = NSRect(x: leftBleed, y: 0, width: fillW, height: h)

        // 2. 底部输入区(居中 maxWidth 700, 两侧至少留 ResponseArea.columnMargin)
        let colW = min(DesktopSessionPane.contentWidth, max(1, w - ResponseArea.columnMargin * 2))
        let colX = round((w - colW) / 2) + centerShift

        let composerInnerW = max(1, colW - 16 - 12)
        let composerBarH: CGFloat
        if abs(composerInnerW - cachedComposerWidth) <= 0.5, cachedComposerGen == composerHeightGen {
            composerBarH = cachedComposerHeight
        } else {
            let measured = composerBar.measureHeight(width: composerInnerW)
            cachedComposerWidth = composerInnerW
            cachedComposerGen = composerHeightGen
            cachedComposerHeight = measured
            composerBarH = measured
        }
        let composerCardH = 14 + composerBarH + 10
        let composerCardY = h - 20 - composerCardH

        composerCard.frame = NSRect(x: colX, y: composerCardY, width: colW, height: composerCardH)
        DashedBorderHelper.sync(
            composerDashedBorder, in: composerCard.bounds, cornerRadius: 20,
            color: IncognitoInk.composerBorder, visible: !chat.memoryEnabled
        )
        composerGlowView.frame = composerCard.frame.insetBy(dx: -ComposerGlowNSView.spread,
                                                            dy: -ComposerGlowNSView.spread)
        composerBar.frame = NSRect(x: 16, y: 14, width: composerInnerW, height: composerBarH)

        var topOfBottom = composerCardY

        let subagentH = subagentDock.preferredHeight
        if subagentH > 0 {
            subagentDock.frame = NSRect(x: colX + 14, y: topOfBottom - subagentH,
                                        width: max(1, colW - 28), height: subagentH)
            topOfBottom -= subagentH
        } else {
            subagentDock.frame = .zero
        }
        // 后台命令卡叠在子智能体卡上面,与岛的输入框一致
        let backgroundH = backgroundDock.preferredHeight
        if backgroundH > 0 {
            backgroundDock.frame = NSRect(x: colX + 14, y: topOfBottom - backgroundH,
                                          width: max(1, colW - 28), height: backgroundH)
            topOfBottom -= backgroundH
        } else {
            backgroundDock.frame = .zero
        }
        let dockH = subagentH + backgroundH
        let topDockFrame: CGRect? = backgroundH > 0
            ? backgroundDock.frame
            : (subagentH > 0 ? subagentDock.frame : nil)
        snowfallView.gutterWidth = max(0, (w - colW) / 2)
        let shelterMinX = composerCard.frame.minX - snowfallView.frame.minX
        let shelterMaxX = composerCard.frame.maxX - snowfallView.frame.minX
        if shelterMaxX > shelterMinX {
            snowfallView.shelterRange = shelterMinX...shelterMaxX
        }
        snowLedgeView.frame = bounds
        snowLedgeView.dockFrame = topDockFrame
        snowLedgeView.composerFrame = composerCard.frame
        composerCharmView.isDockVisible = topDockFrame != nil
        composerCharmView.frame = composerCard.frame

        if let card = pendingCardView {
            let rawH: CGFloat
            if abs(colW - cachedPendingCardWidth) <= 0.5, cachedPendingCardGen == pendingCardHeightGen {
                rawH = cachedPendingCardHeight
            } else {
                let measured = card.measureHeight(width: colW)
                cachedPendingCardWidth = colW
                cachedPendingCardGen = pendingCardHeightGen
                cachedPendingCardHeight = measured
                rawH = measured
            }
            let cardH = max(1, min(rawH, max(80, h - 53 - 20 - composerCardH - dockH - 20)))
            let cardY = topOfBottom - 10 - cardH
            card.frame = NSRect(x: colX, y: cardY, width: colW, height: cardH)
            topOfBottom = cardY
        }

        topOfBottom -= 4 // bottom top padding

        // 3. 中间会话区(空态或滚动区)
        let convTop: CGFloat = 53
        let convH = max(0, topOfBottom - convTop)

        if !emptyContainer.isHidden {
            emptyContainer.frame = NSRect(x: centerShift, y: convTop, width: w, height: convH)
            let isIncognito = !chat.memoryEnabled
            let th = ceil(emptyTitle.fittedHeight)
            let sh = ceil(emptySubtitle.fittedHeight)
            let hintSize = emptyIncognitoHint.isHidden ? .zero : emptyIncognitoHint.preferredSize
            let spriteBoxSide: CGFloat = isIncognito ? 64 : 46
            let gapAfterSprite: CGFloat = isIncognito ? 14 : 6
            let hintBlock: CGFloat = emptyIncognitoHint.isHidden ? 0 : (14 + hintSize.height)
            let totalH = spriteBoxSide + gapAfterSprite + th + 10 + sh + hintBlock
            let startY = floor((convH - totalH) / 2)

            heroSpriteButton.frame = NSRect(x: floor((w - spriteBoxSide) / 2), y: startY,
                                            width: spriteBoxSide, height: spriteBoxSide)
            emptyHeroHaloView.frame = NSRect(x: heroSpriteButton.frame.midX - 36,
                                             y: heroSpriteButton.frame.midY - 36,
                                             width: 72, height: 72)
            let titleY = startY + spriteBoxSide + gapAfterSprite
            emptyTitle.frame = NSRect(x: 24, y: titleY, width: max(1, w - 48), height: th)
            let subY = titleY + th + 10
            emptySubtitle.frame = NSRect(x: 24, y: subY, width: max(1, w - 48), height: sh)
            if !emptyIncognitoHint.isHidden {
                let hw = min(hintSize.width, max(60, w - 48))
                emptyIncognitoHint.frame = NSRect(x: floor((w - hw) / 2), y: subY + sh + 14,
                                                  width: hw, height: hintSize.height)
            }
        } else {
            let scrollY = convTop + 20
            let scrollH = max(0, convH - 28)
            transcriptView.frame = NSRect(x: centerShift, y: scrollY, width: w, height: scrollH)
            jumpToBottomChip.frame = NSRect(x: colX + floor((colW - 32) / 2), y: topOfBottom - 12 - 32,
                                            width: 32, height: 32)
            jumpToBottomButton.frame = jumpToBottomChip.bounds
            if !fenceRail.isHidden {
                fenceRail.frame = NSRect(x: 14 + leftBleed, y: scrollY, width: fenceRail.railWidth, height: scrollH)
            }
        }

        // 4. 「@」与「/」候选浮层（紧贴输入卡左上沿上方 8pt，宽度不超过当前输入卡宽度）
        let maxPanelH = max(80, composerCardY - convTop - 16)
        if !mentionPanel.isHidden {
            let ps = mentionPanel.preferredSize
            let panelW = min(ps.width, colW)
            let panelH = min(ps.height, maxPanelH)
            mentionPanel.frame = NSRect(x: colX, y: composerCardY - 8 - panelH,
                                        width: panelW, height: panelH)
        }
        if !slashPanel.isHidden {
            let ps = slashPanel.preferredSize(maxWidth: colW)
            let panelH = min(ps.height, maxPanelH)
            slashPanel.frame = NSRect(x: colX, y: composerCardY - 8 - panelH,
                                      width: ps.width, height: panelH)
        }
    }

    var composerCardFrameForTesting: NSRect { composerCard.frame }

    /// 与手机、手表同一节奏：到底收起，往下滚浮出回底按钮，往上翻收起
    private func handleScrollMotion(delta: CGFloat, distanceToBottom: CGFloat) {
        if distanceToBottom <= 28 || !emptyContainer.isHidden {
            setJumpToBottomVisible(false)
        } else if delta < -2.5 {
            setJumpToBottomVisible(false)
        } else if delta > 2.5 {
            setJumpToBottomVisible(true)
        }
    }

    private func setJumpToBottomVisible(_ visible: Bool) {
        guard visible != jumpToBottomVisible else { return }
        jumpToBottomVisible = visible
        if visible { jumpToBottomChip.isHidden = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            jumpToBottomChip.animator().alphaValue = visible ? 1 : 0
        }, completionHandler: { [weak self] in
            guard let self, !self.jumpToBottomVisible else { return }
            self.jumpToBottomChip.isHidden = true
        })
    }
    var slashPanelForTesting: DesktopSlashPanelNSView { slashPanel }
    var mentionPanelForTesting: TabMentionPanelNSView { mentionPanel }
    var tabMentionsForTesting: TabMentionPicker { tabMentions }
    var isIncognitoHeaderPillVisibleForTesting: Bool { headerView.isIncognitoPillVisibleForTesting }
    var isIncognitoHintVisibleForTesting: Bool { !emptyIncognitoHint.isHidden }
    var isHeroSpriteInteractiveForTesting: Bool { heroSpriteButton.isInteractive }
    func clickHeroSpriteForTesting() { heroSpriteButton.triggerToggle() }
    var composerBarForTesting: ComposerBarNSView { composerBar }
}

// MARK: - 纯 AppKit 会话顶栏

@MainActor
private final class DesktopSessionHeaderNSView: FlippedNSView {
    private let surface: SurfaceState
    private let chat: ChatSession
    private let rightPanel: RightPanelModel
    private let openInIsland: (ChatSession) -> Void

    private let dragArea = WindowDragNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 18)
    private let titleLabel = NSTextField(labelWithString: "")
    private let incognitoPill = IncognitoHeaderPillNSView()
    private let statusLabel = NSTextField(labelWithString: "")

    private let workPill = FlippedNSView()
    private let workDot = FlippedNSView()
    private let workLabel = NSTextField(labelWithString: "")

    private let islandButton: WaiIconButton
    private let moreButton: WaiIconButton
    private let panelToggleButton: WaiIconButton

    private struct HeaderSnapshot: Equatable {
        let dotState: SessionDotState
        let isIncognito: Bool
        let title: String
        let statusText: String?
        let statusIsWaiting: Bool
        let runningWork: Int
        let rightPanelCollapsed: Bool
    }

    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var refreshScheduled = false
    private var rightPanelCollapsed: Bool
    private var lastSnapshot: HeaderSnapshot?
    private var lastDrawnWidth: CGFloat = 0

    var leadingInset: CGFloat = 24 {
        didSet { if abs(oldValue - leadingInset) > 0.25 { needsLayout = true } }
    }

    init(surface: SurfaceState, chat: ChatSession, rightPanel: RightPanelModel,
         openInIsland: @escaping (ChatSession) -> Void) {
        self.surface = surface
        self.chat = chat
        self.rightPanel = rightPanel
        self.openInIsland = openInIsland
        self.rightPanelCollapsed = rightPanel.isCollapsed

        self.islandButton = WaiIconButton(symbol: "rectangle.topthird.inset.filled", help: "打开灵动岛",
                                          pointSize: 15, side: 30, action: {
            openInIsland(chat)
        })
        self.moreButton = WaiIconButton(symbol: "ellipsis", help: "更多", pointSize: 15, side: 30)
        self.panelToggleButton = WaiIconButton(symbol: "sidebar.right", help: "显示右侧面板 ⌘←",
                                               pointSize: 15, side: 30, action: { [weak rightPanel] in
            rightPanel?.isCollapsed = false
        })
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.configureSingleLine(truncation: .byTruncatingTail)

        workPill.wantsLayer = true
        workPill.layer?.cornerRadius = 14
        workPill.layer?.cornerCurve = .continuous
        workPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        workPill.layer?.borderWidth = 1

        workDot.wantsLayer = true
        workDot.layer?.cornerRadius = 3.5
        workDot.layer?.backgroundColor = WaiNSInk.running.cgColor

        workLabel.font = .systemFont(ofSize: 12)
        workLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        workLabel.configureSingleLine(truncation: .byClipping)

        workPill.addSubview(workDot)
        workPill.addSubview(workLabel)

        moreButton.action = { [weak self] in self?.presentMore() }

        addSubview(dragArea)
        addSubview(logoView)
        addSubview(titleLabel)
        addSubview(incognitoPill)
        addSubview(statusLabel)
        addSubview(workPill)
        addSubview(islandButton)
        addSubview(moreButton)
        addSubview(panelToggleButton)

        incognitoPill.isHidden = true

        observe()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1 else { return }
        ctx.setFillColor(DeskNSInk.window.cgColor)
        ctx.fill(bounds)
        let theme = ThemeStore.shared.active
        if !theme.isDefault {
            ThemeSnowfallNSView.drawTopAmbientGlow(in: ctx, width: bounds.width, theme: theme)
        }
    }

    private func observe() {
        chat.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        surface.center.botCluster.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        rightPanel.$isCollapsed
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] collapsed in
                guard let self else { return }
                self.rightPanelCollapsed = collapsed
                self.refresh()
            }
            .store(in: &cancellables)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        let dotState = chat.dotState
        let title = chat.displayTitle

        let status: (text: String, isWaiting: Bool)? = {
            if chat.isReconfiguring { return ("切换上游…", false) }
            if chat.pendingUserInput != nil { return ("等你回答", true) }
            if chat.pendingApproval != nil { return ("等你确认", true) }
            if chat.isBusy { return (chat.activity ?? "思考中…", false) }
            if chat.isDormant { return ("休眠", false) }
            return nil
        }()

        let cluster = surface.center.botCluster
        let subagents = chat.subagents.filter { $0.state.isActive }.count
        let runningWork = chat.role == .main
            ? subagents + cluster.tickets.values.filter { cluster.isTurnActive($0.id) }.count
            : subagents

        let snapshot = HeaderSnapshot(
            dotState: dotState,
            isIncognito: !chat.memoryEnabled,
            title: title,
            statusText: status?.text,
            statusIsWaiting: status?.isWaiting ?? false,
            runningWork: runningWork,
            rightPanelCollapsed: rightPanelCollapsed
        )
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot

        logoView.state = dotState
        logoView.incognito = snapshot.isIncognito
        incognitoPill.isHidden = !snapshot.isIncognito
        titleLabel.stringValue = title

        if let status {
            statusLabel.isHidden = false
            statusLabel.stringValue = status.text
            statusLabel.textColor = status.isWaiting ? WaiNSInk.waiting : NSColor.white.withAlphaComponent(0.58)
        } else {
            statusLabel.isHidden = true
        }

        if runningWork > 0 {
            workPill.isHidden = false
            workLabel.stringValue = "后台工作 \(runningWork)"
        } else {
            workPill.isHidden = true
        }

        panelToggleButton.isHidden = !rightPanelCollapsed
        needsLayout = true
    }

    private func presentMore() {
        var items: [DeskMenuItem] = []
        if chat.isBusy {
            items.append(DeskMenuItem(title: "停止回答", icon: "stop.circle") { [weak surface, weak chat] in
                if let chat { surface?.center.cancel(chat) }
            })
        }
        if chat.role == .side {
            items.append(DeskMenuItem(title: "关闭侧聊", icon: "xmark") { [weak surface, weak chat] in
                guard let chat, let center = surface?.center else { return }
                center.confirmStoppingBackground(chat, verb: "关闭") { [weak center, weak chat] in
                    if let chat { center?.closeSession(chat) }
                }
            })
        }
        items.append(DeskMenuItem(title: "恢复历史会话…", icon: "clock.arrow.circlepath",
                                  separatorBefore: !items.isEmpty) { [weak surface] in
            surface?.openSessionPicker()
        })
        DropdownMenu.present(items, from: moreButton)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        if abs(w - lastDrawnWidth) > 0.5 {
            lastDrawnWidth = w
            needsDisplay = true
        }
        dragArea.frame = bounds

        var rightX = w - 20
        if !panelToggleButton.isHidden {
            rightX -= 30
            panelToggleButton.frame = NSRect(x: rightX, y: floor((h - 30) / 2), width: 30, height: 30)
            rightX -= 10
        }
        rightX -= 30
        moreButton.frame = NSRect(x: rightX, y: floor((h - 30) / 2), width: 30, height: 30)
        rightX -= 10

        rightX -= 30
        islandButton.frame = NSRect(x: rightX, y: floor((h - 30) / 2), width: 30, height: 30)
        rightX -= 10

        if !workPill.isHidden {
            let lw = ceil(workLabel.fittedWidth)
            let lh = ceil(workLabel.fittedHeight)
            let pillW = 11 + 7 + 7 + lw + 11
            rightX -= pillW
            workPill.frame = NSRect(x: rightX, y: floor((h - 28) / 2), width: pillW, height: 28)
            workDot.frame = NSRect(x: 11, y: floor((28 - 7) / 2), width: 7, height: 7)
            workLabel.frame = NSRect(x: 11 + 7 + 7, y: floor((28 - lh) / 2), width: lw, height: lh)
            rightX -= 10
        }

        var x = leadingInset
        let logoH: CGFloat = logoView.incognito ? 20 : 18
        logoView.frame = NSRect(x: x, y: floor((h - logoH) / 2), width: 18, height: logoH)
        x += 18 + 10

        let avail = max(1, rightX - x - 8)
        let titleNat = ceil(titleLabel.fittedWidth)
        let titleH = ceil(titleLabel.fittedHeight)
        let pillSize: NSSize = incognitoPill.isHidden ? .zero : incognitoPill.preferredSize
        let pillBlock: CGFloat = incognitoPill.isHidden ? 0 : (10 + pillSize.width)

        if statusLabel.isHidden {
            let titleW = min(titleNat, max(24, avail - pillBlock))
            titleLabel.frame = NSRect(x: x, y: floor((h - titleH) / 2), width: titleW, height: titleH)
            if !incognitoPill.isHidden {
                let pillX = x + titleW + 10
                let pillW = min(pillSize.width, max(0, rightX - 8 - pillX))
                incognitoPill.frame = NSRect(x: pillX, y: floor((h - pillSize.height) / 2),
                                             width: pillW, height: pillSize.height)
            }
        } else {
            let statusNat = ceil(statusLabel.fittedWidth)
            let statusH = ceil(statusLabel.fittedHeight)
            let availNoPill = max(1, avail - pillBlock)
            let titleW = min(titleNat, max(40, availNoPill - min(statusNat, availNoPill * 0.45) - 10))
            titleLabel.frame = NSRect(x: x, y: floor((h - titleH) / 2), width: titleW, height: titleH)
            var cursorX = x + titleW
            if !incognitoPill.isHidden {
                let pillX = cursorX + 10
                let pillW = min(pillSize.width, max(0, rightX - 8 - pillX))
                incognitoPill.frame = NSRect(x: pillX, y: floor((h - pillSize.height) / 2),
                                             width: pillW, height: pillSize.height)
                cursorX = pillX + pillW
            }
            let statusX = cursorX + 10
            let statusW = max(0, min(statusNat, rightX - 8 - statusX))
            statusLabel.frame = NSRect(x: statusX, y: floor((h - statusH) / 2), width: statusW, height: statusH)
        }
    }

    var isIncognitoPillVisibleForTesting: Bool { !incognitoPill.isHidden }
}
