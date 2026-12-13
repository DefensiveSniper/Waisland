import AppKit
import Combine
import QuartzCore

// MARK: - 顶端「向上翻阅查看更多」提示行

@MainActor
final class EarlierHistoryHintNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "向上翻阅查看更多")
    private var cancellable: AnyCancellable?
    private weak var observedPager: EarlierHistoryPager?
    private var armed = false
    private var onReveal: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        iconView.image = waiSymbolImage("chevron.up", pointSize: 9, weight: .semibold)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        label.font = .systemFont(ofSize: 11)
        label.configureSingleLine(truncation: .byClipping)

        addSubview(iconView)
        addSubview(label)
        applyAppearance()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(pager: EarlierHistoryPager, onReveal: @escaping () -> Void) {
        self.onReveal = onReveal
        if observedPager !== pager {
            observedPager = pager
            armed = pager.armed
            cancellable = pager.$armed
                .dropFirst()
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] next in
                    guard let self else { return }
                    self.armed = next
                    self.applyAppearance()
                    self.needsLayout = true
                }
            applyAppearance()
            needsLayout = true
        }
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        max(24, ceil(label.fittedHeight) + 12)
    }

    private func applyAppearance() {
        let color = NSColor.white.withAlphaComponent(armed ? 0.8 : 0.4)
        label.stringValue = armed ? "松开查看更多" : "向上翻阅查看更多"
        label.textColor = color
        iconView.contentTintColor = color
        setAccessibilityLabel(label.stringValue)
    }

    override func layout() {
        super.layout()
        let iconW: CGFloat = 10
        let iconH: CGFloat = 10
        let textW = label.fittedWidth
        let textH = label.fittedHeight
        let totalW = iconW + 5 + textW
        let startX = floor((bounds.width - totalW) / 2)
        iconView.frame = NSRect(x: startX, y: floor((bounds.height - iconH) / 2), width: iconW, height: iconH)
        label.frame = NSRect(x: startX + iconW + 5, y: floor((bounds.height - textH) / 2), width: textW, height: textH)
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onReveal?()
    }
}

// MARK: - 时间分隔

@MainActor
final class TranscriptTimeDividerNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")
    private var rawText = ""
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        label.font = .systemFont(ofSize: 11)
        label.textColor = NSColor.white.withAlphaComponent(0.38)
        label.alignment = .center
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    func configure(date: Date) {
        let text = TranscriptTime.dividerLabel(date)
        if rawText != text {
            rawText = text
            applyTheme()
            needsLayout = true
        }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        if !rawText.isEmpty,
           let spec = store.active.slot(.chatTimeDivider),
           store.isOrnamentActive(for: spec.requiredLevel) {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            let starAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5),
                .foregroundColor: store.active.tokens.accent.withAlpha(0.72).nsColor,
                .paragraphStyle: para,
            ]
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.white.withAlphaComponent(0.45),
                .paragraphStyle: para,
            ]
            let attr = NSMutableAttributedString(string: "★  ", attributes: starAttrs)
            attr.append(NSAttributedString(string: rawText, attributes: textAttrs))
            attr.append(NSAttributedString(string: "  ★", attributes: starAttrs))
            label.attributedStringValue = attr
        } else {
            label.textColor = NSColor.white.withAlphaComponent(0.38)
            label.stringValue = rawText
        }
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        10 + ceil(label.fittedHeight) + 2
    }

    override func layout() {
        super.layout()
        let h = label.fittedHeight
        label.frame = NSRect(x: 0, y: 10, width: bounds.width, height: h)
    }
}

// MARK: - 上下文压缩分割线

@MainActor
final class CompactionStatusNSView: FlippedNSView {
    private let leftLine = FlippedNSView()
    private let rightLine = FlippedNSView()
    private let spinner = StepSpinnerNSView()
    private let iconView = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var event: CompactionEvent = .started
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true

        for line in [leftLine, rightLine] {
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
            addSubview(line)
        }
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.alignment = .center
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false

        addSubview(spinner)
        addSubview(iconView)
        addSubview(label)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        let lineColor: CGColor
        if let spec = store.active.slot(.chatTimeDivider),
           store.isOrnamentActive(for: spec.requiredLevel) {
            let accent = store.active.tokens.hairlineAccent
            lineColor = accent.withAlpha(min(0.45, accent.a)).cgColor
        } else {
            lineColor = NSColor.white.withAlphaComponent(0.11).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leftLine.layer?.backgroundColor = lineColor
        rightLine.layer?.backgroundColor = lineColor
        CATransaction.commit()
    }

    func configure(event: CompactionEvent) {
        self.event = event
        switch event {
        case .started:
            spinner.isHidden = false
            iconView.isHidden = true
            label.stringValue = "正在压缩上下文…"
            label.textColor = NSColor.white.withAlphaComponent(0.58)
            label.maximumNumberOfLines = 1
        case .completed:
            spinner.isHidden = true
            iconView.isHidden = false
            iconView.image = waiSymbolImage("checkmark.circle.fill", pointSize: 11.5, weight: .medium)
            iconView.contentTintColor = NSColor.systemGreen.withAlphaComponent(0.78)
            label.stringValue = "上下文压缩完成"
            label.textColor = NSColor.white.withAlphaComponent(0.68)
            label.maximumNumberOfLines = 1
        case .failed(let message):
            spinner.isHidden = true
            iconView.isHidden = false
            iconView.image = waiSymbolImage("exclamationmark.triangle.fill", pointSize: 11.5, weight: .medium)
            iconView.contentTintColor = NSColor.systemRed.withAlphaComponent(0.82)
            label.stringValue = message.isEmpty ? "上下文压缩失败" : "上下文压缩失败：\(message)"
            label.textColor = NSColor.systemRed.withAlphaComponent(0.88)
            label.maximumNumberOfLines = 0
        }
        needsLayout = true
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        layoutMetrics(width: width).totalHeight
    }

    private func layoutMetrics(width: CGFloat) -> (iconSize: CGFloat, textSize: NSSize, lineW: CGFloat, totalHeight: CGFloat) {
        let iconSize: CGFloat = spinner.isHidden ? 13 : 9
        let maxContentW = max(40, width - 20 - (24 + 9) * 2)
        let maxTextW = max(20, maxContentW - iconSize - 6)
        let naturalW = label.fittedWidth
        let textW = min(naturalW, maxTextW)
        let textH = ceil(label.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let contentW = iconSize + 6 + textW
        let lineW = max(24, floor((width - 20 - contentW - 18) / 2))
        let totalH = max(14, textH) + 12
        return (iconSize, NSSize(width: textW, height: textH), lineW, totalH)
    }

    override func layout() {
        super.layout()
        let m = layoutMetrics(width: bounds.width)
        let midY = floor(bounds.height / 2)
        let contentW = m.iconSize + 6 + m.textSize.width
        let contentX = floor((bounds.width - contentW) / 2)

        let leftW = max(0, contentX - 9 - 10)
        leftLine.frame = NSRect(x: 10, y: midY, width: leftW, height: 1)

        if !spinner.isHidden {
            spinner.frame = NSRect(x: contentX, y: floor((bounds.height - 9) / 2), width: 9, height: 9)
        } else {
            iconView.frame = NSRect(x: contentX, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
        }
        label.frame = NSRect(x: contentX + m.iconSize + 6, y: floor((bounds.height - m.textSize.height) / 2),
                             width: m.textSize.width, height: m.textSize.height)

        let rightX = contentX + contentW + 9
        let rightW = max(0, bounds.width - 10 - rightX)
        rightLine.frame = NSRect(x: rightX, y: midY, width: rightW, height: 1)
    }
}

// MARK: - 气泡上方引用块

@MainActor
final class QuotedReplyBlockNSView: FlippedNSView {
    static let maxWidth: CGFloat = 440

    private let bar = FlippedNSView()
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        bar.layer?.cornerRadius = 1
        bar.layer?.cornerCurve = .continuous

        label.font = .systemFont(ofSize: 12.5)
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byTruncatingTail
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false

        addSubview(bar)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(quote: String) {
        if label.stringValue != quote {
            label.stringValue = quote
            needsLayout = true
        }
    }

    func measureSize(maxWidth available: CGFloat) -> NSSize {
        let cap = max(20, min(available, Self.maxWidth))
        let maxTextW = max(10, cap - 10)
        let singleW = label.fittedWidth
        let textW = min(ceil(singleW), maxTextW)
        let textH = ceil(label.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        return NSSize(width: min(cap, 10 + textW), height: max(15, textH))
    }

    override func layout() {
        super.layout()
        bar.frame = NSRect(x: 0, y: 1, width: 2, height: max(2, bounds.height - 2))
        let textW = max(0, bounds.width - 10)
        let textH = ceil(label.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        label.frame = NSRect(x: 10, y: 0, width: textW, height: min(bounds.height, textH))
    }
}

// MARK: - 附件缩略图条(消息气泡与输入框共用)

@MainActor
final class AttachmentThumbNSView: FlippedNSView {
    private let url: URL
    private let onRemove: (() -> Void)?
    private let image: NSImage?
    private let imageLayer = CALayer()
    private let docIcon = NSImageView()
    private let removeButton = NSImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?
    private let tooltipToken = UUID()
    private var popover: NSPopover?

    static var side: CGFloat { Layout.attachmentThumbSize }
    private var corner: CGFloat { Self.side * 3 / 16 }

    init(url: URL, onRemove: (() -> Void)? = nil) {
        self.url = url
        self.onRemove = onRemove
        self.image = Attachment.isImage(url) ? ImageCache.image(at: url) : nil
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = corner
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        if let image {
            layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            imageLayer.contents = image
            imageLayer.contentsGravity = .resizeAspectFill
            imageLayer.masksToBounds = true
            layer?.addSublayer(imageLayer)
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            docIcon.image = waiSymbolImage("doc.fill", pointSize: Self.side * 5 / 16, weight: .regular)
            docIcon.contentTintColor = NSColor.white.withAlphaComponent(0.65)
            docIcon.imageScaling = .scaleNone
            docIcon.imageAlignment = .alignCenter
            addSubview(docIcon)
        }

        if onRemove != nil {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, NSColor.black.withAlphaComponent(0.55)]))
            removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "移除附件")?
                .withSymbolConfiguration(cfg)
            removeButton.imageScaling = .scaleNone
            removeButton.imageAlignment = .alignCenter
            removeButton.alphaValue = 0
            addSubview(removeButton)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
        docIcon.frame = bounds
        removeButton.frame = NSRect(x: bounds.width - 16, y: 0, width: 16, height: 16)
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
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        if onRemove != nil { removeButton.alphaValue = 1 }
        if image == nil {
            WaiTooltip.shared.schedule(token: tooltipToken, text: url.path) { [weak self] in
                guard let self else { return nil }
                return WaiTooltipAnchorView.screenAnchor(for: self)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        if onRemove != nil { removeButton.alphaValue = 0 }
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if let onRemove, removeButton.frame.contains(p) {
            WaiTooltip.shared.cancel(token: tooltipToken)
            onRemove()
            return
        }
        if let image {
            presentEnlarged(image)
        }
    }

    private func presentEnlarged(_ image: NSImage) {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let maxSide: CGFloat = 420
        let raw = image.size
        let scale = min(1, min(maxSide / max(1, raw.width), maxSide / max(1, raw.height)))
        let imgSize = NSSize(width: max(24, ceil(raw.width * scale)), height: max(24, ceil(raw.height * scale)))
        let content = EnlargedAttachmentPreviewNSView(image: image, url: url, imageSize: imgSize) { [weak self] in
            self?.popover?.performClose(nil)
        }
        let vc = NSViewController()
        vc.view = content
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentSize = content.frame.size
        pop.contentViewController = vc
        pop.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        popover = pop
    }
}

@MainActor
final class EnlargedAttachmentPreviewNSView: FlippedNSView {
    private let url: URL
    private let onDismiss: () -> Void
    private let imageView = NSImageView()

    init(image: NSImage, url: URL, imageSize: NSSize, onDismiss: @escaping () -> Void) {
        self.url = url
        self.onDismiss = onDismiss
        super.init(frame: NSRect(x: 0, y: 0, width: imageSize.width + 16, height: imageSize.height + 16))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = NSRect(x: 8, y: 8, width: imageSize.width, height: imageSize.height)
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onDismiss()
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class BubbleAttachmentsNSView: FlippedNSView {
    private static let spacing: CGFloat = 6
    private var urls: [URL] = []
    private var scrollView: NSScrollView?
    private let stripView = FlippedNSView()
    private var thumbViews: [AttachmentThumbNSView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        addSubview(stripView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(urls: [URL]) {
        guard self.urls != urls else { return }
        self.urls = urls
        thumbViews.forEach { $0.removeFromSuperview() }
        thumbViews = urls.map { AttachmentThumbNSView(url: $0) }
        for view in thumbViews { stripView.addSubview(view) }
        syncScrollMode()
        needsLayout = true
    }

    func preferredSize(maxWidth: CGFloat? = nil) -> NSSize {
        let side = Layout.attachmentThumbSize
        let count = urls.count
        guard count > 0 else { return .zero }
        let natural = side * CGFloat(count) + Self.spacing * CGFloat(max(0, count - 1))
        let cap = min(Layout.bubbleAttachmentsMaxWidth, maxWidth ?? Layout.bubbleAttachmentsMaxWidth)
        return NSSize(width: min(natural, cap), height: side)
    }

    private func syncScrollMode() {
        let side = Layout.attachmentThumbSize
        let natural = side * CGFloat(urls.count) + Self.spacing * CGFloat(max(0, urls.count - 1))
        let needsScroll = natural > Layout.bubbleAttachmentsMaxWidth
        if needsScroll {
            if scrollView == nil {
                let sv = NSScrollView()
                sv.drawsBackground = false
                sv.borderType = .noBorder
                sv.hasHorizontalScroller = false
                sv.hasVerticalScroller = false
                sv.scrollerStyle = .overlay
                stripView.removeFromSuperview()
                sv.documentView = stripView
                addSubview(sv)
                scrollView = sv
            }
        } else if let sv = scrollView {
            sv.documentView = nil
            sv.removeFromSuperview()
            scrollView = nil
            addSubview(stripView)
        }
    }

    override func layout() {
        super.layout()
        let side = Layout.attachmentThumbSize
        let natural = side * CGFloat(urls.count) + Self.spacing * CGFloat(max(0, urls.count - 1))
        var x: CGFloat = 0
        for view in thumbViews {
            view.frame = NSRect(x: x, y: 0, width: side, height: side)
            x += side + Self.spacing
        }
        stripView.frame = NSRect(x: 0, y: 0, width: natural, height: side)
        scrollView?.frame = bounds
    }
}

// MARK: - 长用户消息折叠摘要卡

@MainActor
final class LongUserMessageCardNSView: FlippedNSView {
    private let headerHit = FlippedNSView()
    private let docIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let chevronIcon = NSImageView()
    private let divider = FlippedNSView()
    private let bodyText = PlainTextController()
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)

    private weak var message: ChatMessage?
    private var text = ""
    private var expanded = false
    private var hovering = false
    private var tracking: NSTrackingArea?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    var onToggle: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous

        docIcon.image = waiSymbolImage("doc.text", pointSize: 14, weight: .regular)
        docIcon.contentTintColor = NSColor.white.withAlphaComponent(0.6)
        docIcon.imageScaling = .scaleNone
        docIcon.imageAlignment = .alignCenter

        titleLabel.font = .systemFont(ofSize: 13.5)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        metaLabel.font = .systemFont(ofSize: 11.5)
        metaLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        metaLabel.configureSingleLine(truncation: .byClipping)

        chevronIcon.imageScaling = .scaleNone
        chevronIcon.imageAlignment = .alignCenter

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor

        headerHit.addSubview(docIcon)
        headerHit.addSubview(titleLabel)
        headerHit.addSubview(metaLabel)
        headerHit.addSubview(chevronIcon)

        addSubview(headerHit)
        addSubview(divider)
        addSubview(bodyText.textView)
        layer?.addSublayer(dashedBorder)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyBackground() }
        }
        applyBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(message: ChatMessage, text: String, typography: MarkdownTypography,
                   linkRouter: TranscriptLinkRouter?, quoteReplyTarget: SurfaceState?) {
        self.message = message
        self.text = text
        self.expanded = message.userExpanded

        let firstNonEmpty = text.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        titleLabel.stringValue = firstNonEmpty
        let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
        metaLabel.stringValue = "共 \(lineCount) 行，\(text.count) 字"

        chevronIcon.image = waiSymbolImage(expanded ? "chevron.up" : "chevron.down", pointSize: 11, weight: .semibold)
        divider.isHidden = !expanded
        bodyText.textView.isHidden = !expanded
        if expanded {
            bodyText.configure(text: text, fontSize: 13, opacity: 0.9, typography: typography,
                               linkRouter: linkRouter, quoteReplyTarget: quoteReplyTarget)
        }
        applyBackground()
        needsLayout = true
    }

    func measureSize(maxWidth available: CGFloat) -> NSSize {
        let cardW = max(120, min(available, LongUserMessageCard.maxWidth))
        let headerH = headerHeight()
        if !expanded {
            return NSSize(width: cardW, height: headerH)
        }
        let bodySize = bodyText.measure(limit: max(1, cardW - 24), hug: false)
        return NSSize(width: cardW, height: headerH + 1 + 18 + bodySize.height)
    }

    private func headerHeight() -> CGFloat {
        ceil(titleLabel.fittedHeight) + 2 + ceil(metaLabel.fittedHeight) + 18
    }

    private func applyBackground() {
        let isPrivate = message?.isPrivateMessage == true
        let store = ThemeStore.shared
        let surfaceActive = !isPrivate && (store.active.slot(.userBubbleSurface)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isPrivate {
            layer?.backgroundColor = (hovering
                ? IncognitoInk.silver.withAlphaComponent(0.11)
                : IncognitoInk.userBubbleFill).cgColor
            layer?.borderColor = nil
            layer?.borderWidth = 0
        } else if surfaceActive {
            let tokens = store.active.tokens
            let fill = hovering
                ? tokens.userBubbleFill.withAlpha(min(1, tokens.userBubbleFill.a + 0.08))
                : tokens.userBubbleFill
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = tokens.userBubbleBorder.cgColor
            layer?.borderWidth = 1
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.15 : 0.12).cgColor
            layer?.borderColor = nil
            layer?.borderWidth = 0
        }
        CATransaction.commit()
        DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 12,
                                color: IncognitoInk.userBubbleBorder, visible: isPrivate)
        chevronIcon.contentTintColor = NSColor.white.withAlphaComponent(hovering ? 0.8 : 0.55)
    }

    override func layout() {
        super.layout()
        DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 12,
                                color: IncognitoInk.userBubbleBorder, visible: message?.isPrivateMessage == true)
        let w = bounds.width
        let hH = headerHeight()
        headerHit.frame = NSRect(x: 0, y: 0, width: w, height: hH)

        let iconW: CGFloat = 16
        docIcon.frame = NSRect(x: 12, y: floor((hH - 18) / 2), width: iconW, height: 18)
        let chevW: CGFloat = 14
        chevronIcon.frame = NSRect(x: w - 12 - chevW, y: floor((hH - 14) / 2), width: chevW, height: 14)

        let textX: CGFloat = 12 + iconW + 10
        let textW = max(1, w - textX - 12 - chevW - 8)
        let titleH = ceil(titleLabel.fittedHeight)
        let metaH = ceil(metaLabel.fittedHeight)
        titleLabel.frame = NSRect(x: textX, y: 9, width: textW, height: titleH)
        metaLabel.frame = NSRect(x: textX, y: 9 + titleH + 2, width: textW, height: metaH)

        if expanded {
            divider.frame = NSRect(x: 0, y: hH, width: w, height: 1)
            let bodyW = max(1, w - 24)
            let bodySize = bodyText.measure(limit: bodyW, hug: false)
            bodyText.textView.frame = NSRect(x: 12, y: hH + 1 + 9, width: bodyW, height: bodySize.height)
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
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        applyBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyBackground()
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard headerHit.frame.contains(p), let message else { return }
        message.userExpanded.toggle()
        onToggle?()
    }
}

// MARK: - 报错卡

@MainActor
final class TurnFailureCardNSView: FlippedNSView {
    private static let redColor = NSColor(red: 1, green: 0.54, blue: 0.5, alpha: 1)
    private static let fillColor = NSColor(red: 0.141, green: 0.141, blue: 0.149, alpha: 1)

    private let warnIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let rawBox = FlippedNSView()
    private let rawScroll = CappedTextScrollView()
    private let rawTextView = PlainSelectableText.makeTextView()
    private let rawCoordinator = PlainSelectableText.Coordinator()
    private let retryButton = TurnRetryNSButton()

    private var failure: TurnFailure?
    private var hasRetry = false
    private var paneWidth: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = Self.fillColor.cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        layer?.borderWidth = 1

        warnIcon.image = waiSymbolImage("exclamationmark.triangle", pointSize: 14, weight: .semibold)
        warnIcon.contentTintColor = Self.redColor
        warnIcon.imageScaling = .scaleNone
        warnIcon.imageAlignment = .alignCenter

        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        rawBox.wantsLayer = true
        rawBox.clipsToBounds = true
        rawBox.layer?.cornerRadius = 8
        rawBox.layer?.cornerCurve = .continuous
        rawBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor

        rawScroll.drawsBackground = false
        rawScroll.borderType = .noBorder
        rawScroll.hasHorizontalScroller = false
        rawScroll.hasVerticalScroller = true
        rawScroll.autohidesScrollers = true
        rawScroll.documentView = rawTextView
        rawScroll.textView = rawTextView
        rawScroll.verticalInset = 3
        rawBox.addSubview(rawScroll)

        addSubview(warnIcon)
        addSubview(titleLabel)
        addSubview(rawBox)
        addSubview(retryButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(failure: TurnFailure, paneWidth: CGFloat?, typography: MarkdownTypography,
                   quoteReplyTarget: SurfaceState?, retry: (() -> Void)?) {
        self.failure = failure
        self.paneWidth = paneWidth
        self.hasRetry = retry != nil
        titleLabel.stringValue = failure.title
        PlainSelectableText.applyDirect(
            text: failure.raw, fontSize: 11, opacity: 0.55, monospaced: true,
            verticalInset: 3, typography: typography, linkRouter: nil,
            quoteReplyTarget: quoteReplyTarget, to: rawTextView, coordinator: rawCoordinator
        )
        retryButton.isHidden = retry == nil
        retryButton.configure(retrying: failure.retrying, action: retry)
        setAccessibilityElement(true)
        setAccessibilityLabel(failure.title)
        needsLayout = true
    }

    func cardWidth(available: CGFloat) -> CGFloat {
        let cap = paneWidth.map { $0 / 3 } ?? TurnFailureCard.maxWidth
        return max(120, min(available, cap))
    }

    func measureSize(available: CGFloat) -> NSSize {
        let w = cardWidth(available: available)
        let rawH = measureRawHeight(innerWidth: max(1, w - 24 - 20))
        let h = 11 + 22 + 9 + (rawH + 10) + (hasRetry ? 8 + 24 + 10 : 12)
        return NSSize(width: w, height: ceil(h))
    }

    private func measureRawHeight(innerWidth: CGFloat) -> CGFloat {
        rawScroll.isMeasuring = true
        defer {
            rawScroll.isMeasuring = false
            rawScroll.fitDocument()
        }
        guard let fitted = PlainSelectableText.fit(rawTextView, limit: innerWidth, hug: false) else { return 20 }
        let full = fitted.height + 6
        let cap = ScrollingSelectableText.cappedHeight(rawTextView, maxLines: TurnFailureCard.rawLines)
            .map { $0 + 6 } ?? full
        return min(full, cap)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let innerW = max(1, w - 24)

        warnIcon.frame = NSRect(x: 12, y: 11 + 3, width: 16, height: 16)
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 12 + 16 + 8, y: 11 + floor((22 - titleH) / 2),
                                  width: max(1, innerW - 24), height: titleH)

        let rawInnerW = max(1, innerW - 20)
        let rawH = measureRawHeight(innerWidth: rawInnerW)
        let rawBoxY: CGFloat = 11 + 22 + 9
        let rawBoxH = rawH + 10
        rawBox.frame = NSRect(x: 12, y: rawBoxY, width: innerW, height: rawBoxH)
        rawScroll.frame = NSRect(x: 10, y: 5, width: rawInnerW, height: rawH)
        rawScroll.fitDocument()

        if hasRetry {
            let btnSize = retryButton.preferredSize
            retryButton.frame = NSRect(x: 12, y: rawBoxY + rawBoxH + 8, width: btnSize.width, height: 24)
        }
    }
}

@MainActor
private final class TurnRetryNSButton: FlippedNSView {
    private static let textColor = NSColor(red: 1, green: 0.6, blue: 0.565, alpha: 1)
    private static let fillColor = NSColor(red: 1, green: 0.37, blue: 0.33, alpha: 1)

    private let iconHolder = FlippedNSView()
    private let iconView = NSImageView()
    private let spinner = StepSpinnerNSView()
    private let label = NSTextField(labelWithString: "重试")
    private var retrying = false
    private var hovering = false
    private var action: (() -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        iconView.image = waiSymbolImage("arrow.clockwise", pointSize: 12, weight: .regular)
        iconView.contentTintColor = Self.textColor
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        iconHolder.addSubview(iconView)

        label.font = .systemFont(ofSize: 12)
        label.textColor = Self.textColor
        label.configureSingleLine(truncation: .byClipping)

        addSubview(iconHolder)
        addSubview(spinner)
        addSubview(label)
        applyAppearance()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredSize: NSSize {
        let iconW: CGFloat = retrying ? 9 : 13
        let w = 9 + iconW + 4 + label.fittedWidth + 9
        return NSSize(width: ceil(w), height: 24)
    }

    func configure(retrying: Bool, action: (() -> Void)?) {
        self.retrying = retrying
        self.action = action
        label.stringValue = retrying ? "正在重试" : "重试"
        setAccessibilityLabel(label.stringValue)
        iconHolder.isHidden = retrying
        spinner.isHidden = !retrying
        applyAppearance()
        needsLayout = true
    }

    private func applyAppearance() {
        let alpha: CGFloat = (hovering && !retrying) ? 0.28 : 0.18
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = Self.fillColor.withAlphaComponent(alpha).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let iconW: CGFloat = retrying ? 9 : 13
        if retrying {
            spinner.frame = NSRect(x: 9, y: floor((bounds.height - 9) / 2), width: 9, height: 9)
        } else {
            iconHolder.frame = NSRect(x: 9, y: floor((bounds.height - 14) / 2), width: 13, height: 14)
            iconView.frame = iconHolder.bounds
        }
        let lw = label.fittedWidth
        let lh = label.fittedHeight
        label.frame = NSRect(x: 9 + iconW + 4, y: floor((bounds.height - lh) / 2), width: lw, height: lh)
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
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        applyAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}

// MARK: - 消息底部操作栏(复制 / 反馈 / 放大查看 / 悬停时刻)

@MainActor
private final class TinyGlyphButton: FlippedNSView {
    private let iconView = NSImageView()
    private var symbolName: String
    private var restAlpha: CGFloat = 0.4
    private var hoverAlpha: CGFloat = 0.8
    private var activeAlpha: CGFloat = 0.85
    private var active = false
    private var hovering = false
    private var tracking: NSTrackingArea?
    var action: (() -> Void)?

    init(symbol: String, width: CGFloat, accessibilityLabel: String) {
        self.symbolName = symbol
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 16))
        clipsToBounds = true
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        updateSymbol()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setState(symbol: String, active: Bool) {
        self.symbolName = symbol
        self.active = active
        updateSymbol()
    }

    private func updateSymbol() {
        iconView.image = waiSymbolImage(symbolName, pointSize: 10.5, weight: .medium)
        let alpha = active ? activeAlpha : (hovering ? hoverAlpha : restAlpha)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(alpha)
    }

    override func layout() {
        super.layout()
        iconView.frame = bounds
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
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateSymbol()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateSymbol()
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}

@MainActor
final class MessageActionBarNSView: FlippedNSView {
    static let barHeight: CGFloat = 16

    private let userTimeLabel = NSTextField(labelWithString: "")
    private let copyButton = TinyGlyphButton(symbol: "square.on.square", width: 22, accessibilityLabel: "复制")
    private let thumbUpButton = TinyGlyphButton(symbol: "hand.thumbsup", width: 20, accessibilityLabel: "有用")
    private let thumbDownButton = TinyGlyphButton(symbol: "hand.thumbsdown", width: 20, accessibilityLabel: "没用")
    private let turnButton = TinyGlyphButton(symbol: "arrow.up.left.and.arrow.down.right", width: 22, accessibilityLabel: "放大查看本轮对话")
    private let replyTimeLabel = NSTextField(labelWithString: "")

    private var isUser = false
    private var copyText = ""
    private var feedbackIntent: String?
    private weak var message: ChatMessage?
    private var turn: TranscriptTurn?
    private var pickedThumb = 0
    private var copiedResetItem: DispatchWorkItem?
    private var actionsHitEnabled = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        for label in [userTimeLabel, replyTimeLabel] {
            label.font = .systemFont(ofSize: 10.5)
            label.textColor = NSColor.white.withAlphaComponent(0.4)
            label.configureSingleLine(truncation: .byClipping)
        }
        replyTimeLabel.alphaValue = 0

        copyButton.action = { [weak self] in self?.performCopy() }
        thumbUpButton.action = { [weak self] in self?.pickThumb(1) }
        thumbDownButton.action = { [weak self] in self?.pickThumb(-1) }
        turnButton.action = { [weak self] in
            guard let turn = self?.turn else { return }
            TurnViewerWindowController.shared.show(turn: turn)
        }

        addSubview(userTimeLabel)
        addSubview(copyButton)
        addSubview(thumbUpButton)
        addSubview(thumbDownButton)
        addSubview(turnButton)
        addSubview(replyTimeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        copiedResetItem?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard actionsHitEnabled else { return nil }
        return super.hitTest(point)
    }

    func configure(isUser: Bool, visibleText: String, message: ChatMessage, turn: TranscriptTurn?,
                   showTurnButton: Bool, actionsVisible: Bool) {
        if self.message !== message {
            pickedThumb = 0
            copiedResetItem?.cancel()
            copyButton.setState(symbol: "square.on.square", active: false)
        }
        self.isUser = isUser
        self.copyText = visibleText
        self.message = message
        self.turn = turn
        self.feedbackIntent = (!isUser && !visibleText.isEmpty) ? message.feedbackIntent : nil

        if isUser, let at = message.createdAt {
            userTimeLabel.stringValue = TranscriptTime.stamp(at)
            userTimeLabel.isHidden = false
        } else {
            userTimeLabel.isHidden = true
        }

        copyButton.isHidden = visibleText.isEmpty

        let showFeedback = feedbackIntent != nil
        thumbUpButton.isHidden = !showFeedback
        thumbDownButton.isHidden = !showFeedback
        if showFeedback { refreshThumbs() }

        turnButton.isHidden = !(showTurnButton && turn != nil)

        if !isUser, let label = TranscriptTime.replyLabel(createdAt: message.createdAt, finishedAt: message.finishedAt) {
            replyTimeLabel.stringValue = label
            replyTimeLabel.isHidden = false
        } else {
            replyTimeLabel.isHidden = true
        }

        setActionsVisible(actionsVisible, animated: false)
        needsLayout = true
    }

    func setActionsVisible(_ visible: Bool, animated: Bool) {
        actionsHitEnabled = visible
        let target: CGFloat = visible ? 1 : 0
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.animator().alphaValue = target
            }
        } else {
            alphaValue = target
        }
    }

    func hideForStreaming() {
        if actionsHitEnabled || alphaValue != 0 {
            setActionsVisible(false, animated: false)
        }
        if !replyTimeLabel.isHidden { replyTimeLabel.isHidden = true }
    }

    func setReplyHoverVisible(_ visible: Bool) {
        guard !replyTimeLabel.isHidden else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            replyTimeLabel.animator().alphaValue = visible ? 1 : 0
        }
    }

    var naturalWidth: CGFloat {
        var total: CGFloat = 3 // trailing or leading 3pt padding
        var hasItem = false
        func add(_ w: CGFloat) {
            if hasItem { total += 1 }
            total += w
            hasItem = true
        }
        if !userTimeLabel.isHidden { add(userTimeLabel.fittedWidth + 6) }
        if !copyButton.isHidden { add(22) }
        if !thumbUpButton.isHidden { add(40) }
        if !turnButton.isHidden { add(22) }
        if !replyTimeLabel.isHidden { add(6 + replyTimeLabel.fittedWidth) }
        return ceil(total)
    }

    private func performCopy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copyText, forType: .string)
        copyButton.setState(symbol: "checkmark", active: true)
        copiedResetItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.copyButton.setState(symbol: "square.on.square", active: false)
        }
        copiedResetItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: item)
    }

    private func pickThumb(_ value: Int) {
        guard let intent = feedbackIntent, let message else { return }
        pickedThumb = (pickedThumb == value) ? 0 : value
        refreshThumbs()
        FeedbackLog.record(thumb: pickedThumb, intent: intent, reply: copyText,
                           threadId: message.threadID, turnId: message.turnID)
    }

    private func refreshThumbs() {
        thumbUpButton.setState(symbol: pickedThumb == 1 ? "hand.thumbsup.fill" : "hand.thumbsup", active: pickedThumb == 1)
        thumbDownButton.setState(symbol: pickedThumb == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown", active: pickedThumb == -1)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        if isUser {
            var rightX = bounds.width - 3
            if !copyButton.isHidden {
                rightX -= 22
                copyButton.frame = NSRect(x: rightX, y: 0, width: 22, height: h)
                rightX -= 1
            }
            if !userTimeLabel.isHidden {
                let tw = userTimeLabel.fittedWidth
                let th = userTimeLabel.fittedHeight
                rightX -= (tw + 6)
                userTimeLabel.frame = NSRect(x: rightX, y: floor((h - th) / 2), width: tw, height: th)
            }
        } else {
            var x: CGFloat = 3
            if !copyButton.isHidden {
                copyButton.frame = NSRect(x: x, y: 0, width: 22, height: h)
                x += 22 + 1
            }
            if !thumbUpButton.isHidden {
                thumbUpButton.frame = NSRect(x: x, y: 0, width: 20, height: h)
                x += 20
                thumbDownButton.frame = NSRect(x: x, y: 0, width: 20, height: h)
                x += 20 + 1
            }
            if !turnButton.isHidden {
                turnButton.frame = NSRect(x: x, y: 0, width: 22, height: h)
                x += 22 + 1
            }
            if !replyTimeLabel.isHidden {
                let tw = replyTimeLabel.fittedWidth
                let th = replyTimeLabel.fittedHeight
                replyTimeLabel.frame = NSRect(x: x + 6, y: floor((h - th) / 2), width: tw, height: th)
            }
        }
    }
}

// MARK: - 统一纯 AppKit 消息行(取代 HostedTranscriptRow + MessageRow)

@MainActor
final class TranscriptMessageRowNSView: FlippedNSView {
    private var slotID: UUID
    private var message: ChatMessage
    private var turn: TranscriptTurn?
    private var dividerDate: Date?
    private var envSnapshot: TranscriptRowEnvSnapshot
    private var actionBridge: TranscriptActionBridge
    private var showsActions: Bool
    private var onHeightChange: ((UUID, CGFloat) -> Void)?

    // 可选子视图(按需惰性创建,保持每行子树最轻)
    private var dividerView: TranscriptTimeDividerNSView?
    private var compactionView: CompactionStatusNSView?
    private var memoryBoundaryView: MemoryBoundaryNSView?
    private var quoteView: QuotedReplyBlockNSView?
    private var userBubbleBg: FlippedNSView?
    private var userBubbleDashedBorder: CAShapeLayer?
    private var userPlainText: PlainTextController?
    private var longUserCard: LongUserMessageCardNSView?
    private var userBubbleCornerAccent: ThemeSlotNSView?
    private var markdownController: MarkdownTextController?
    private var liveStepsView: LiveStepsNSView?
    private var idleHeaderView: StepLaneHeaderNSView?
    private var trailingLaneView: StepLaneRowNSView?
    private var failureCardView: TurnFailureCardNSView?
    private var generatedImagesView: GeneratedImageTilesNSView?
    private var attachmentsView: BubbleAttachmentsNSView?
    private lazy var actionBar = MessageActionBarNSView()

    private var expandedLanes: Set<Int> = []
    private var expandedReceipts: Set<UUID> = []
    private var wasStreaming = false

    private var messageCancellable: AnyCancellable?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var refreshScheduled = false
    private var lastReportedHeight: CGFloat = 0
    private var lastMeasuredWidth: CGFloat = 0
    private var contentGeneration: UInt64 = 0
    private var committedLayout: (width: CGFloat, height: CGFloat, generation: UInt64)?

    // 悬停跟踪(用户消息 600ms 驻留操作区;助手消息仅切回复时刻 alpha)
    private var hoveringUser = false
    private var userHoverAreaRect: NSRect = .zero
    private var hoverTracking: NSTrackingArea?
    private var hoverTrackingDeferred = false
    private var hideUserActionsWork: DispatchWorkItem?

    init(slotID: UUID, message: ChatMessage, turn: TranscriptTurn?, dividerDate: Date?,
         envSnapshot: TranscriptRowEnvSnapshot, actionBridge: TranscriptActionBridge,
         showsActions: Bool = true,
         onHeightChange: @escaping (UUID, CGFloat) -> Void) {
        self.slotID = slotID
        self.message = message
        self.turn = turn
        self.dividerDate = dividerDate
        self.envSnapshot = envSnapshot
        self.actionBridge = actionBridge
        self.showsActions = showsActions
        self.onHeightChange = onHeightChange
        self.wasStreaming = message.isStreaming
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyBubbleTheme() }
        }
        bindMessage(message)
        syncContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        hideUserActionsWork?.cancel()
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    func update(message: ChatMessage, turn: TranscriptTurn?, dividerDate: Date?,
                envSnapshot: TranscriptRowEnvSnapshot, actionBridge: TranscriptActionBridge) {
        let messageChanged = self.message !== message
        self.message = message
        self.turn = turn
        self.dividerDate = dividerDate
        self.envSnapshot = envSnapshot
        self.actionBridge = actionBridge
        if messageChanged {
            expandedLanes.removeAll()
            expandedReceipts.removeAll()
            generatedImagesView?.reset()
            wasStreaming = message.isStreaming
            bindMessage(message)
        }
        syncContent()
        needsLayout = true
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let clampedW = max(1, width)
        lastMeasuredWidth = clampedW
        let h = performLayout(width: clampedW, commitFrames: true)
        committedLayout = (clampedW, h, contentGeneration)
        lastReportedHeight = h
        return h
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1 else { return }
        if let committed = committedLayout,
           abs(committed.width - bounds.width) < 0.5,
           abs(committed.height - bounds.height) < 0.5,
           committed.generation == contentGeneration {
            return
        }
        let h = performLayout(width: bounds.width, commitFrames: true)
        committedLayout = (bounds.width, h, contentGeneration)
        if abs(h - lastReportedHeight) > 0.5 {
            lastReportedHeight = h
            onHeightChange?(slotID, h)
        }
    }

    // MARK: - Message observation

    private func bindMessage(_ msg: ChatMessage) {
        // objectWillChange 在属性变更前触发,落到下一主队列循环再读新值并合并同帧多次改动。
        messageCancellable = msg.objectWillChange.sink { [weak self] _ in
            self?.scheduleRefresh()
        }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.handleMessageMutated()
        }
    }

    private func handleMessageMutated() {
        if wasStreaming && !message.isStreaming {
            expandedLanes.removeAll()
        }
        wasStreaming = message.isStreaming
        syncContent()
        let width = bounds.width > 1 ? bounds.width : lastMeasuredWidth
        guard width > 1 else { needsLayout = true; return }
        let newHeight = performLayout(width: width, commitFrames: true)
        committedLayout = (width, newHeight, contentGeneration)
        if abs(newHeight - lastReportedHeight) > 0.5 {
            lastReportedHeight = newHeight
            onHeightChange?(slotID, newHeight)
        }
    }

    private func handleChildHeightInvalidated() {
        contentGeneration &+= 1
        let width = bounds.width > 1 ? bounds.width : lastMeasuredWidth
        guard width > 1 else { needsLayout = true; return }
        let newHeight = performLayout(width: width, commitFrames: true)
        committedLayout = (width, newHeight, contentGeneration)
        if abs(newHeight - lastReportedHeight) > 0.5 {
            lastReportedHeight = newHeight
            onHeightChange?(slotID, newHeight)
        }
    }

    // MARK: - Content sync

    private func syncContent() {
        contentGeneration &+= 1
        if let dividerDate {
            let v = dividerView ?? {
                let d = TranscriptTimeDividerNSView()
                addSubview(d)
                dividerView = d
                return d
            }()
            v.isHidden = false
            v.configure(date: dividerDate)
        } else {
            dividerView?.isHidden = true
        }

        if message.pendingNotice {
            hideAllMessageViews()
            return
        }

        if let event = message.compactionEvent {
            hideAllMessageViews(keepCompaction: true)
            let v = compactionView ?? {
                let c = CompactionStatusNSView()
                addSubview(c)
                compactionView = c
                return c
            }()
            v.isHidden = false
            v.configure(event: event)
            return
        }
        compactionView?.isHidden = true

        if let boundary = message.memoryBoundary {
            hideAllMessageViews(keepMemoryBoundary: true)
            let v = memoryBoundaryView ?? {
                let m = MemoryBoundaryNSView()
                addSubview(m)
                memoryBoundaryView = m
                return m
            }()
            v.isHidden = false
            v.configure(event: boundary)
            return
        }
        memoryBoundaryView?.isHidden = true

        if message.role == .user {
            syncUserContent()
        } else {
            syncAssistantContent()
        }
    }

    private func hideAllMessageViews(keepCompaction: Bool = false, keepMemoryBoundary: Bool = false) {
        if !keepCompaction { compactionView?.isHidden = true }
        if !keepMemoryBoundary { memoryBoundaryView?.isHidden = true }
        quoteView?.isHidden = true
        userBubbleBg?.isHidden = true
        userPlainText?.textView.isHidden = true
        longUserCard?.isHidden = true
        removeUserBubbleCornerAccent()
        markdownController?.textView.isHidden = true
        liveStepsView?.isHidden = true
        idleHeaderView?.isHidden = true
        trailingLaneView?.isHidden = true
        failureCardView?.isHidden = true
        generatedImagesView?.isHidden = true
        attachmentsView?.isHidden = true
        actionBar.isHidden = true
    }

    private func applyBubbleTheme() {
        guard let bg = userBubbleBg else { return }
        let isPrivate = message.isPrivateMessage
        let store = ThemeStore.shared
        let surfaceActive = !isPrivate && (store.active.slot(.userBubbleSurface)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isPrivate {
            bg.layer?.backgroundColor = IncognitoInk.userBubbleFill.cgColor
            bg.layer?.borderColor = nil
            bg.layer?.borderWidth = 0
        } else if surfaceActive {
            bg.layer?.backgroundColor = store.active.tokens.userBubbleFill.cgColor
            bg.layer?.borderColor = store.active.tokens.userBubbleBorder.cgColor
            bg.layer?.borderWidth = 1
        } else {
            bg.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            bg.layer?.borderColor = nil
            bg.layer?.borderWidth = 0
        }
        CATransaction.commit()
        if isPrivate {
            let dashed = userBubbleDashedBorder ?? {
                let layer = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)
                bg.layer?.addSublayer(layer)
                userBubbleDashedBorder = layer
                return layer
            }()
            DashedBorderHelper.sync(dashed, in: bg.bounds, cornerRadius: 12,
                                    color: IncognitoInk.userBubbleBorder, visible: true)
        } else if let dashed = userBubbleDashedBorder {
            DashedBorderHelper.sync(dashed, in: bg.bounds, cornerRadius: 12, color: .clear, visible: false)
        }
    }

    private func ensureUserBubbleCornerAccent(above target: NSView) {
        let accent = userBubbleCornerAccent ?? {
            let view = ThemeSlotNSView(slotID: .userBubbleCornerAccent)
            userBubbleCornerAccent = view
            return view
        }()
        addSubview(accent, positioned: .above, relativeTo: target)
    }

    // 复用行切到非用户或无文本分支时必须移除，避免主题切换广播自动将其重新显示
    private func removeUserBubbleCornerAccent() {
        userBubbleCornerAccent?.removeFromSuperview()
        userBubbleCornerAccent = nil
    }

    private func syncUserContent() {
        markdownController?.textView.isHidden = true
        liveStepsView?.isHidden = true
        idleHeaderView?.isHidden = true
        trailingLaneView?.isHidden = true
        failureCardView?.isHidden = true
        generatedImagesView?.isHidden = true

        let quoted = ReplyQuote.split(message.text)
        let visibleText = quoted?.body ?? message.text
        let attachments = (message.imagePaths + message.filePaths).map { URL(fileURLWithPath: $0) }
        let hasContent = !visibleText.isEmpty || !attachments.isEmpty

        if let quote = quoted?.quote {
            let qv = quoteView ?? {
                let v = QuotedReplyBlockNSView()
                addSubview(v)
                quoteView = v
                return v
            }()
            qv.isHidden = false
            qv.configure(quote: quote)
        } else {
            quoteView?.isHidden = true
        }

        if LongUserMessageCard.isLong(visibleText) {
            userBubbleBg?.isHidden = true
            userPlainText?.textView.isHidden = true
            let card = longUserCard ?? {
                let c = LongUserMessageCardNSView()
                c.onToggle = { [weak self] in self?.handleMessageMutated() }
                addSubview(c)
                longUserCard = c
                return c
            }()
            card.isHidden = false
            card.configure(message: message, text: visibleText, typography: envSnapshot.typography,
                           linkRouter: envSnapshot.linkRouter, quoteReplyTarget: envSnapshot.quoteReplyTarget)
            if message.isPrivateMessage {
                removeUserBubbleCornerAccent()
            } else {
                ensureUserBubbleCornerAccent(above: card)
            }
        } else if !visibleText.isEmpty {
            longUserCard?.isHidden = true
            let bg = userBubbleBg ?? {
                let v = FlippedNSView()
                v.wantsLayer = true
                v.clipsToBounds = true
                v.layer?.cornerRadius = 12
                v.layer?.cornerCurve = .continuous
                v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
                addSubview(v)
                userBubbleBg = v
                return v
            }()
            bg.isHidden = false
            applyBubbleTheme()
            if message.isPrivateMessage {
                removeUserBubbleCornerAccent()
            } else {
                ensureUserBubbleCornerAccent(above: bg)
            }
            let pt = userPlainText ?? {
                let ctrl = PlainTextController()
                bg.addSubview(ctrl.textView)
                userPlainText = ctrl
                return ctrl
            }()
            pt.textView.isHidden = false
            pt.configure(text: visibleText, fontSize: 13, opacity: 0.9,
                         typography: envSnapshot.typography, linkRouter: envSnapshot.linkRouter,
                         quoteReplyTarget: envSnapshot.quoteReplyTarget)
        } else {
            longUserCard?.isHidden = true
            userBubbleBg?.isHidden = true
            userPlainText?.textView.isHidden = true
            removeUserBubbleCornerAccent()
        }

        syncAttachments(attachments)

        if showsActions {
            if actionBar.superview !== self { addSubview(actionBar) }
            actionBar.isHidden = false
            actionBar.configure(isUser: true, visibleText: visibleText, message: message, turn: turn,
                                showTurnButton: !envSnapshot.hasDesktopStepPresenter,
                                actionsVisible: hasContent && hoveringUser)
        } else {
            actionBar.isHidden = true
        }
    }

    private func syncAssistantContent() {
        quoteView?.isHidden = true
        userBubbleBg?.isHidden = true
        userPlainText?.textView.isHidden = true
        longUserCard?.isHidden = true
        removeUserBubbleCornerAccent()

        let media = GeneratedImageMedia.partition(for: message)
        let generatedTiles = media.tiles
        let attachments = media.attachments
        let stepPresenter: ((AgentStep) -> Void)? = envSnapshot.hasDesktopStepPresenter
            ? { [weak bridge = actionBridge] step in bridge?.desktopStepPresenter?(step) }
            : nil

        let aligned = message.segmentsAligned
        let sealed = aligned ? message.sealedSegments : []
        let tail = aligned ? message.streamingTail : message.text
        let batches = aligned ? message.stepBatches : []
        let trailing = aligned ? Array(message.trailingBatch) : message.steps
        let allLanes = Set(0...max(sealed.count, 1))
        let open = SegmentedReplyView.forceExpandForSnapshot ? allLanes : expandedLanes
        let openReceipts = SegmentedReplyView.forceExpandForSnapshot ? Set(message.receipts.map(\.id)) : expandedReceipts

        // Skip full-message sanitize while streaming; derive emptiness from tail + cached sealed segments.
        let displayTail = AssistantTextSanitizer.displayText(tail)
        let fullVisibleText: String? = message.isStreaming
            ? nil
            : (aligned ? AssistantTextSanitizer.displayText(message.text) : displayTail)
        let hasVisibleText: Bool = if let fullVisibleText {
            !fullVisibleText.isEmpty
        } else if aligned {
            !displayTail.isEmpty || sealed.contains { !SegmentedReplyView.sanitizedSegment($0).isEmpty }
        } else {
            !displayTail.isEmpty
        }

        if hasVisibleText || !message.receipts.isEmpty {
            let finishedBatch: MarkdownStepLaneSpec? = aligned && message.isStreaming && message.liveSteps.isEmpty
                ? MarkdownStepLaneSpec(laneIndex: sealed.count, steps: trailing,
                                       expanded: !trailing.isEmpty && open.contains(sealed.count),
                                       live: StepLaneLive(mode: .idle(displayTail.isEmpty ? "思考中…" : "回复中…"),
                                                          session: envSnapshot.liveTurnSession))
                : nil
            let chunks = message.isStreaming ? StreamingTailChunker.chunks(displayTail) : [displayTail]
            let stableItems = SegmentedReplyView.items(
                sealed: sealed, batches: batches, expanded: open,
                receipts: message.receipts, openReceipts: openReceipts,
                finishedBatch: finishedBatch
            ) + chunks.dropLast().map { MarkdownSegmentComposer.Item.text($0) }

            let md = markdownController ?? {
                let ctrl = MarkdownTextController()
                ctrl.onNeedsHeightUpdate = { [weak self] in self?.handleChildHeightInvalidated() }
                addSubview(ctrl.textView)
                markdownController = ctrl
                return ctrl
            }()
            md.textView.isHidden = false
            md.update(MarkdownTextController.Input(
                stable: stableItems,
                tail: chunks.last ?? "",
                isStreaming: message.isStreaming,
                typography: envSnapshot.typography,
                linkRouter: envSnapshot.linkRouter,
                quoteReplyTarget: envSnapshot.quoteReplyTarget,
                desktopStepPresenter: stepPresenter,
                onLaneToggle: { [weak self] idx in self?.toggleLane(idx) },
                onReceiptToggle: { [weak self] id in self?.toggleReceipt(id) }
            ))

            if message.isStreaming, !message.liveSteps.isEmpty {
                idleHeaderView?.isHidden = true
                let live = ensureLiveStepsView()
                live.isHidden = false
                live.configure(steps: Array(message.liveSteps),
                               desktop: envSnapshot.liveStepsExpanded,
                               session: envSnapshot.liveTurnSession,
                               desktopStepPresenter: stepPresenter)
            } else if message.isStreaming, !aligned {
                liveStepsView?.isHidden = true
                let idle = ensureIdleHeaderView()
                idle.isHidden = false
                idle.configure(steps: [], expanded: false,
                               live: StepLaneLive(mode: .idle(displayTail.isEmpty ? "思考中…" : "回复中…"),
                                                  session: envSnapshot.liveTurnSession),
                               chevronProgress: 0, onToggle: nil)
            } else {
                liveStepsView?.isHidden = true
                idleHeaderView?.isHidden = true
            }

            if !message.isStreaming, !trailing.isEmpty {
                let laneIndex = sealed.count
                let isOpen = open.contains(laneIndex)
                let lane = ensureTrailingLaneView()
                lane.isHidden = false
                lane.configure(steps: trailing, expanded: isOpen, live: nil,
                               progress: isOpen ? 1 : 0, followsLatest: false,
                               desktopStepPresenter: stepPresenter,
                               onToggle: { [weak self] in self?.toggleLane(laneIndex) })
            } else {
                trailingLaneView?.isHidden = true
            }
        } else {
            markdownController?.textView.isHidden = true
            if message.isStreaming, !message.liveSteps.isEmpty {
                idleHeaderView?.isHidden = true
                trailingLaneView?.isHidden = true
                let live = ensureLiveStepsView()
                live.isHidden = false
                live.configure(steps: Array(message.liveSteps),
                               desktop: envSnapshot.liveStepsExpanded,
                               session: envSnapshot.liveTurnSession,
                               desktopStepPresenter: stepPresenter)
            } else if !message.isStreaming, !message.steps.isEmpty {
                liveStepsView?.isHidden = true
                idleHeaderView?.isHidden = true
                let isOpen = open.contains(0)
                let lane = ensureTrailingLaneView()
                lane.isHidden = false
                lane.configure(steps: message.steps, expanded: isOpen, live: nil,
                               progress: isOpen ? 1 : 0, followsLatest: false,
                               desktopStepPresenter: stepPresenter,
                               onToggle: { [weak self] in self?.toggleLane(0) })
            } else if attachments.isEmpty, generatedTiles.isEmpty, message.isStreaming {
                liveStepsView?.isHidden = true
                trailingLaneView?.isHidden = true
                let idle = ensureIdleHeaderView()
                idle.isHidden = false
                idle.configure(steps: [], expanded: false,
                               live: StepLaneLive(mode: .idle("思考中…"), session: envSnapshot.liveTurnSession),
                               chevronProgress: 0, onToggle: nil)
            } else {
                liveStepsView?.isHidden = true
                idleHeaderView?.isHidden = true
                trailingLaneView?.isHidden = true
            }
        }

        if let failure = message.turnError {
            let card = failureCardView ?? {
                let v = TurnFailureCardNSView()
                addSubview(v)
                failureCardView = v
                return v
            }()
            card.isHidden = false
            let msgID = message.id
            let retryClosure: (() -> Void)? = (failure.canRetry && envSnapshot.hasTurnRetry)
                ? { [weak bridge = actionBridge] in bridge?.turnRetry?(msgID) }
                : nil
            card.configure(failure: failure, paneWidth: envSnapshot.conversationPaneWidth,
                           typography: envSnapshot.typography,
                           quoteReplyTarget: envSnapshot.quoteReplyTarget,
                           retry: retryClosure)
        } else {
            failureCardView?.isHidden = true
        }

        syncGeneratedImages(generatedTiles)
        syncAttachments(attachments)

        if showsActions {
            if actionBar.superview !== self { addSubview(actionBar) }
            actionBar.isHidden = false
            if message.isStreaming {
                actionBar.hideForStreaming()
            } else {
                let visibleText = fullVisibleText ?? ""
                let hasContent = !visibleText.isEmpty || !attachments.isEmpty || !generatedTiles.isEmpty
                actionBar.configure(isUser: false, visibleText: visibleText, message: message, turn: turn,
                                    showTurnButton: !envSnapshot.hasDesktopStepPresenter,
                                    actionsVisible: hasContent)
            }
        } else {
            actionBar.isHidden = true
        }
    }

    private func ensureLiveStepsView() -> LiveStepsNSView {
        if let v = liveStepsView { return v }
        let v = LiveStepsNSView()
        v.onHeightChanged = { [weak self] in self?.handleChildHeightInvalidated() }
        addSubview(v)
        liveStepsView = v
        return v
    }

    private func ensureIdleHeaderView() -> StepLaneHeaderNSView {
        if let v = idleHeaderView { return v }
        let v = StepLaneHeaderNSView()
        addSubview(v)
        idleHeaderView = v
        return v
    }

    private func ensureTrailingLaneView() -> StepLaneRowNSView {
        if let v = trailingLaneView { return v }
        let v = StepLaneRowNSView()
        addSubview(v)
        trailingLaneView = v
        return v
    }

    private func syncGeneratedImages(_ items: [GeneratedImageTileItem]) {
        if items.isEmpty {
            generatedImagesView?.isHidden = true
        } else {
            let v = generatedImagesView ?? {
                let g = GeneratedImageTilesNSView()
                addSubview(g)
                generatedImagesView = g
                return g
            }()
            v.isHidden = false
            v.configure(items: items)
        }
    }

    private func syncAttachments(_ urls: [URL]) {
        if urls.isEmpty {
            attachmentsView?.isHidden = true
        } else {
            let v = attachmentsView ?? {
                let a = BubbleAttachmentsNSView()
                addSubview(a)
                attachmentsView = a
                return a
            }()
            v.isHidden = false
            v.configure(urls: urls)
        }
    }

    private func toggleLane(_ index: Int) {
        if !expandedLanes.insert(index).inserted { expandedLanes.remove(index) }
        syncContent()
        handleChildHeightInvalidated()
    }

    private func toggleReceipt(_ id: UUID) {
        if !expandedReceipts.insert(id).inserted { expandedReceipts.remove(id) }
        syncContent()
        handleChildHeightInvalidated()
    }

    // MARK: - Layout & Height Measurement

    private func performLayout(width: CGFloat, commitFrames: Bool) -> CGFloat {
        var y: CGFloat = 0

        if let dv = dividerView, !dv.isHidden {
            let dh = dv.measureHeight(width: width)
            if commitFrames { dv.frame = NSRect(x: 0, y: y, width: width, height: dh) }
            y += dh + 6
        }

        if message.pendingNotice {
            return max(1, ceil(y))
        }

        if let cv = compactionView, !cv.isHidden {
            let ch = cv.measureHeight(width: width)
            if commitFrames { cv.frame = NSRect(x: 0, y: y, width: width, height: ch) }
            return max(1, ceil(y + ch))
        }

        if let mv = memoryBoundaryView, !mv.isHidden {
            let mh = mv.measureHeight(width: width)
            if commitFrames { mv.frame = NSRect(x: 0, y: y, width: width, height: mh) }
            return max(1, ceil(y + mh))
        }

        if message.role == .user {
            return layoutUser(width: width, startY: y, commitFrames: commitFrames)
        } else {
            return layoutAssistant(width: width, startY: y, commitFrames: commitFrames)
        }
    }

    private func layoutUser(width: CGFloat, startY: CGFloat, commitFrames: Bool) -> CGFloat {
        let cap = max(1, min(width - UserBubbleLayout.minLeading, width * UserBubbleLayout.fraction))
        var y = startY
        var columnWidth: CGFloat = 0
        var hasAbove = false

        if let qv = quoteView, !qv.isHidden {
            let qs = qv.measureSize(maxWidth: cap)
            if commitFrames { qv.frame = NSRect(x: width - qs.width, y: y, width: qs.width, height: qs.height) }
            y += qs.height + 5
            columnWidth = max(columnWidth, qs.width)
            hasAbove = true
        }

        if let card = longUserCard, !card.isHidden {
            if hasAbove { y += 1 }
            let cs = card.measureSize(maxWidth: cap)
            if commitFrames {
                let cardFrame = NSRect(x: width - cs.width, y: y, width: cs.width, height: cs.height)
                card.frame = cardFrame
                userBubbleCornerAccent?.frame = cardFrame
            }
            y += cs.height
            columnWidth = max(columnWidth, cs.width)
            hasAbove = true
        } else if let bg = userBubbleBg, !bg.isHidden, let pt = userPlainText {
            if hasAbove { y += 1 }
            let textSize = pt.measure(limit: max(1, cap - 20), hug: true)
            let bubbleW = min(cap, textSize.width + 20)
            let bubbleH = textSize.height + 14
            if commitFrames {
                let bubbleFrame = NSRect(x: width - bubbleW, y: y, width: bubbleW, height: bubbleH)
                bg.frame = bubbleFrame
                if let dashed = userBubbleDashedBorder {
                    DashedBorderHelper.sync(dashed, in: bg.bounds, cornerRadius: 12,
                                            color: IncognitoInk.userBubbleBorder, visible: message.isPrivateMessage)
                }
                userBubbleCornerAccent?.frame = bubbleFrame
                pt.textView.frame = NSRect(x: 10, y: 7, width: textSize.width, height: textSize.height)
            }
            y += bubbleH
            columnWidth = max(columnWidth, bubbleW)
            hasAbove = true
        }

        if let av = attachmentsView, !av.isHidden {
            if hasAbove { y += 1 }
            y += 5
            let aSize = av.preferredSize(maxWidth: cap)
            if commitFrames { av.frame = NSRect(x: width - aSize.width, y: y, width: aSize.width, height: aSize.height) }
            y += aSize.height
            columnWidth = max(columnWidth, aSize.width)
            hasAbove = true
        }

        if !actionBar.isHidden {
            if hasAbove { y += 1 }
            let barW = min(cap, max(columnWidth, actionBar.naturalWidth))
            if commitFrames {
                actionBar.frame = NSRect(x: width - barW, y: y, width: barW, height: MessageActionBarNSView.barHeight)
            }
            y += MessageActionBarNSView.barHeight
            columnWidth = max(columnWidth, barW)
        }

        let hoverRect = NSRect(x: max(0, width - columnWidth), y: startY,
                               width: columnWidth, height: max(0, y - startY))
        if commitFrames && userHoverAreaRect != hoverRect {
            userHoverAreaRect = hoverRect
            rebuildHoverTracking()
        }
        return max(1, ceil(y))
    }

    private func layoutAssistant(width: CGFloat, startY: CGFloat, commitFrames: Bool) -> CGFloat {
        let innerX: CGFloat = 10
        let innerW = max(1, width - 20)
        var y = startY + 7
        var hasBubbleChild = false

        func addGap(_ gap: CGFloat) {
            if hasBubbleChild { y += gap }
        }

        if let md = markdownController, !md.textView.isHidden {
            let mh = md.layout(width: innerW)
            if commitFrames { md.textView.frame = NSRect(x: innerX, y: y, width: innerW, height: mh) }
            y += mh
            hasBubbleChild = true
        }

        if let live = liveStepsView, !live.isHidden {
            addGap(7)
            let lh = live.preferredHeight
            if commitFrames { live.frame = NSRect(x: innerX, y: y, width: innerW, height: lh) }
            y += lh
            hasBubbleChild = true
        }

        if let idle = idleHeaderView, !idle.isHidden {
            addGap(7)
            let ih = MarkdownStepLaneSpec.summaryRow
            if commitFrames { idle.frame = NSRect(x: innerX, y: y, width: innerW, height: ih) }
            y += ih
            hasBubbleChild = true
        }

        if let lane = trailingLaneView, !lane.isHidden {
            addGap(7)
            let lh = lane.preferredHeight
            if commitFrames { lane.frame = NSRect(x: innerX, y: y, width: innerW, height: lh) }
            y += lh
            hasBubbleChild = true
        }

        if let gv = generatedImagesView, !gv.isHidden {
            addGap(8)
            let gSize = gv.preferredSize(maxWidth: innerW)
            if commitFrames { gv.frame = NSRect(x: innerX, y: y, width: gSize.width, height: gSize.height) }
            y += gSize.height
            hasBubbleChild = true
        }

        if let card = failureCardView, !card.isHidden {
            addGap(7)
            y += 2
            let cs = card.measureSize(available: innerW)
            if commitFrames { card.frame = NSRect(x: innerX, y: y, width: cs.width, height: cs.height) }
            y += cs.height
            hasBubbleChild = true
        }

        if let av = attachmentsView, !av.isHidden {
            addGap(7)
            let aSize = av.preferredSize(maxWidth: innerW)
            if commitFrames { av.frame = NSRect(x: innerX, y: y, width: aSize.width, height: aSize.height) }
            y += aSize.height
            hasBubbleChild = true
        }

        y += 7 // bottom bubble padding

        if showsActions, !actionBar.isHidden {
            y += 1
            if commitFrames {
                actionBar.frame = NSRect(x: 0, y: y, width: width, height: MessageActionBarNSView.barHeight)
            }
            y += MessageActionBarNSView.barHeight
        }

        let hoverRect = NSRect(x: 0, y: startY, width: width, height: max(0, y - startY))
        if commitFrames {
            if message.isStreaming {
                if userHoverAreaRect != hoverRect {
                    userHoverAreaRect = hoverRect
                    hoverTrackingDeferred = true
                }
            } else if userHoverAreaRect != hoverRect || hoverTrackingDeferred {
                userHoverAreaRect = hoverRect
                hoverTrackingDeferred = false
                rebuildHoverTracking()
            }
        }
        return max(1, ceil(y))
    }

    // MARK: - Hover tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if message.isStreaming {
            hoverTrackingDeferred = true
            return
        }
        if let hoverTracking, hoverTracking.rect == userHoverAreaRect { return }
        rebuildHoverTracking()
    }

    private func rebuildHoverTracking() {
        hoverTrackingDeferred = false
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        guard !userHoverAreaRect.isEmpty else {
            hoverTracking = nil
            return
        }
        let area = NSTrackingArea(rect: userHoverAreaRect,
                                  options: [.mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        if message.role == .user {
            hideUserActionsWork?.cancel()
            hideUserActionsWork = nil
            if !hoveringUser {
                hoveringUser = true
                let quoted = ReplyQuote.split(message.text)
                let visibleText = quoted?.body ?? message.text
                let hasContent = !visibleText.isEmpty || !message.imagePaths.isEmpty || !message.filePaths.isEmpty
                actionBar.setActionsVisible(hasContent, animated: true)
            }
        } else {
            actionBar.setReplyHoverVisible(true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if message.role == .user {
            hideUserActionsWork?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoveringUser = false
                self.actionBar.setActionsVisible(false, animated: true)
            }
            hideUserActionsWork = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
        } else {
            actionBar.setReplyHoverVisible(false)
        }
    }
}
