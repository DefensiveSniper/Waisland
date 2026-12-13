import AppKit
import QuartzCore

/// 科研工作区 Pantone 松石青与画布色板，与 WaiNSInk 四态语义色独立并存。
enum ResearchInk {
    // Pantone 321 C / 318 C / 323 C / 7534 C
    static let teal321 = NSColor(srgbRed: 0x00 / 255, green: 0x8C / 255, blue: 0x95 / 255, alpha: 1)
    static let teal318 = NSColor(srgbRed: 0x88 / 255, green: 0xDB / 255, blue: 0xDF / 255, alpha: 1)
    static let teal323 = NSColor(srgbRed: 0x00 / 255, green: 0x5F / 255, blue: 0x61 / 255, alpha: 1)
    static let paper7534 = NSColor(srgbRed: 0xD4 / 255, green: 0xCF / 255, blue: 0xC7 / 255, alpha: 1)

    static let tint = teal321.withAlphaComponent(0.14)
    static let tintHover = teal321.withAlphaComponent(0.20)
    static let line = teal318.withAlphaComponent(0.32)

    static let canvasBg = NSColor.black.withAlphaComponent(0.22)
    static let nodeSurface = NSColor(srgbRed: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255, alpha: 1)
    static let stageCard = NSColor(srgbRed: 0x20 / 255, green: 0x21 / 255, blue: 0x23 / 255, alpha: 1)
    static let stageCardActive = NSColor(srgbRed: 0x23 / 255, green: 0x26 / 255, blue: 0x28 / 255, alpha: 1)
    static let stageCardBorder = NSColor.white.withAlphaComponent(0.085)

    static let textPrimary = NSColor.white.withAlphaComponent(0.92)
    static let textSecondary = NSColor.white.withAlphaComponent(0.58)
    static let textMuted = NSColor.white.withAlphaComponent(0.42)
    static let hairline = NSColor.white.withAlphaComponent(0.075)
    static let hairlineStrong = NSColor.white.withAlphaComponent(0.13)

    static let runningText = NSColor(srgbRed: 0x7B / 255, green: 0xB7 / 255, blue: 0xEE / 255, alpha: 1)
    static let runningRing = NSColor(srgbRed: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 0.32)
    static let waitingText = NSColor(srgbRed: 0xFF / 255, green: 0xC6 / 255, blue: 0x5C / 255, alpha: 1)
    static let doneText = NSColor(srgbRed: 0x73 / 255, green: 0xE2 / 255, blue: 0xA8 / 255, alpha: 1)
    static let danger = NSColor(srgbRed: 0xFF / 255, green: 0x58 / 255, blue: 0x5D / 255, alpha: 1)

    static func color(for state: ResearchWorkerState) -> NSColor {
        switch state {
        case .working: return WaiNSInk.running
        case .background: return WaiNSInk.waiting
        case .done: return WaiNSInk.done
        case .failed: return danger
        case .waiting: return WaiNSInk.mute
        }
    }

    static func textColor(for state: ResearchWorkerState) -> NSColor {
        switch state {
        case .working: return runningText
        case .background: return waitingText
        case .done: return doneText
        case .failed: return danger
        case .waiting: return textMuted
        }
    }

    static func dotState(for state: ResearchWorkerState) -> SessionDotState {
        switch state {
        case .working: return .running
        case .background: return .waiting
        case .done: return .unreadDone
        case .waiting, .failed: return .idle
        }
    }

    static func label(for state: ResearchWorkerState) -> String {
        switch state {
        case .working: return "working"
        case .background: return "background"
        case .done: return "done"
        case .failed: return "failed"
        case .waiting: return "waiting"
        }
    }
}

/// 科研节点与表格复用的原生状态圆点，working 态呼吸并遵守 ReduceMotion。
@MainActor
final class ResearchStatusDotNSView: WaiAnimatedNSView {
    private var dotColor: NSColor
    private var dotSize: CGFloat
    private var breathing: Bool
    private var glowing: Bool
    private let dotLayer = CALayer()
    private var animating = false

    init(color: NSColor = WaiNSInk.mute, size: CGFloat = 6, breathing: Bool = false, glowing: Bool = false) {
        self.dotColor = color
        self.dotSize = size
        self.breathing = breathing
        self.glowing = glowing
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        dotLayer.masksToBounds = false
        layer?.addSublayer(dotLayer)
        applyAppearance()
    }

    convenience init(workerState: ResearchWorkerState, size: CGFloat = 6) {
        self.init(
            color: ResearchInk.color(for: workerState),
            size: size,
            breathing: workerState == .working,
            glowing: workerState == .working || workerState == .background
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: dotSize, height: dotSize) }

    func configure(workerState: ResearchWorkerState, size: CGFloat = 6) {
        configure(
            color: ResearchInk.color(for: workerState),
            size: size,
            breathing: workerState == .working,
            glowing: workerState == .working || workerState == .background
        )
    }

    func configure(color: NSColor, size: CGFloat = 6, breathing: Bool = false, glowing: Bool = false) {
        dotColor = color
        dotSize = size
        self.breathing = breathing
        self.glowing = glowing
        applyAppearance()
        syncAnimation()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = CGRect(x: (bounds.width - dotSize) / 2, y: (bounds.height - dotSize) / 2,
                          width: dotSize, height: dotSize)
        dotLayer.frame = rect
        dotLayer.cornerRadius = dotSize / 2
        dotLayer.shadowPath = glowing ? CGPath(ellipseIn: CGRect(origin: .zero, size: rect.size), transform: nil) : nil
        CATransaction.commit()
    }

    override func visibilityDidChange() {
        syncAnimation()
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.backgroundColor = dotColor.cgColor
        dotLayer.cornerRadius = dotSize / 2
        if glowing {
            dotLayer.shadowColor = dotColor.cgColor
            dotLayer.shadowOpacity = 0.72
            dotLayer.shadowRadius = 2.5
            dotLayer.shadowOffset = .zero
        } else {
            dotLayer.shadowOpacity = 0
            dotLayer.shadowPath = nil
        }
        CATransaction.commit()
    }

    private func syncAnimation() {
        let shouldAnimate = breathing && isEffectivelyVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            if animating {
                dotLayer.removeAnimation(forKey: "breathe")
                animating = false
            }
            return
        }
        guard !animating else { return }
        animating = true
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.42
        anim.duration = 0.8
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        dotLayer.add(anim, forKey: "breathe")
    }
}

/// 顶栏左侧下划线标签项（Overview / Board / Members）。
@MainActor
final class ResearchHeaderTabNSView: FlippedNSView {
    var onSelect: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let underlineLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var isSelected = false

    init(title: String, count: Int? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        titleLabel.configureSingleLine()
        addSubview(titleLabel)

        countLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = ResearchInk.textMuted
        countLabel.configureSingleLine()
        countLabel.isHidden = count == nil
        if let count { countLabel.stringValue = "\(count)" }
        addSubview(countLabel)

        underlineLayer.backgroundColor = ResearchInk.teal318.cgColor
        underlineLayer.cornerRadius = 1
        underlineLayer.isHidden = true
        layer?.addSublayer(underlineLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func configure(selected: Bool, count: Int? = nil) {
        let changed = isSelected != selected
        isSelected = selected
        if let count {
            let text = "\(count)"
            if countLabel.stringValue != text || countLabel.isHidden {
                countLabel.stringValue = text
                countLabel.isHidden = false
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
        } else if !countLabel.isHidden {
            countLabel.isHidden = true
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
        if changed { updateAppearance() }
    }

    var preferredWidth: CGFloat {
        let tw = titleLabel.fittedWidth
        let cw: CGFloat = countLabel.isHidden ? 0 : (6 + countLabel.fittedWidth)
        return ceil(tw + cw + 8)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let tw = titleLabel.fittedWidth
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 4, y: floor((h - th) / 2), width: tw, height: th)
        if !countLabel.isHidden {
            let cw = countLabel.fittedWidth
            let ch = countLabel.fittedHeight
            countLabel.frame = NSRect(x: titleLabel.frame.maxX + 6, y: floor((h - ch) / 2) + 0.5, width: cw, height: ch)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underlineLayer.frame = NSRect(x: 0, y: h - 2, width: bounds.width, height: 2)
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
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onSelect?()
        }
    }

    private func updateAppearance() {
        titleLabel.textColor = (isSelected || hovering) ? ResearchInk.textPrimary : ResearchInk.textSecondary
        titleLabel.font = .systemFont(ofSize: 14, weight: isSelected ? .semibold : .medium)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underlineLayer.isHidden = !isSelected
        CATransaction.commit()
    }
}

/// 可点击的松石青等宽文档/成员引用链接（悬停显示下划线）。
@MainActor
final class ResearchLinkButtonNSView: FlippedNSView {
    var action: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let rawText: String
    private let linkColor: NSColor
    private let fontSize: CGFloat
    private let weight: NSFont.Weight
    private var tracking: NSTrackingArea?
    private var hovering = false

    init(title: String, color: NSColor = ResearchInk.teal318, fontSize: CGFloat = 12.5,
         weight: NSFont.Weight = .regular, action: (() -> Void)? = nil) {
        self.rawText = title
        self.linkColor = color
        self.fontSize = fontSize
        self.weight = weight
        self.action = action
        super.init(frame: .zero)
        label.configureSingleLine(truncation: .byTruncatingMiddle)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.link)
        setAccessibilityLabel(title)
        applyText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth, height: max(22, label.fittedHeight))
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 0, y: floor((bounds.height - lh) / 2), width: bounds.width, height: lh)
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
        applyText()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyText()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            action?()
        }
    }

    private func applyText() {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: linkColor,
        ]
        if hovering {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        label.attributedStringValue = NSAttributedString(string: rawText, attributes: attrs)
    }
}
