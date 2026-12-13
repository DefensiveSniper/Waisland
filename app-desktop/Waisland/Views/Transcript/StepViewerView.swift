import AppKit

/// 步骤详情文案解析工具（供视图与单元测试共用）。
enum StepViewerView {
    /// exec 的 JS 源码按调用切块且不设上限；思考与生图原样保留；其余去 shell 壳。
    static func inputText(for step: AgentStep) -> String {
        guard let raw = step.raw, !raw.isEmpty else { return step.full ?? step.detail ?? "" }
        if step.isThinking { return raw }
        if step.imagePath != nil { return raw }
        if CodeModeSummarizer.isExecSource(raw) {
            return CodeModeSummarizer.fullSummary(raw, limit: .max, includeIntent: false) ?? raw
        }
        return AppServerBridge.unwrapShell(raw)
    }
}

/// 单个处理步骤的全部内容纯 AppKit 视图（输入原文 + 输出全文 + 生图预览）。
@MainActor
final class StepViewerNSView: FlippedNSView {
    static let backgroundColor = NSColor(srgbRed: 0.055, green: 0.055, blue: 0.065, alpha: 1)

    private let headerView = FlippedNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 20)
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let copyButton = ViewerHeaderTextButtonNSView(title: "复制", color: NSColor.white.withAlphaComponent(0.55))
    private var closeButton: ViewerCloseButtonNSView?
    private let hairline = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.08))
    private let hairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let leftFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)
    private let rightFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)

    private let scrollView = NSScrollView()
    private let documentView = FlippedNSView()
    private var sections: [StepViewerSectionNSView] = []
    private var lastScrollWidth: CGFloat = 0
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    private var currentStep: AgentStep?
    private var onClose: (() -> Void)?

    init(step: AgentStep, onClose: (() -> Void)? = nil) {
        self.onClose = onClose
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = Self.backgroundColor.cgColor

        addSubview(headerView)
        headerView.addSubview(logoView)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        headerView.addSubview(titleLabel)

        detailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        detailLabel.configureSingleLine(truncation: .byTruncatingMiddle)
        headerView.addSubview(detailLabel)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        durationLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        durationLabel.alignment = .right
        durationLabel.configureSingleLine()
        headerView.addSubview(durationLabel)

        headerView.addSubview(copyButton)
        addSubview(hairline)
        addSubview(hairlineTheme)

        rightFiligree.mirrorsHorizontally = true
        addSubview(leftFiligree)
        addSubview(rightFiligree)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        addSubview(scrollView)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
        configure(step: step, onClose: onClose)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        hairlineTheme.applyTheme()
        hairline.isHidden = !hairlineTheme.isHidden
    }

    func configure(step: AgentStep, onClose: (() -> Void)? = nil) {
        if currentStep == step && (onClose == nil) == (closeButton == nil) {
            self.onClose = onClose
            closeButton?.onTap = onClose
            return
        }
        self.currentStep = step
        self.onClose = onClose

        logoView.state = step.state == .failed ? .waiting : .idle
        titleLabel.stringValue = AgentStepTree.displayTitle(step)
        detailLabel.stringValue = step.detail ?? "这一步的完整输入与输出"

        if let took = step.duration.map(TranscriptTime.stepDuration) {
            durationLabel.stringValue = "耗时 " + took
            durationLabel.isHidden = false
        } else {
            durationLabel.isHidden = true
        }

        let input = StepViewerView.inputText(for: step)
        copyButton.onTap = {
            let text = [input, step.output].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        closeButton?.removeFromSuperview()
        closeButton = nil
        if let onClose {
            let btn = ViewerCloseButtonNSView(onTap: onClose)
            headerView.addSubview(btn)
            closeButton = btn
        }

        sections.forEach { $0.removeFromSuperview() }
        sections.removeAll()

        if let note = step.failureNote, !note.isEmpty {
            addSection(title: "失败原因", body: note, tint: WaiNSInk.waiting, imagePath: nil)
        }
        if !input.isEmpty {
            addSection(title: step.isThinking ? "思考内容" : "输入", body: input, tint: nil, imagePath: nil)
        }
        if let out = step.output, !out.isEmpty {
            addSection(title: "输出", body: out, tint: nil, imagePath: step.imagePath)
        }

        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastScrollWidth = 0
        needsLayout = true
    }

    private func addSection(title: String, body: String, tint: NSColor?, imagePath: String?) {
        let sec = StepViewerSectionNSView(title: title, body: body, tint: tint, imagePath: imagePath)
        documentView.addSubview(sec)
        sections.append(sec)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        headerView.frame = NSRect(x: 0, y: 0, width: w, height: 52)
        let hlFrame = NSRect(x: 0, y: 52, width: w, height: 1)
        hairline.frame = hlFrame
        if hairlineTheme.frame != hlFrame {
            hairlineTheme.frame = hlFrame
            hairlineTheme.needsDisplay = true
        }

        let bodyH = max(0, h - 53)
        let colW = min(900, max(40, w - 56))
        let gutter = max(0, (w - colW) / 2)
        let effectiveGutter: CGFloat = gutter >= 72 ? gutter : 0
        leftFiligree.currentGutter = effectiveGutter
        rightFiligree.currentGutter = effectiveGutter
        leftFiligree.frame = NSRect(x: 0, y: 53, width: min(130, w), height: bodyH)
        rightFiligree.frame = NSRect(x: max(0, w - 130), y: 53, width: min(130, w), height: bodyH)

        let leftPad: CGFloat = onClose == nil ? 82 : 22
        let rightPad: CGFloat = onClose == nil ? 24 : 14

        logoView.frame = NSRect(x: leftPad, y: floor((52 - 20) / 2), width: 20, height: 20)

        var rightX = w - rightPad
        if let closeBtn = closeButton {
            rightX -= 26
            closeBtn.frame = NSRect(x: rightX, y: floor((52 - 26) / 2), width: 26, height: 26)
            rightX -= 6
        }

        let copyS = copyButton.intrinsicContentSize
        rightX -= copyS.width
        copyButton.frame = NSRect(x: rightX, y: floor((52 - copyS.height) / 2), width: copyS.width, height: copyS.height)

        if !durationLabel.isHidden {
            let dw = durationLabel.fittedWidth
            let dh = durationLabel.fittedHeight
            rightX -= 6 + dw
            durationLabel.frame = NSRect(x: rightX, y: floor((52 - dh) / 2), width: dw, height: dh)
        }

        let titleX = leftPad + 20 + 9
        let titleW = max(20, rightX - 9 - titleX)
        let th = titleLabel.fittedHeight
        let dh = detailLabel.fittedHeight
        let stackY = floor((52 - (th + 1 + dh)) / 2)
        titleLabel.frame = NSRect(x: titleX, y: stackY, width: titleW, height: th)
        detailLabel.frame = NSRect(x: titleX, y: stackY + th + 1, width: titleW, height: dh)

        scrollView.frame = NSRect(x: 0, y: 53, width: w, height: max(0, h - 53))
        let sw = max(1, scrollView.contentSize.width)
        if abs(sw - lastScrollWidth) > 0.5 || documentView.frame.height < 1 {
            lastScrollWidth = sw
            layoutDocument(width: sw)
        }
    }

    private func layoutDocument(width: CGFloat) {
        let colW = min(900, max(40, width - 56))
        let colX = floor((width - colW) / 2)
        var y: CGFloat = 24
        for (i, sec) in sections.enumerated() {
            if i > 0 { y += 22 }
            let sh = sec.measureHeight(width: colW)
            sec.frame = NSRect(x: colX, y: y, width: colW, height: sh)
            y += sh
        }
        let docH = max(scrollView.contentSize.height, y + 24)
        documentView.frame = NSRect(x: 0, y: 0, width: width, height: docH)
    }
}

/// `StepViewerNSView` 的纯 AppKit 视图控制器，供 `StepViewerWindowController` 直接托管。
@MainActor
final class StepViewerViewController: NSViewController {
    let viewerView: StepViewerNSView

    init(step: AgentStep) {
        self.viewerView = StepViewerNSView(step: step)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = viewerView
    }
}

// MARK: - 查看窗共用零件

@MainActor
final class ViewerHeaderTextButtonNSView: FlippedNSView {
    var onTap: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    init(title: String, color: NSColor, onTap: (() -> Void)? = nil) {
        self.onTap = onTap
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 11)
        label.textColor = color
        label.alignment = .center
        label.configureSingleLine()
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 4, height: max(20, label.fittedHeight + 4))
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 2, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 4), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
    }
}

@MainActor
private final class ViewerCloseButtonNSView: FlippedNSView {
    var onTap: (() -> Void)?
    private let icon = NSImageView()

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 26))
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")?.withSymbolConfiguration(cfg)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.6)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("关闭")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func layout() {
        super.layout()
        icon.frame = bounds
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
    }
}

@MainActor
private final class StepViewerSectionNSView: FlippedNSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private var imagePreview: StepViewerImagePreviewNSView?
    private let boxView = FlippedNSView()
    private let bodyTextView = NSTextView()
    private var cachedBodyWidth: CGFloat = 0
    private var cachedBodyHeight: CGFloat = 0

    init(title: String, body: String, tint: NSColor?, imagePath: String?) {
        super.init(frame: .zero)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.42)
        titleLabel.configureSingleLine()
        addSubview(titleLabel)

        if let imagePath, let img = ImageCache.image(atPath: imagePath) {
            let preview = StepViewerImagePreviewNSView(image: img, path: imagePath)
            addSubview(preview)
            imagePreview = preview
        }

        boxView.wantsLayer = true
        boxView.clipsToBounds = true
        boxView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        boxView.layer?.cornerRadius = 8
        boxView.layer?.cornerCurve = .continuous
        addSubview(boxView)

        _ = bodyTextView.layoutManager
        bodyTextView.isEditable = false
        bodyTextView.isSelectable = true
        bodyTextView.drawsBackground = false
        bodyTextView.textContainerInset = .zero
        bodyTextView.textContainer?.lineFragmentPadding = 0
        bodyTextView.textContainer?.widthTracksTextView = false
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.isVerticallyResizable = true
        bodyTextView.minSize = .zero
        bodyTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        bodyTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        bodyTextView.textColor = tint ?? NSColor.white.withAlphaComponent(0.82)
        bodyTextView.string = body
        boxView.addSubview(bodyTextView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func measureBody(innerWidth: CGFloat) -> CGFloat {
        let w = max(20, innerWidth)
        if abs(w - cachedBodyWidth) > 0.5 || cachedBodyHeight == 0 {
            cachedBodyWidth = w
            if let tc = bodyTextView.textContainer, let lm = bodyTextView.layoutManager {
                tc.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                cachedBodyHeight = ceil(max(16, lm.usedRect(for: tc).height))
            } else {
                cachedBodyHeight = 20
            }
        }
        return cachedBodyHeight
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        var y = titleLabel.fittedHeight
        if let preview = imagePreview {
            y += 8 + preview.fittedSize(maxWidth: min(360, width), maxHeight: 240).height
        }
        let bodyH = measureBody(innerWidth: max(20, width - 20))
        y += 8 + bodyH + 20
        return ceil(y)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        var y: CGFloat = 0
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 0, y: y, width: w, height: th)
        y += th

        if let preview = imagePreview {
            y += 8
            let s = preview.fittedSize(maxWidth: min(360, w), maxHeight: 240)
            preview.frame = NSRect(x: 0, y: y, width: s.width, height: s.height)
            y += s.height
        }

        y += 8
        let innerW = max(20, w - 20)
        let bodyH = measureBody(innerWidth: innerW)
        boxView.frame = NSRect(x: 0, y: y, width: w, height: bodyH + 20)
        bodyTextView.frame = NSRect(x: 10, y: 10, width: innerW, height: bodyH)
    }
}

@MainActor
private final class StepViewerImagePreviewNSView: FlippedNSView {
    private let image: NSImage
    private let path: String
    private let imageView = NSImageView()
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?

    init(image: NSImage, path: String) {
        self.image = image
        self.path = path
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        DispatchQueue.main.async { WaiTooltip.shared.cancel(token: token) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { WaiTooltip.shared.cancel(token: tooltipToken) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func fittedSize(maxWidth: CGFloat, maxHeight: CGFloat) -> NSSize {
        let s = image.size
        guard s.width > 0, s.height > 0 else { return NSSize(width: maxWidth, height: maxHeight) }
        let ratio = min(maxWidth / s.width, maxHeight / s.height, 1)
        return NSSize(width: floor(s.width * ratio), height: floor(s.height * ratio))
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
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
        WaiTooltip.shared.schedule(token: tooltipToken, text: "在预览中打开") { [weak self] in
            self.flatMap { WaiTooltipAnchorView.screenAnchor(for: $0) }
        }
    }

    override func mouseExited(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }
}
