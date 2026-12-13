import AppKit
import QuartzCore

// MARK: - 颜色令牌（与 DeskInk / RightPanelInk / WaiInk 像素一致）

enum WaiNSInk {
    static let running = NSColor(srgbRed: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255, alpha: 1)
    static let waiting = NSColor(srgbRed: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255, alpha: 1)
    static let done    = NSColor(srgbRed: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255, alpha: 1)
    static let standby = NSColor(srgbRed: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255, alpha: 1)
    static let mute    = NSColor(srgbRed: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255, alpha: 1)

    static func of(_ state: SessionDotState) -> NSColor {
        switch state {
        case .running:    return running
        case .waiting:    return waiting
        case .unreadDone: return done
        case .idle:       return standby
        case .dormant:    return standby
        }
    }
}

enum DeskNSInk {
    static let window    = NSColor(srgbRed: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255, alpha: 1)
    static let sidebar   = NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)
    static let hairline  = NSColor.white.withAlphaComponent(0.08)
    static let hover     = NSColor.white.withAlphaComponent(0.05)
    static let selection = NSColor.white.withAlphaComponent(0.10)
    static let highlight = NSColor(srgbRed: 0x2F / 255, green: 0x6F / 255, blue: 0xD0 / 255, alpha: 1)
    static let danger    = NSColor(srgbRed: 0xFF / 255, green: 0x5F / 255, blue: 0x57 / 255, alpha: 1)
}

enum RightPanelNSInk {
    static let panel         = NSColor(srgbRed: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255, alpha: 1)
    static let code          = NSColor(srgbRed: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 1)
    static let web           = WaiNSInk.done
    static let hairline      = NSColor.white.withAlphaComponent(0.08)
    static let softHairline  = NSColor.white.withAlphaComponent(0.06)
    static let text          = NSColor.white.withAlphaComponent(0.88)
    static let secondaryText = NSColor.white.withAlphaComponent(0.64)
    static let pathText      = NSColor.white.withAlphaComponent(0.60)
    static let tertiaryText  = NSColor.white.withAlphaComponent(0.56)
    static let icon          = NSColor.white.withAlphaComponent(0.72)
    static let disabledIcon  = NSColor.white.withAlphaComponent(0.32)
    static let selectedTab   = NSColor.white.withAlphaComponent(0.08)
    static let hoverFill     = NSColor.white.withAlphaComponent(0.06)
    static let fieldFill     = NSColor.black.withAlphaComponent(0.30)
    static let fieldBorder   = NSColor.white.withAlphaComponent(0.12)
    static let findBarBg     = NSColor(srgbRed: 0x20 / 255, green: 0x20 / 255, blue: 0x20 / 255, alpha: 1)
}

// MARK: - 基础容器

/// 统一左上原点的 AppKit 视图基类。
class FlippedNSView: NSView {
    override var isFlipped: Bool { true }
}

/// 感知隐藏与窗口遮挡的动画视图基类，不可见时通知子类停表或停动画。
@MainActor
class WaiAnimatedNSView: FlippedNSView {
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

    var isEffectivelyVisible: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { visibilityDidChange() } }
    }

    override func viewDidHide() {
        super.viewDidHide()
        visibilityDidChange()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityDidChange()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        visibilityDidChange()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibilityDidChange() }
            }
        }
        visibilityDidChange()
    }

    deinit {
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func visibilityDidChange() {}
}

/// 面板与文件树横移收展期间屏蔽悬停进入，防止静止光标把滑过的控件扫成悬停态；
/// 动画落定后按当前光标真实命中位置统一校准。
@MainActor
enum WaiHoverGate {
    private static var depth = 0
    private static var observers: [ObjectIdentifier: () -> Void] = [:]

    static var isSuppressed: Bool { depth > 0 }

    static func begin() {
        depth += 1
        if depth == 1 { notifyAll() }
    }

    static func end() {
        guard depth > 0 else { return }
        depth -= 1
        if depth == 0 { notifyAll() }
    }

    static func register(_ owner: AnyObject, reconcile: @escaping () -> Void) {
        observers[ObjectIdentifier(owner)] = reconcile
    }

    static func unregister(_ owner: AnyObject) {
        observers.removeValue(forKey: ObjectIdentifier(owner))
    }

    private static func notifyAll() {
        for fn in Array(observers.values) { fn() }
    }
}

extension NSView {
    /// 当前鼠标是否真实落在可见区域内且未被其他视图遮挡。
    @MainActor var isPointerInsideHit: Bool {
        guard !isHiddenOrHasHiddenAncestor, let window, let content = window.contentView else { return false }
        let point = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(point, from: nil)) else { return false }
        guard let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point) else { return false }
        return hit === self || hit.isDescendant(of: self)
    }
}

extension NSTextField {
    /// NSTextFieldCell 自带左右内边距，按 cell 与 sizeThatFits 综合取足宽避免误截断。
    var fittedWidth: CGFloat {
        let infinite = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let fitted = sizeThatFits(infinite).width
        let cellW = cell?.cellSize(forBounds: NSRect(origin: .zero, size: infinite)).width ?? 0
        return ceil(max(intrinsicContentSize.width, fitted, cellW)) + 4
    }

    /// 单行文本稳定高度，不受显式换行符或多行折行干扰。
    var fittedHeight: CGFloat {
        let infinite = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        if (usesSingleLineMode || maximumNumberOfLines == 1),
           stringValue.rangeOfCharacter(from: .newlines) != nil {
            let probe = NSTextFieldCell(textCell: "Ag")
            probe.font = font
            probe.isBezeled = isBezeled
            probe.isBordered = isBordered
            probe.controlSize = controlSize
            return ceil(probe.cellSize(forBounds: NSRect(origin: .zero, size: infinite)).height)
        }
        let cellH = cell?.cellSize(forBounds: NSRect(origin: .zero, size: infinite)).height ?? 0
        return ceil(max(intrinsicContentSize.height, cellH))
    }

    /// 配置为严格单行标签，避免含换行符文本把高度撑炸。
    func configureSingleLine(truncation: NSLineBreakMode = .byTruncatingTail) {
        usesSingleLineMode = true
        maximumNumberOfLines = 1
        lineBreakMode = truncation
        cell?.wraps = false
        cell?.isScrollable = false
        cell?.truncatesLastVisibleLine = true
    }
}

/// 1pt 细分隔线。
final class WaiHairlineView: FlippedNSView {
    private let color: NSColor

    init(color: NSColor = RightPanelNSInk.hairline) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setColor(_ next: NSColor) {
        layer?.backgroundColor = next.cgColor
    }
}

private struct WaiSymbolKey: Hashable {
    let name: String
    let pointSize: CGFloat
    let weight: NSFont.Weight
}

private enum WaiSymbolCache {
    static let lock = NSLock()
    nonisolated(unsafe) static var storage: [WaiSymbolKey: NSImage?] = [:]
}

/// 生成按给定字号与字重配置的 SF Symbol 模板图像，按规格缓存避免热路径重复构造。
func waiSymbolImage(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
    let key = WaiSymbolKey(name: name, pointSize: pointSize, weight: weight)
    WaiSymbolCache.lock.lock()
    if let cached = WaiSymbolCache.storage[key] {
        WaiSymbolCache.lock.unlock()
        return cached
    }
    WaiSymbolCache.lock.unlock()

    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(config)
    image?.isTemplate = true

    WaiSymbolCache.lock.lock()
    WaiSymbolCache.storage[key] = image
    WaiSymbolCache.lock.unlock()
    return image
}

// MARK: - 方形图标按钮（等价 DeskIconButton / PanelIconButton）

/// 暗色方形图标按钮：支持 SF Symbol 或自定义 CoreGraphics 图标，内建悬停/按下/激活态与 WaiTooltip。
final class WaiIconButton: FlippedNSView {
    typealias CustomGlyphDrawer = (_ context: CGContext, _ bounds: CGRect, _ tint: NSColor) -> Void

    var symbol: String {
        didSet { if symbol != oldValue { updateAppearance() } }
    }
    var pointSize: CGFloat {
        didSet { if pointSize != oldValue { updateAppearance() } }
    }
    var weight: NSFont.Weight {
        didSet { if weight != oldValue { updateAppearance() } }
    }
    var side: CGFloat {
        didSet {
            if side != oldValue {
                cornerRadius = side >= 28 ? 7 : 5
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
        }
    }
    var cornerRadius: CGFloat {
        didSet { layer?.cornerRadius = cornerRadius }
    }
    var isEnabled = true {
        didSet {
            if !isEnabled {
                hovering = false
                pressed = false
            }
            updateAppearance()
        }
    }
    var isActive = false {
        didSet { if isActive != oldValue { updateAppearance() } }
    }
    var helpText: String {
        didSet {
            setAccessibilityLabel(helpText)
            WaiTooltip.shared.updateText(token: tooltipToken, text: helpText)
        }
    }
    var customGlyph: CustomGlyphDrawer? {
        didSet { updateAppearance() }
    }
    var action: (() -> Void)?

    private let imageView = NSImageView()
    private let glyphView = CustomGlyphView()
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    init(symbol: String, help: String, pointSize: CGFloat = 14, weight: NSFont.Weight = .medium,
         side: CGFloat = 30, customGlyph: CustomGlyphDrawer? = nil, action: (() -> Void)? = nil) {
        self.symbol = symbol
        self.helpText = help
        self.pointSize = pointSize
        self.weight = weight
        self.side = side
        self.cornerRadius = side >= 28 ? 7 : 5
        self.customGlyph = customGlyph
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))

        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous

        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignCenter
        addSubview(imageView)

        glyphView.isHidden = true
        addSubview(glyphView)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(help)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        glyphView.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateAppearance()
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        if isEnabled {
            hovering = true
            updateAppearance()
        }
        guard !helpText.isEmpty else { return }
        WaiTooltip.shared.schedule(token: tooltipToken, text: helpText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hovering {
            hovering = false
            updateAppearance()
        }
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    private func reconcileHover() {
        let inside = !WaiHoverGate.isSuppressed && isEnabled && isPointerInsideHit
        if hovering != inside {
            hovering = inside
            updateAppearance()
        }
        if !inside {
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        WaiTooltip.shared.cancel(token: tooltipToken)
        pressed = true
        updateAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside {
            pressed = inside
            updateAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldFire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if shouldFire { action?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
            pressed = false
            WaiTooltip.shared.cancel(token: tooltipToken)
        } else {
            WaiHoverGate.register(self) { [weak self] in self?.reconcileHover() }
        }
    }

    deinit {
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    private func updateAppearance() {
        let tint: NSColor = isActive
            ? WaiNSInk.running
            : isEnabled ? NSColor.white.withAlphaComponent(0.70) : RightPanelNSInk.disabledIcon

        let bg: NSColor
        if isActive {
            bg = WaiNSInk.running.withAlphaComponent(pressed ? 0.28 : 0.22)
        } else if pressed && isEnabled {
            bg = DeskNSInk.selection
        } else if hovering && isEnabled {
            bg = DeskNSInk.hover
        } else {
            bg = .clear
        }
        layer?.backgroundColor = bg.cgColor

        if let customGlyph {
            imageView.isHidden = true
            glyphView.isHidden = false
            glyphView.tint = tint
            glyphView.drawer = customGlyph
            glyphView.needsDisplay = true
        } else {
            glyphView.isHidden = true
            imageView.isHidden = false
            imageView.image = waiSymbolImage(symbol, pointSize: pointSize, weight: weight)
            imageView.contentTintColor = tint
        }
    }

    private final class CustomGlyphView: FlippedNSView {
        var tint: NSColor = RightPanelNSInk.icon
        var drawer: CustomGlyphDrawer?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            drawer?(ctx, bounds, tint)
        }
    }
}

// MARK: - 描边小按钮（等价 PanelOutlineButtonStyle）

/// 暗色描边按钮，高度默认 30pt（查找条「完成」可传 24pt）。
final class WaiOutlineButton: FlippedNSView {
    var title: String {
        didSet {
            label.stringValue = title
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    var isEnabled = true {
        didSet {
            if !isEnabled { hovering = false; pressed = false }
            updateAppearance()
        }
    }
    var buttonHeight: CGFloat
    var cornerRadius: CGFloat
    var restFillAlpha: CGFloat
    var hoverFillAlpha: CGFloat
    var pressFillAlpha: CGFloat
    var action: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    init(title: String, height: CGFloat = 30, cornerRadius: CGFloat = 7,
         restFillAlpha: CGFloat = 0, hoverFillAlpha: CGFloat = 0, pressFillAlpha: CGFloat = 0.06,
         action: (() -> Void)? = nil) {
        self.title = title
        self.buttonHeight = height
        self.cornerRadius = cornerRadius
        self.restFillAlpha = restFillAlpha
        self.hoverFillAlpha = hoverFillAlpha
        self.pressFillAlpha = pressFillAlpha
        self.action = action
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        label.stringValue = title
        label.font = .systemFont(ofSize: 12)
        label.alignment = .center
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 20, height: buttonHeight)
    }

    override func layout() {
        super.layout()
        let textHeight = label.fittedHeight
        label.frame = NSRect(x: 10, y: floor((bounds.height - textHeight) / 2),
                             width: max(0, bounds.width - 20), height: textHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateAppearance()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        updateAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside {
            pressed = inside
            updateAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldFire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if shouldFire { action?() }
    }

    private func updateAppearance() {
        alphaValue = isEnabled ? 1 : 0.5
        let fillAlpha = pressed ? pressFillAlpha : hovering ? hoverFillAlpha : restFillAlpha
        layer?.backgroundColor = NSColor.white.withAlphaComponent(fillAlpha).cgColor
        let borderAlpha: CGFloat = hovering ? 0.22 : 0.12
        layer?.borderColor = NSColor.white.withAlphaComponent(borderAlpha).cgColor
        label.textColor = NSColor.white.withAlphaComponent(hovering ? 0.95 : 0.82)
    }
}

// MARK: - 骨架占位视图（等价 SkeletonParagraph + Shimmer）

/// 原生 CALayer 骨架段落占位，与骨架占位组件同形同色并带扫光。
final class WaiSkeletonParagraphView: WaiAnimatedNSView {
    private let lineCount: Int
    private let hasTitle: Bool
    private let lineHeight: CGFloat
    private let spacing: CGFloat
    private let inset: CGFloat

    private let baseLayer = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private let maskLayer = CALayer()
    private var bars: [CALayer] = []
    private var maskBars: [CALayer] = []

    init(lines: Int = 10, title: Bool = true, lineHeight: CGFloat = 10, spacing: CGFloat = 10, inset: CGFloat = 20) {
        self.lineCount = lines
        self.hasTitle = title
        self.lineHeight = lineHeight
        self.spacing = spacing
        self.inset = inset
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true

        guard let root = layer else { return }
        root.addSublayer(baseLayer)

        let total = (hasTitle ? 1 : 0) + lineCount
        let fill = NSColor.white.withAlphaComponent(0.07).cgColor
        for _ in 0..<total {
            let b = CALayer()
            b.backgroundColor = fill
            b.cornerCurve = .continuous
            baseLayer.addSublayer(b)
            bars.append(b)

            let m = CALayer()
            m.backgroundColor = NSColor.black.cgColor
            m.cornerCurve = .continuous
            maskLayer.addSublayer(m)
            maskBars.append(m)
        }

        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.white.withAlphaComponent(0.11).cgColor,
            NSColor.clear.cgColor,
        ]
        shimmerLayer.locations = [0, 0.5, 1]
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.mask = maskLayer
        root.addSublayer(shimmerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLayer.frame = bounds
        shimmerLayer.frame = bounds
        maskLayer.frame = bounds

        let contentWidth = max(1, bounds.width - inset * 2)
        var y = inset
        var idx = 0
        if hasTitle {
            let h: CGFloat = 14
            let rect = CGRect(x: inset, y: y, width: max(1, contentWidth * 0.42), height: h)
            applyBar(index: idx, rect: rect)
            idx += 1
            y += h + spacing + 6
        }
        for i in 0..<lineCount {
            let fraction: CGFloat = (i == lineCount - 1) ? 0.45 : (0.86 + 0.14 * CGFloat(i % 2))
            let rect = CGRect(x: inset, y: y, width: max(1, contentWidth * fraction), height: lineHeight)
            applyBar(index: idx, rect: rect)
            idx += 1
            y += lineHeight + spacing
        }
        CATransaction.commit()
        updateShimmerAnimation()
    }

    override func visibilityDidChange() {
        updateShimmerAnimation()
    }

    private func applyBar(index: Int, rect: CGRect) {
        guard index < bars.count else { return }
        let radius = min(rect.height / 2, 6)
        bars[index].frame = rect
        bars[index].cornerRadius = radius
        maskBars[index].frame = rect
        maskBars[index].cornerRadius = radius
    }

    private func updateShimmerAnimation() {
        let shouldAnimate = isEffectivelyVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && bounds.width > 0
        guard shouldAnimate else {
            shimmerLayer.removeAnimation(forKey: "shimmer")
            shimmerLayer.isHidden = true
            return
        }
        shimmerLayer.isHidden = false
        guard shimmerLayer.animation(forKey: "shimmer") == nil else { return }
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = [-0.45, -0.225, 0.0]
        anim.toValue = [1.0, 1.225, 1.45]
        anim.duration = 1.5
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shimmerLayer.add(anim, forKey: "shimmer")
    }
}

// MARK: - CoreGraphics 像素与自定义图标绘制

enum WaiPixelArt {
    /// 8-bit 阶梯角矩形路径（等价 PixelWindowShape）。
    static func windowPath(in r: CGRect, step s: CGFloat = 4, stairs: Int = 2) -> CGPath {
        let n = max(1, stairs)
        let cut = CGFloat(n) * s
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX, y: r.minY + cut))
        for k in 0..<n {
            let x = r.minX + CGFloat(k) * s
            let y = r.minY + cut - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x + s, y: y))
            p.addLine(to: CGPoint(x: x + s, y: y - s))
        }
        p.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        for k in 0..<n {
            let x = r.maxX - cut + CGFloat(k) * s
            let y = r.minY + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y + s))
            p.addLine(to: CGPoint(x: x + s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cut))
        for k in 0..<n {
            let x = r.maxX - CGFloat(k) * s
            let y = r.maxY - cut + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x - s, y: y))
            p.addLine(to: CGPoint(x: x - s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.minX + cut, y: r.maxY))
        for k in 0..<n {
            let x = r.minX + cut - CGFloat(k) * s
            let y = r.maxY - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y - s))
            p.addLine(to: CGPoint(x: x - s, y: y - s))
        }
        p.closeSubpath()
        return p
    }

    private static let tailArt = ["...##...", "..#@@#..", ".#@@@@#.", "#@@@@@@#", "@@@@@@@@"]

    /// speech 气泡像素尾巴（cell = 3 -> 24×15）。
    static func drawSpeechTail(in ctx: CGContext, border: NSColor, fill: NSColor,
                               pointingUp: Bool, cell: CGFloat = 3) {
        let rows = tailArt.count
        for (r, row) in tailArt.enumerated() {
            let drawRow = pointingUp ? r : (rows - 1 - r)
            for (c, ch) in row.enumerated() where ch != "." {
                ctx.setFillColor((ch == "#" ? border : fill).cgColor)
                ctx.fill(CGRect(x: CGFloat(c) * cell, y: CGFloat(drawRow) * cell, width: cell, height: cell))
            }
        }
    }

    /// 静置像素精灵（等价 PixelSpriteStatic）。
    static func drawStaticSprite(in ctx: CGContext, size: CGFloat, tint: NSColor) {
        let cell = size / 8
        ctx.setFillColor(tint.withAlphaComponent(0.5).cgColor)
        for (c, r) in WaiSpriteStand.cells.body {
            ctx.fill(CGRect(x: CGFloat(c) * cell + 0.15, y: CGFloat(r) * cell + 0.15,
                            width: cell - 0.3, height: cell - 0.3))
        }
        ctx.setFillColor(tint.cgColor)
        for (c, r) in WaiSpriteStand.cells.glow {
            ctx.fill(CGRect(x: CGFloat(c) * cell + 0.15, y: CGFloat(r) * cell + 0.15,
                            width: cell - 0.3, height: cell - 0.3))
        }
    }

    /// 文件树收展按钮图标（方案 A：主干 + 缩进分支目录树，15×15 居中）。
    static func drawFileTreeToggleGlyph(in ctx: CGContext, bounds: CGRect, tint: NSColor) {
        let side: CGFloat = 15
        let ox = (bounds.width - side) / 2
        let oy = (bounds.height - side) / 2
        ctx.saveGState()
        ctx.translateBy(x: ox, y: oy)
        ctx.scaleBy(x: side / 18, y: side / 18)
        ctx.setStrokeColor(tint.cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let root = CGPath(roundedRect: CGRect(x: 2.5, y: 2.8, width: 4.2, height: 3.2),
                          cornerWidth: 0.9, cornerHeight: 0.9, transform: nil)
        ctx.addPath(root)
        ctx.strokePath()

        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: 4.6, y: 6.0))
        stem.addLine(to: CGPoint(x: 4.6, y: 13.4))
        stem.addQuadCurve(to: CGPoint(x: 5.8, y: 14.5), control: CGPoint(x: 4.6, y: 14.5))
        stem.addLine(to: CGPoint(x: 8.2, y: 14.5))
        stem.move(to: CGPoint(x: 4.6, y: 10.2))
        stem.addLine(to: CGPoint(x: 8.2, y: 10.2))
        ctx.addPath(stem)
        ctx.strokePath()

        let items = CGMutablePath()
        items.move(to: CGPoint(x: 10.2, y: 4.4))
        items.addLine(to: CGPoint(x: 15.2, y: 4.4))
        items.move(to: CGPoint(x: 10.2, y: 10.2))
        items.addLine(to: CGPoint(x: 15.2, y: 10.2))
        items.move(to: CGPoint(x: 10.2, y: 14.5))
        items.addLine(to: CGPoint(x: 13.8, y: 14.5))
        ctx.addPath(items)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 框选回复按钮图标（虚线框 + 纸飞机，17×17 居中）。
    static func drawMarqueeGlyph(in ctx: CGContext, bounds: CGRect, tint: NSColor) {
        let side: CGFloat = 17
        let ox = (bounds.width - side) / 2
        let oy = (bounds.height - side) / 2
        ctx.saveGState()
        // 单独透明层使 destinationOut 只挖掉虚线框，不影响按钮底色
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.translateBy(x: ox, y: oy)
        ctx.scaleBy(x: side / 32, y: side / 32)

        let box = CGPath(roundedRect: MarqueeArt.frame, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.setStrokeColor(tint.cgColor)
        ctx.setLineWidth(2.1)
        ctx.setLineDash(phase: 0, lengths: [3.8, 2.9])
        ctx.addPath(box)
        ctx.strokePath()

        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setBlendMode(.destinationOut)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(MarqueeArt.plane)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(4.4)
        ctx.setLineJoin(.round)
        ctx.addPath(MarqueeArt.plane)
        ctx.strokePath()

        ctx.setBlendMode(.normal)
        ctx.setStrokeColor(tint.cgColor)
        ctx.setLineWidth(2.1)
        ctx.setLineJoin(.round)
        ctx.addPath(MarqueeArt.plane)
        ctx.strokePath()

        ctx.setLineWidth(1.7)
        ctx.setLineCap(.round)
        ctx.addPath(MarqueeArt.fold)
        ctx.strokePath()

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}


// MARK: - 原生品牌像素精灵与加载转圈

/// 原生 AppKit 品牌精灵（与 `PixelLogo` 像素点阵与节拍一致，单次定时器仅在翻转时刻重绘）。
@MainActor
final class PixelLogoNSView: WaiAnimatedNSView {
    private static let stepArt = [
        "..@..@..",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".#.##.#.",
        "#......#",
    ]

    private static let stepCells: (body: [(Int, Int)], glow: [(Int, Int)]) = parse(stepArt)
    private static let standCells: (body: [(Int, Int)], glow: [(Int, Int)]) = WaiSpriteStand.cells

    private static func parse(_ art: [String]) -> (body: [(Int, Int)], glow: [(Int, Int)]) {
        var body: [(Int, Int)] = [], glow: [(Int, Int)] = []
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() {
                if ch == "#" { body.append((c, r)) } else if ch == "@" { glow.append((c, r)) }
            }
        }
        return (body, glow)
    }

    var state: SessionDotState {
        didSet {
            guard state != oldValue else { return }
            needsDisplay = true
            rescheduleBeat()
        }
    }
    var customTint: NSColor? {
        didSet {
            guard customTint != oldValue else { return }
            needsDisplay = true
        }
    }
    /// 无痕模式：绘制 8×10 宽檐帽冷银石墨精灵，压过主题头饰保证无痕识别一致。
    var incognito = false {
        didSet {
            guard incognito != oldValue else { return }
            needsDisplay = true
        }
    }
    var spriteSize: CGFloat {
        didSet {
            guard spriteSize != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private nonisolated(unsafe) var beatTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var wasVisible = false

    init(state: SessionDotState, size: CGFloat = 16, tint: NSColor? = nil) {
        self.state = state
        self.spriteSize = size
        self.customTint = tint
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        clipsToBounds = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        beatTimer?.invalidate()
        if let obs = themeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: spriteSize, height: spriteSize) }

    override func visibilityDidChange() {
        let visible = isEffectivelyVisible
        guard visible != wasVisible else { return }
        wasVisible = visible
        if visible {
            needsDisplay = true
            rescheduleBeat()
        } else {
            beatTimer?.invalidate()
            beatTimer = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let t = Date().timeIntervalSinceReferenceDate
        let live = state == .running && !reduced
        let stepping = live && Int(t / 0.22) % 2 == 0
        let cells = stepping ? Self.stepCells : Self.standCells
        let blink = !reduced && state != .unreadDone && t.truncatingRemainder(dividingBy: 3.2) < 0.13
        let lull: CGFloat = (!reduced && state == .waiting && t.truncatingRemainder(dividingBy: 1.1) > 0.55) ? 0.5 : 1
        let bodyAlpha: CGFloat = state == .idle ? 0.34 : 0.5
        if incognito {
            IncognitoSpriteArt.draw(in: ctx, bounds: bounds, bodyCells: cells.body,
                                    glowCells: cells.glow, blink: blink, lull: lull)
            return
        }
        let tint = customTint ?? WaiNSInk.of(state)

        // 达到最小显示尺寸且装饰开启时，用独立色通道在机体上方叠画主题头饰。
        let themeSprite: ResolvedThemeSprite? = {
            guard ThemeStore.shared.isOrnamentActive(for: .subtle),
                  let sprite = ThemeStore.shared.active.sprites,
                  min(bounds.width, bounds.height) >= sprite.minDisplaySize else { return nil }
            return sprite
        }()

        let totalCols = CGFloat(max(8, themeSprite?.cols ?? 8))
        let totalRows = CGFloat(8 + (themeSprite?.offsetRowsAboveBody ?? 0))
        let bodyColOffset = CGFloat(max(0, (themeSprite?.cols ?? 8) - 8)) * 0.5
        let bodyRowOffset = CGFloat(themeSprite?.offsetRowsAboveBody ?? 0)
        let cell = min(bounds.width / totalCols, bounds.height / totalRows)
        let ox = (bounds.width - cell * totalCols) / 2
        let oy = (bounds.height - cell * totalRows) / 2

        func fill(_ pts: [(Int, Int)], _ color: NSColor) {
            ctx.setFillColor(color.cgColor)
            for (c, r) in pts {
                let rect = CGRect(
                    x: ox + (CGFloat(c) + bodyColOffset) * cell + 0.15,
                    y: oy + (CGFloat(r) + bodyRowOffset) * cell + 0.15,
                    width: cell - 0.3,
                    height: cell - 0.3
                )
                ctx.fill(rect)
            }
        }
        fill(cells.body, tint.withAlphaComponent(bodyAlpha * lull))
        fill(cells.glow, tint.withAlphaComponent((blink ? bodyAlpha : 1) * lull))

        if let sprite = themeSprite {
            let overlay = stepping ? sprite.stepCells : sprite.standCells
            for item in overlay {
                ctx.setFillColor(item.color.withAlpha(item.color.a * Double(lull)).cgColor)
                let rect = CGRect(
                    x: ox + CGFloat(item.col) * cell + 0.15,
                    y: oy + CGFloat(item.row) * cell + 0.15,
                    width: cell - 0.3,
                    height: cell - 0.3
                )
                ctx.fill(rect)
            }
        }
    }

    private func rescheduleBeat() {
        beatTimer?.invalidate()
        beatTimer = nil
        guard isEffectivelyVisible, state != .unreadDone,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = Date().timeIntervalSinceReferenceDate
        var beats: [(period: Double, marks: [Double])] = [(3.2, [0, 0.13])]
        if state == .waiting { beats.append((1.1, [0, 0.55])) }
        if state == .running { beats.append((0.22, [0])) }
        var next = Double.infinity
        for beat in beats {
            let base = (now / beat.period).rounded(.down) * beat.period
            for mark in beat.marks {
                var candidate = base + mark + 0.002
                if candidate <= now { candidate += beat.period }
                next = min(next, candidate)
            }
        }
        guard next.isFinite else { return }
        let delay = max(0.02, next - now)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isEffectivelyVisible else { return }
                self.needsDisplay = true
                self.rescheduleBeat()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        beatTimer = timer
    }
}

/// 9pt 原生 GPU 旋转指示器：纯 `CAShapeLayer` + `CABasicAnimation`，零主线程逐帧重绘。
@MainActor
final class StepSpinnerNSView: WaiAnimatedNSView {
    override var isFlipped: Bool { false }
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let side: CGFloat

    init(side: CGFloat = 9) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        clipsToBounds = true

        let center = CGPoint(x: side / 2, y: side / 2)
        let radius = (side - 1.5) / 2
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)

        trackLayer.frame = bounds
        trackLayer.path = path
        trackLayer.fillColor = NSColor.clear.cgColor
        trackLayer.strokeColor = WaiNSInk.running.withAlphaComponent(0.25).cgColor
        trackLayer.lineWidth = 1.5

        arcLayer.frame = bounds
        arcLayer.path = path
        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.strokeColor = WaiNSInk.running.cgColor
        arcLayer.lineWidth = 1.5
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0.18
        arcLayer.strokeEnd = 1.0

        layer?.addSublayer(trackLayer)
        layer?.addSublayer(arcLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func visibilityDidChange() {
        if isEffectivelyVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            startSpinning()
        } else {
            arcLayer.removeAnimation(forKey: "spin")
        }
    }

    private func startSpinning() {
        guard arcLayer.animation(forKey: "spin") == nil else { return }
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0
        anim.toValue = -Double.pi * 2
        anim.duration = 0.9
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        arcLayer.add(anim, forKey: "spin")
    }
}
