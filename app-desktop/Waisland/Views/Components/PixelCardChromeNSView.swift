import AppKit
import QuartzCore

// MARK: - 决策卡与表单色板

enum PixelCardNSInk {
    static let windowBG = MarkdownTableStyle.bg
    static let border = MarkdownTableStyle.border
    static let label = MarkdownTableStyle.headText
    static let panelEdge = NSColor(srgbRed: 0x1B / 255, green: 0x1B / 255, blue: 0x20 / 255, alpha: 1)

    static let deskPrimary = NSColor.white.withAlphaComponent(0.92)
    static let deskSecondary = NSColor.white.withAlphaComponent(0.58)
    static let deskMuted = NSColor.white.withAlphaComponent(0.64)
    static let deskOnAccent = NSColor(srgbRed: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255, alpha: 1)

    static let homeRunningText = NSColor(srgbRed: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 1)
    static let homeDanger = NSColor(srgbRed: 0xFF / 255, green: 0x58 / 255, blue: 0x5D / 255, alpha: 1)
    static let homeDangerText = NSColor(srgbRed: 0xFF / 255, green: 0x8A / 255, blue: 0x8D / 255, alpha: 1)

    static let diffAdded = NSColor(srgbRed: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255, alpha: 1)
    static let diffRemoved = NSColor(srgbRed: 0xF2 / 255, green: 0x5C / 255, blue: 0x54 / 255, alpha: 1)

    static let fieldFill = NSColor.black.withAlphaComponent(0.22)
    static let fieldFocusFill = NSColor.black.withAlphaComponent(0.32)
    static let fieldStroke = NSColor.white.withAlphaComponent(0.13)
    static let fieldHoverStroke = NSColor.white.withAlphaComponent(0.26)

    private static let avatarColors: [NSColor] = [
        NSColor(srgbRed: 0x1E / 255, green: 0x9D / 255, blue: 0x8B / 255, alpha: 1),
        NSColor(srgbRed: 0x30 / 255, green: 0x7F / 255, blue: 0xE2 / 255, alpha: 1),
        NSColor(srgbRed: 0xF0 / 255, green: 0xB3 / 255, blue: 0x23 / 255, alpha: 1),
        NSColor(srgbRed: 0x31 / 255, green: 0x9B / 255, blue: 0x42 / 255, alpha: 1),
        NSColor(srgbRed: 0xE5 / 255, green: 0x55 / 255, blue: 0x4F / 255, alpha: 1),
        NSColor(srgbRed: 0x00 / 255, green: 0xAE / 255, blue: 0xC7 / 255, alpha: 1),
    ]

    static func avatar(for id: UUID) -> NSColor {
        let sum = id.uuidString.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return avatarColors[sum % avatarColors.count]
    }
}

/// 主窗口待响应卡片（问答、审批、凭证）的统一量高协议。
@MainActor
protocol SessionPendingCardView: AnyObject {
    var onHeightInvalidated: (() -> Void)? { get set }
    func measureHeight(width: CGFloat) -> CGFloat
}

// MARK: - 像素路径与点阵基元

extension CGPath {
    /// 与 `PixelWindowShape` 逐点一致的阶梯像素角矩形（翻转坐标系）。
    static func pixelWindow(in r: CGRect, step: CGFloat = 4, stairs: Int = 2) -> CGPath {
        let s = step
        let n = max(1, stairs)
        let cut = min(CGFloat(n) * s, min(r.width, r.height) / 2)
        let effStairs = max(1, Int((cut / max(s, 0.5)).rounded(.down)))
        let effCut = CGFloat(effStairs) * s
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX, y: r.minY + effCut))
        for k in 0..<effStairs {
            let x = r.minX + CGFloat(k) * s
            let y = r.minY + effCut - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x + s, y: y))
            p.addLine(to: CGPoint(x: x + s, y: y - s))
        }
        p.addLine(to: CGPoint(x: r.maxX - effCut, y: r.minY))
        for k in 0..<effStairs {
            let x = r.maxX - effCut + CGFloat(k) * s
            let y = r.minY + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y + s))
            p.addLine(to: CGPoint(x: x + s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - effCut))
        for k in 0..<effStairs {
            let x = r.maxX - CGFloat(k) * s
            let y = r.maxY - effCut + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x - s, y: y))
            p.addLine(to: CGPoint(x: x - s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.minX + effCut, y: r.maxY))
        for k in 0..<effStairs {
            let x = r.minX + effCut - CGFloat(k) * s
            let y = r.maxY - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y - s))
            p.addLine(to: CGPoint(x: x - s, y: y - s))
        }
        p.closeSubpath()
        return p
    }
}

/// 静态 8×8 站姿像素精灵（无计时器），对应 `PixelSpriteStatic`。
final class PixelSpriteStaticNSView: FlippedNSView {
    var tint: NSColor { didSet { needsDisplay = true } }
    var spriteSize: CGFloat { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(tint: NSColor = WaiNSInk.standby, size: CGFloat = 20) {
        self.tint = tint
        self.spriteSize = size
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
        if let obs = themeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: spriteSize, height: spriteSize) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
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
                ctx.fill(CGRect(
                    x: ox + (CGFloat(c) + bodyColOffset) * cell + 0.15,
                    y: oy + (CGFloat(r) + bodyRowOffset) * cell + 0.15,
                    width: cell - 0.3, height: cell - 0.3
                ))
            }
        }
        fill(WaiSpriteStand.cells.body, tint.withAlphaComponent(0.5))
        fill(WaiSpriteStand.cells.glow, tint)

        if let sprite = themeSprite {
            for item in sprite.standCells {
                ctx.setFillColor(item.color.cgColor)
                ctx.fill(CGRect(
                    x: ox + CGFloat(item.col) * cell + 0.15,
                    y: oy + CGFloat(item.row) * cell + 0.15,
                    width: cell - 0.3, height: cell - 0.3
                ))
            }
        }
    }
}

/// 精灵报讯气泡容器：两阶像素角 + 1.5pt 描边 + 顶部指向精灵的像素尾巴。
/// 尾巴向上探出 12pt，保持 `clipsToBounds = false` 以完整绘制。
final class PixelSpeechBubbleNSView: FlippedNSView {
    private static let tailArt = ["...##...", "..#@@#..", ".#@@@@#.", "#@@@@@@#", "@@@@@@@@"]
    private static let tailCell: CGFloat = 3
    private static let tailOffsetX: CGFloat = 22
    private static let tailOffsetY: CGFloat = -12

    var fillColor: NSColor = PixelCardNSInk.windowBG { didSet { needsDisplay = true } }
    var borderColor: NSColor = PixelCardNSInk.border { didSet { needsDisplay = true } }
    var step: CGFloat = 4 { didSet { needsDisplay = true } }
    var stairs: Int = 2 { didSet { needsDisplay = true } }
    var showsTail: Bool = true { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds, step: step, stairs: stairs)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(fillColor.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()

        if showsTail {
            let cell = Self.tailCell
            for (r, row) in Self.tailArt.enumerated() {
                for (c, ch) in row.enumerated() where ch != "." {
                    let rect = CGRect(x: Self.tailOffsetX + CGFloat(c) * cell,
                                      y: Self.tailOffsetY + CGFloat(r) * cell,
                                      width: cell, height: cell)
                    ctx.setFillColor((ch == "#" ? borderColor : fillColor).cgColor)
                    ctx.fill(rect)
                }
            }
        }
    }
}

/// 像素虚线（横），对应 `PixelDashLine`。
final class PixelDashLineNSView: FlippedNSView {
    var block: CGFloat
    var gap: CGFloat
    var lineHeight: CGFloat
    var color: NSColor { didSet { needsDisplay = true } }

    init(block: CGFloat = 3, gap: CGFloat = 3, height: CGFloat = 1,
         color: NSColor = NSColor.white.withAlphaComponent(0.07)) {
        self.block = block
        self.gap = gap
        self.lineHeight = height
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: height))
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: lineHeight) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        ctx.setFillColor(color.cgColor)
        var x: CGFloat = 0
        while x < bounds.width {
            ctx.fill(CGRect(x: x, y: 0, width: min(block, bounds.width - x), height: lineHeight))
            x += block + gap
        }
    }
}

/// 像素虚线（纵），对应 `PixelDashRail`。
final class PixelDashRailNSView: FlippedNSView {
    var block: CGFloat
    var gap: CGFloat
    var railWidth: CGFloat
    var color: NSColor { didSet { needsDisplay = true } }

    init(block: CGFloat = 4, gap: CGFloat = 2, width: CGFloat = 3,
         color: NSColor = WaiNSInk.waiting.withAlphaComponent(0.55)) {
        self.block = block
        self.gap = gap
        self.railWidth = width
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 16))
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.height > 0 else { return }
        ctx.setFillColor(color.cgColor)
        var y: CGFloat = 0
        while y < bounds.height {
            ctx.fill(CGRect(x: 0, y: y, width: railWidth, height: min(block, bounds.height - y)))
            y += block + gap
        }
    }
}

/// 7×7 像素单选点，对应 `PixelRadio`。
final class PixelRadioNSView: FlippedNSView {
    private static let ringPts: [(Int, Int)] = parse([
        ".#####.", "#.....#", "#.....#", "#.....#", "#.....#", "#.....#", ".#####.",
    ]).body
    private static let dotPts: [(Int, Int)] = parse([
        ".#####.", "#.....#", "#.@@@.#", "#.@@@.#", "#.@@@.#", "#.....#", ".#####.",
    ]).glow

    private static func parse(_ art: [String]) -> (body: [(Int, Int)], glow: [(Int, Int)]) {
        var b: [(Int, Int)] = [], g: [(Int, Int)] = []
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() {
                if ch == "#" { b.append((c, r)) } else if ch == "@" { g.append((c, r)) }
            }
        }
        return (b, g)
    }

    var isOn: Bool { didSet { if isOn != oldValue { needsDisplay = true } } }
    var tint: NSColor { didSet { needsDisplay = true } }
    let side: CGFloat

    init(on: Bool = false, tint: NSColor = WaiNSInk.mute, size: CGFloat = 14) {
        self.isOn = on
        self.tint = tint
        self.side = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cell = min(bounds.width, bounds.height) / 7
        let ox = (bounds.width - cell * 7) / 2
        let oy = (bounds.height - cell * 7) / 2
        func fill(_ pts: [(Int, Int)], _ color: NSColor) {
            ctx.setFillColor(color.cgColor)
            for (c, r) in pts {
                ctx.fill(CGRect(x: ox + CGFloat(c) * cell + 0.15, y: oy + CGFloat(r) * cell + 0.15,
                                width: cell - 0.3, height: cell - 0.3))
            }
        }
        fill(Self.ringPts, tint.withAlphaComponent(isOn ? 0.85 : 0.6))
        if isOn {
            fill(Self.dotPts, tint)
        }
    }
}

/// 7×4 像素箭头（收起/展开），对应 `PixelChevron`。
final class PixelChevronNSView: FlippedNSView {
    private static let downPts = parse(["#.....#", ".#...#.", "..#.#..", "...#..."])
    private static let upPts = parse(["...#...", "..#.#..", ".#...#.", "#.....#"])

    private static func parse(_ art: [String]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() where ch == "#" { out.append((c, r)) }
        }
        return out
    }

    var isUp: Bool { didSet { if isUp != oldValue { needsDisplay = true } } }
    var tint: NSColor { didSet { needsDisplay = true } }

    init(up: Bool, tint: NSColor = NSColor.white.withAlphaComponent(0.5)) {
        self.isUp = up
        self.tint = tint
        super.init(frame: NSRect(x: 0, y: 0, width: 14, height: 8))
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cell = min(bounds.width / 7, bounds.height / 4)
        let ox = (bounds.width - cell * 7) / 2
        let oy = (bounds.height - cell * 4) / 2
        ctx.setFillColor(tint.cgColor)
        for (c, r) in (isUp ? Self.upPts : Self.downPts) {
            ctx.fill(CGRect(x: ox + CGFloat(c) * cell + 0.15, y: oy + CGFloat(r) * cell + 0.15,
                            width: cell - 0.3, height: cell - 0.3))
        }
    }
}

/// 卡片收起/展开的 18×18 像素箭头钮，对应 `CardToggleButton`。
@MainActor
final class PixelCardToggleButtonNSView: FlippedNSView {
    var isUp: Bool {
        didSet { chevron.isUp = isUp }
    }
    var action: (() -> Void)?

    private let chevron: PixelChevronNSView
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    init(up: Bool, help: String, action: (() -> Void)? = nil) {
        self.isUp = up
        self.action = action
        self.chevron = PixelChevronNSView(up: up)
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        clipsToBounds = true
        addSubview(chevron)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(help)
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 18) }

    override func layout() {
        super.layout()
        chevron.frame = NSRect(x: floor((bounds.width - 14) / 2), y: floor((bounds.height - 8) / 2),
                               width: 14, height: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let alpha: CGFloat = pressed ? 0.18 : hovering ? 0.12 : 0
        guard alpha > 0 else { return }
        ctx.addPath(CGPath.pixelWindow(in: bounds, step: 2, stairs: 1))
        ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
        ctx.fillPath()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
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
        NSCursor.arrow.set()
        hovering = true
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateStyle()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateStyle()
        if fire { action?() }
    }

    private func updateStyle() {
        chevron.tint = NSColor.white.withAlphaComponent(hovering || pressed ? 0.9 : 0.5)
        needsDisplay = true
    }
}

/// 像素角或圆角实色/半透动作按钮（审批/问答/凭证共用）。
@MainActor
final class PixelCardButtonNSView: FlippedNSView {
    enum Style {
        case quiet
        case plain(restAlpha: CGFloat, hoverAlpha: CGFloat)
        case solid(color: NSColor, textColor: NSColor)
    }

    enum Shape {
        case pixel(step: CGFloat, stairs: Int)
        case rounded(CGFloat)
    }

    var title: String {
        didSet {
            label.stringValue = title
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    var style: Style {
        didSet { updateStyle() }
    }
    var shape: Shape {
        didSet { needsDisplay = true }
    }
    var isEnabled: Bool = true {
        didSet {
            if !isEnabled { hovering = false; pressed = false }
            updateStyle()
        }
    }
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var fixedHeight: CGFloat?
    var font: NSFont {
        didSet { label.font = font; invalidateIntrinsicContentSize(); needsLayout = true }
    }
    var action: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    init(title: String,
         style: Style,
         shape: Shape = .pixel(step: 3, stairs: 1),
         font: NSFont = .systemFont(ofSize: 12, weight: .semibold),
         horizontalPadding: CGFloat = 14,
         verticalPadding: CGFloat = 5,
         fixedHeight: CGFloat? = nil,
         action: (() -> Void)? = nil) {
        self.title = title
        self.style = style
        self.shape = shape
        self.font = font
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.fixedHeight = fixedHeight
        self.action = action
        super.init(frame: .zero)
        clipsToBounds = true

        label.stringValue = title
        label.font = font
        label.alignment = .center
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let w = label.fittedWidth + horizontalPadding * 2
        let h = fixedHeight ?? (label.fittedHeight + verticalPadding * 2)
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        let th = label.fittedHeight
        label.frame = NSRect(x: horizontalPadding, y: floor((bounds.height - th) / 2),
                             width: max(0, bounds.width - horizontalPadding * 2), height: th)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0, bounds.height > 0 else { return }
        let path: CGPath
        switch shape {
        case .pixel(let step, let stairs):
            path = CGPath.pixelWindow(in: bounds, step: step, stairs: stairs)
        case .rounded(let r):
            path = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        }

        switch style {
        case .quiet:
            let alpha: CGFloat = pressed ? 0.10 : hovering ? 0.06 : 0
            if alpha > 0 {
                ctx.addPath(path)
                ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
                ctx.fillPath()
            }
        case .plain(let rest, let hover):
            let alpha: CGFloat = !isEnabled ? 0.10 : (pressed ? min(0.24, hover + 0.04) : hovering ? hover : rest)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            ctx.fillPath()
        case .solid(let color, _):
            ctx.addPath(path)
            if isEnabled {
                ctx.setFillColor(color.cgColor)
                ctx.fillPath()
                if pressed {
                    ctx.addPath(path)
                    ctx.setFillColor(NSColor.black.withAlphaComponent(0.14).cgColor)
                    ctx.fillPath()
                } else if hovering {
                    ctx.addPath(path)
                    ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
                    ctx.fillPath()
                }
            } else {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
                ctx.fillPath()
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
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
        NSCursor.arrow.set()
        guard isEnabled else { return }
        hovering = true
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        updateStyle()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        updateStyle()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside {
            pressed = inside
            updateStyle()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateStyle()
        if fire { action?() }
    }

    private func updateStyle() {
        switch style {
        case .quiet:
            label.textColor = NSColor.white.withAlphaComponent(hovering ? 0.9 : 0.6)
        case .plain:
            label.textColor = NSColor.white.withAlphaComponent(isEnabled ? 0.88 : 0.4)
        case .solid(_, let textColor):
            label.textColor = isEnabled ? textColor : NSColor.white.withAlphaComponent(0.5)
        }
        needsDisplay = true
    }
}

// MARK: - 像素单行输入框（DesktopAskCard / UserInputBanner 共用）

@MainActor
final class PixelInputNSView: FlippedNSView, NSTextFieldDelegate {
    var text: String {
        get { field.stringValue }
        set {
            if field.stringValue != newValue {
                field.stringValue = newValue
            }
        }
    }
    var onChange: ((String) -> Void)?
    var onReturn: (() -> Void)?
    var onCommandReturn: (() -> Void)?
    var focusBorderColor: NSColor = WaiNSInk.standby.withAlphaComponent(0.7) { didSet { needsDisplay = true } }

    private let field: NSTextField
    private var isFocused = false { didSet { if isFocused != oldValue { needsDisplay = true } } }

    init(placeholder: String, secret: Bool = false, initialText: String = "") {
        self.field = secret ? NSSecureTextField(frame: .zero) : NSTextField(frame: .zero)
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        clipsToBounds = true

        field.stringValue = initialText
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = .white
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.white.withAlphaComponent(0.32),
            ]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func focus() {
        window?.makeFirstResponder(field)
        isFocused = true
    }

    override func mouseDown(with event: NSEvent) {
        focus()
    }

    override func layout() {
        super.layout()
        let th: CGFloat = 17
        field.frame = NSRect(x: 8, y: floor((bounds.height - th) / 2),
                             width: max(0, bounds.width - 16), height: th)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath.pixelWindow(in: inset, step: 3, stairs: 1)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor((isFocused ? focusBorderColor : PixelCardNSInk.border).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        isFocused = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        isFocused = false
    }

    func controlTextDidChange(_ obj: Notification) {
        onChange?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // 中文输入法组字期间不截回车
        if textView.hasMarkedText() { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                onCommandReturn?()
                return true
            }
            onReturn?()
            return true
        }
        return false
    }
}

// MARK: - 框式输入框（CredentialCard 等价 BoxField / BoxSecretField）

@MainActor
final class BoxInputNSView: FlippedNSView, NSTextFieldDelegate {
    static let defaultHeight: CGFloat = 28

    var text: String {
        get { activeField.stringValue }
        set {
            if activeField.stringValue != newValue {
                plainField.stringValue = newValue
                secureField?.stringValue = newValue
            }
        }
    }
    var onChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?

    private let isSecretField: Bool
    private let monospaced: Bool
    private let prompt: String
    private var revealed = false
    private var isFocused = false { didSet { if isFocused != oldValue { updateChrome() } } }
    private var hovering = false { didSet { if hovering != oldValue { updateChrome() } } }

    private let bgLayer = CALayer()
    private let glowLayer = CALayer()
    private let plainField = NSTextField(frame: .zero)
    private var secureField: NSSecureTextField?
    private var eyeButton: WaiIconButton?
    private var tracking: NSTrackingArea?

    private var activeField: NSTextField {
        if isSecretField, !revealed, let s = secureField { return s }
        return plainField
    }

    init(text: String = "", prompt: String = "", secret: Bool = false, monospaced: Bool = false) {
        self.isSecretField = secret
        self.monospaced = monospaced
        self.prompt = prompt
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: Self.defaultHeight))
        wantsLayer = true
        clipsToBounds = false

        glowLayer.cornerRadius = 8.5
        glowLayer.cornerCurve = .continuous
        glowLayer.borderWidth = 3
        glowLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(glowLayer)

        bgLayer.cornerRadius = 7
        bgLayer.cornerCurve = .continuous
        layer?.addSublayer(bgLayer)

        configure(field: plainField, monospaced: secret ? true : monospaced)
        plainField.stringValue = text
        addSubview(plainField)

        if secret {
            let sec = NSSecureTextField(frame: .zero)
            configure(field: sec, monospaced: false)
            sec.stringValue = text
            addSubview(sec)
            secureField = sec

            let eye = WaiIconButton(symbol: "eye", help: "显示", pointSize: 12, side: 20, action: { [weak self] in
                self?.toggleReveal()
            })
            addSubview(eye)
            eyeButton = eye
            plainField.isHidden = true
        }

        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.defaultHeight) }

    private func configure(field: NSTextField, monospaced: Bool) {
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            : NSFont.systemFont(ofSize: 13)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.textColor = NSColor.white.withAlphaComponent(0.92)
        field.placeholderAttributedString = NSAttributedString(
            string: prompt,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(0.28),
            ]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
    }

    private func toggleReveal() {
        let current = activeField.stringValue
        revealed.toggle()
        plainField.stringValue = current
        secureField?.stringValue = current
        plainField.isHidden = !revealed
        secureField?.isHidden = revealed
        eyeButton?.symbol = revealed ? "eye.slash" : "eye"
        eyeButton?.helpText = revealed ? "隐藏" : "显示"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.activeField)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(activeField)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgLayer.frame = bounds
        glowLayer.frame = bounds.insetBy(dx: -1.5, dy: -1.5)
        CATransaction.commit()

        let rightPad: CGFloat = eyeButton != nil ? 30 : 9
        let th: CGFloat = 17
        let fieldFrame = NSRect(x: 9, y: floor((bounds.height - th) / 2),
                                width: max(0, bounds.width - 9 - rightPad), height: th)
        plainField.frame = fieldFrame
        secureField?.frame = fieldFrame
        eyeButton?.frame = NSRect(x: bounds.width - 25, y: floor((bounds.height - 20) / 2), width: 20, height: 20)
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

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func updateChrome() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgLayer.backgroundColor = (isFocused ? PixelCardNSInk.fieldFocusFill : PixelCardNSInk.fieldFill).cgColor
        if isFocused {
            bgLayer.borderColor = NSColor.controlAccentColor.cgColor
            bgLayer.borderWidth = 1
            glowLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.26).cgColor
        } else {
            bgLayer.borderColor = (hovering ? PixelCardNSInk.fieldHoverStroke : PixelCardNSInk.fieldStroke).cgColor
            bgLayer.borderWidth = 0.5
            glowLayer.borderColor = NSColor.clear.cgColor
        }
        CATransaction.commit()
    }

    func controlTextDidBeginEditing(_ obj: Notification) { isFocused = true }
    func controlTextDidEndEditing(_ obj: Notification) { isFocused = false }
    func controlTextDidChange(_ obj: Notification) {
        let val = activeField.stringValue
        if activeField === plainField { secureField?.stringValue = val } else { plainField.stringValue = val }
        onChange?(val)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onSubmit?()
            return true
        }
        return false
    }
}

// MARK: - 审批命令原文视图（对应 ApprovalCommandText）

@MainActor
final class ApprovalCommandTextNSView: FlippedNSView {
    private let request: ApprovalRequest
    private let fontSize: CGFloat
    private let textColor: NSColor
    private let maxLines: Int

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let overflowLabel = NSTextField(labelWithString: "")
    private var cachedWidth: CGFloat = 0
    private var fullTextHeight: CGFloat = 0

    private var maxHeight: CGFloat { (fontSize * 1.3 * CGFloat(maxLines)).rounded(.up) }

    init(request: ApprovalRequest, size: CGFloat, color: NSColor, lines: Int) {
        self.request = request
        self.fontSize = size
        self.textColor = color
        self.maxLines = lines
        super.init(frame: .zero)
        clipsToBounds = true

        _ = textView.layoutManager
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        textView.textColor = color
        textView.string = request.command
        if !request.showsFullCommand {
            textView.textContainer?.maximumNumberOfLines = lines
            textView.textContainer?.lineBreakMode = .byTruncatingTail
        }

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = request.showsFullCommand
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        addSubview(scrollView)

        overflowLabel.font = .systemFont(ofSize: 11)
        overflowLabel.textColor = WaiNSInk.waiting
        overflowLabel.stringValue = "内容较长，共 \(request.command.count) 字，往下滚动看完再决定"
        overflowLabel.configureSingleLine(truncation: .byTruncatingTail)
        overflowLabel.isHidden = true
        addSubview(overflowLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(20, width)
        updateMeasuredHeight(for: w)
        if request.showsFullCommand {
            let visibleH = min(max(fullTextHeight, ceil(fontSize * 1.3)), maxHeight)
            if fullTextHeight > maxHeight {
                return visibleH + 6 + overflowLabel.fittedHeight
            }
            return visibleH
        }
        return max(ceil(fontSize * 1.3), fullTextHeight)
    }

    override func layout() {
        super.layout()
        let w = max(20, bounds.width)
        updateMeasuredHeight(for: w)
        if request.showsFullCommand {
            let visibleH = min(max(fullTextHeight, ceil(fontSize * 1.3)), maxHeight)
            scrollView.frame = NSRect(x: 0, y: 0, width: w, height: visibleH)
            textView.frame = NSRect(x: 0, y: 0, width: w, height: max(visibleH, fullTextHeight))
            if fullTextHeight > maxHeight {
                overflowLabel.isHidden = false
                let lh = overflowLabel.fittedHeight
                overflowLabel.frame = NSRect(x: 0, y: visibleH + 6, width: w, height: lh)
            } else {
                overflowLabel.isHidden = true
            }
        } else {
            overflowLabel.isHidden = true
            scrollView.frame = bounds
            textView.frame = NSRect(x: 0, y: 0, width: w, height: max(bounds.height, fullTextHeight))
        }
    }

    private func updateMeasuredHeight(for width: CGFloat) {
        guard abs(width - cachedWidth) > 0.5 || fullTextHeight == 0 else { return }
        cachedWidth = width
        guard let tc = textView.textContainer, let lm = textView.layoutManager else { return }
        tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).height
        fullTextHeight = ceil(max(fontSize * 1.3, used))
    }
}

// MARK: - 列表骨架占位（等价 SkeletonRows + Shimmer）

final class WaiSkeletonRowsView: WaiAnimatedNSView {
    private let rowCount: Int
    private let rowHeight: CGFloat
    private let horizontalPadding: CGFloat

    private let baseLayer = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private let maskLayer = CALayer()
    private var primaryBars: [CALayer] = []
    private var secondaryBars: [CALayer] = []
    private var maskPrimary: [CALayer] = []
    private var maskSecondary: [CALayer] = []

    init(count: Int = 6, rowHeight: CGFloat = 52, horizontalPadding: CGFloat = 20) {
        self.rowCount = count
        self.rowHeight = rowHeight
        self.horizontalPadding = horizontalPadding
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true

        guard let root = layer else { return }
        root.addSublayer(baseLayer)
        let fill = NSColor.white.withAlphaComponent(0.07).cgColor
        for _ in 0..<count {
            let p = CALayer()
            p.backgroundColor = fill
            p.cornerRadius = 4
            p.cornerCurve = .continuous
            baseLayer.addSublayer(p)
            primaryBars.append(p)

            let s = CALayer()
            s.backgroundColor = fill
            s.cornerRadius = 3
            s.cornerCurve = .continuous
            baseLayer.addSublayer(s)
            secondaryBars.append(s)

            let mp = CALayer()
            mp.backgroundColor = NSColor.black.cgColor
            mp.cornerRadius = 4
            maskLayer.addSublayer(mp)
            maskPrimary.append(mp)

            let ms = CALayer()
            ms.backgroundColor = NSColor.black.cgColor
            ms.cornerRadius = 3
            maskLayer.addSublayer(ms)
            maskSecondary.append(ms)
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

    var preferredHeight: CGFloat { CGFloat(rowCount) * rowHeight }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLayer.frame = bounds
        shimmerLayer.frame = bounds
        maskLayer.frame = bounds

        let contentW = max(40, bounds.width - horizontalPadding * 2)
        let ratios: [(CGFloat, CGFloat)] = [(0.56, 0.36), (0.44, 0.28), (0.64, 0.42), (0.50, 0.32), (0.60, 0.38), (0.48, 0.30)]
        for i in 0..<rowCount {
            let y = CGFloat(i) * rowHeight
            let (r1, r2) = ratios[i % ratios.count]
            let pRect = CGRect(x: horizontalPadding, y: y + 10, width: contentW * r1, height: 11)
            let sRect = CGRect(x: horizontalPadding, y: y + 28, width: contentW * r2, height: 9)
            primaryBars[i].frame = pRect
            maskPrimary[i].frame = pRect
            secondaryBars[i].frame = sRect
            maskSecondary[i].frame = sRect
        }
        CATransaction.commit()
        updateShimmerAnimation()
    }

    override func visibilityDidChange() {
        updateShimmerAnimation()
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
        anim.fromValue = [-0.6, -0.3, 0.0]
        anim.toValue = [1.0, 1.3, 1.6]
        anim.duration = 1.4
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shimmerLayer.add(anim, forKey: "shimmer")
    }
}

// MARK: - 可选择多行标签工厂（详情页/卡片共用）

enum DetailTextFactory {
    /// 可选、支持自动换行的多行 `NSTextField`（详情页正文与卡片说明）。
    static func label(_ text: String,
                      font: NSFont,
                      color: NSColor,
                      selectable: Bool = false,
                      lineSpacing: CGFloat = 0,
                      maxLines: Int = 0,
                      strikethrough: NSColor? = nil) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.isEditable = false
        field.isSelectable = selectable
        field.isBordered = false
        field.drawsBackground = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.maximumNumberOfLines = maxLines
        field.cell?.truncatesLastVisibleLine = maxLines > 0
        applyAttributed(to: field, text: text, font: font, color: color,
                        lineSpacing: lineSpacing, strikethrough: strikethrough)
        return field
    }

    static func applyAttributed(to field: NSTextField,
                                text: String,
                                font: NSFont,
                                color: NSColor,
                                lineSpacing: CGFloat = 0,
                                strikethrough: NSColor? = nil) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        if lineSpacing > 0 { style.lineSpacing = lineSpacing }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        if let strikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = strikethrough
        }
        field.attributedStringValue = NSAttributedString(string: text, attributes: attrs)
    }

    /// 计算给定宽度下多行标签的准确高度。
    static func measure(_ field: NSTextField, width: CGFloat) -> CGFloat {
        let w = max(1, width)
        let rect = NSRect(x: 0, y: 0, width: w, height: CGFloat.greatestFiniteMagnitude)
        let cellH = field.cell?.cellSize(forBounds: rect).height ?? 0
        let fitH = field.sizeThatFits(NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)).height
        return ceil(max(cellH, fitH))
    }
}
