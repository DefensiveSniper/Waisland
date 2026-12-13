import AppKit
import QuartzCore

/// 无痕石墨（Incognito Slate）Pantone 色板：独立于四态语义色与紫色计划模式。
enum IncognitoInk {
    /// Pantone 430 C（精灵机体与帽冠）
    static let graphite = NSColor(srgbRed: 0x7C / 255, green: 0x87 / 255, blue: 0x8E / 255, alpha: 1)
    /// Pantone 428 C（宽檐帽檐、冷银虚线与胶囊文字）
    static let silver = NSColor(srgbRed: 0xC1 / 255, green: 0xC6 / 255, blue: 0xC8 / 255, alpha: 1)
    /// 像素眼高光（冷银亮档）
    static let eye = NSColor(srgbRed: 0xE2 / 255, green: 0xE6 / 255, blue: 0xE8 / 255, alpha: 1)
    /// Pantone Black 6 C（输入卡与暗底微沉）
    static let obsidian = NSColor(srgbRed: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255, alpha: 1)

    static let composerFill = obsidian.withAlphaComponent(0.44)
    static let composerBorder = silver.withAlphaComponent(0.36)
    static let headerDash = silver.withAlphaComponent(0.24)
    static let pillFill = silver.withAlphaComponent(0.09)
    static let pillHoverFill = silver.withAlphaComponent(0.16)
    static let pillBorder = silver.withAlphaComponent(0.32)
    static let pillText = NSColor(srgbRed: 0xDC / 255, green: 0xE0 / 255, blue: 0xE2 / 255, alpha: 1)
    static let userBubbleFill = silver.withAlphaComponent(0.075)
    static let userBubbleBorder = silver.withAlphaComponent(0.22)
    static let sidebarSelectedFill = silver.withAlphaComponent(0.085)
    static let sidebarSelectedBorder = silver.withAlphaComponent(0.30)
    static let sidebarIdleBorder = silver.withAlphaComponent(0.16)
}

/// 8×10 宽檐像素帽精灵点阵（机身沿用 8×8 `WaiSpriteStand`，上方叠 2 行宽檐帽，与 `ThemeSprite` 同网格约定）。
enum IncognitoSpriteArt {
    static let crownCells: [(Int, Int)] = [(2, 0), (3, 0), (4, 0), (5, 0)]
    static let brimCells: [(Int, Int)] = (0..<8).map { ($0, 1) }

    /// 供 `PixelLogoNSView` 在无痕态绘制：宽檐帽 + 430 C 机体 + 亮银眼点（保留眨眼与走步帧）。
    static func draw(in ctx: CGContext, bounds: CGRect, bodyCells: [(Int, Int)], glowCells: [(Int, Int)],
                     blink: Bool, lull: CGFloat) {
        let totalCols: CGFloat = 8
        let totalRows: CGFloat = 10
        let cell = min(bounds.width / totalCols, bounds.height / totalRows)
        let ox = (bounds.width - cell * totalCols) / 2
        let oy = (bounds.height - cell * totalRows) / 2

        func fill(_ pts: [(Int, Int)], rowOffset: CGFloat, _ color: NSColor) {
            ctx.setFillColor(color.cgColor)
            for (c, r) in pts {
                let rect = CGRect(
                    x: ox + CGFloat(c) * cell + 0.15,
                    y: oy + (CGFloat(r) + rowOffset) * cell + 0.15,
                    width: cell - 0.3,
                    height: cell - 0.3
                )
                ctx.fill(rect)
            }
        }

        fill(crownCells, rowOffset: 0, IncognitoInk.graphite.withAlphaComponent(0.90 * lull))
        fill(brimCells, rowOffset: 0, IncognitoInk.silver.withAlphaComponent(0.95 * lull))
        fill(bodyCells, rowOffset: 2, IncognitoInk.graphite.withAlphaComponent(0.72 * lull))
        // 只保留双眼点（r == 3），触角尖（r == 0）藏进帽檐下方避免穿帮。
        let eyeCells = glowCells.filter { $0.1 >= 2 }
        let eyeColor = blink
            ? IncognitoInk.graphite.withAlphaComponent(0.72 * lull)
            : IncognitoInk.eye.withAlphaComponent(0.95 * lull)
        fill(eyeCells, rowOffset: 2, eyeColor)
    }
}

/// 紧凑像素宽檐帽小标（8×8 点阵，用于顶栏/输入栏胶囊、侧边栏无痕行与分界线）。
@MainActor
final class IncognitoHatBadgeNSView: NSView {
    private let badgeSize: CGFloat

    init(size: CGFloat = 12) {
        self.badgeSize = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: badgeSize, height: badgeSize) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cell = min(bounds.width, bounds.height) / 8
        let ox = (bounds.width - cell * 8) / 2
        let oy = (bounds.height - cell * 8) / 2

        func fillRect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, color: NSColor) {
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: ox + x * cell, y: oy + y * cell, width: w * cell, height: h * cell))
        }
        fillRect(x: 2.0, y: 1.0, w: 4.0, h: 2.0, color: IncognitoInk.graphite)
        fillRect(x: 0.5, y: 3.0, w: 7.0, h: 1.2, color: IncognitoInk.silver)
        fillRect(x: 1.5, y: 5.0, w: 2.0, h: 1.2, color: IncognitoInk.silver)
        fillRect(x: 4.5, y: 5.0, w: 2.0, h: 1.2, color: IncognitoInk.silver)
    }
}

/// 复用的虚线圆角描边图层：贴合任意圆角视图（输入卡、胶囊、用户气泡、侧边栏行、Hero 精灵框）。
enum DashedBorderHelper {
    static func makeLayer(dash: [NSNumber] = [4, 3], lineWidth: CGFloat = 1) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.lineWidth = lineWidth
        layer.lineDashPattern = dash
        layer.lineCap = .round
        return layer
    }

    static func sync(_ layer: CAShapeLayer, in bounds: CGRect, cornerRadius: CGFloat,
                     color: NSColor, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = !visible
        guard visible, bounds.width > 1, bounds.height > 1 else {
            CATransaction.commit()
            return
        }
        let inset = layer.lineWidth * 0.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let r = min(cornerRadius, min(rect.width, rect.height) * 0.5)
        layer.frame = bounds
        layer.path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        layer.strokeColor = color.cgColor
        CATransaction.commit()
    }
}

/// 横向冷银虚线（用于无痕顶栏底线与对话流分界线左右翼）。
@MainActor
final class DashedHairlineNSView: NSView {
    var lineColor: NSColor {
        didSet { needsDisplay = true }
    }
    var dashPattern: [CGFloat] = [4, 3]

    init(color: NSColor = IncognitoInk.headerDash) {
        self.lineColor = color
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1 else { return }
        ctx.setStrokeColor(lineColor.cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: dashPattern)
        let y = floor(bounds.midY) + 0.5
        ctx.move(to: CGPoint(x: 0, y: y))
        ctx.addLine(to: CGPoint(x: bounds.width, y: y))
        ctx.strokePath()
    }
}

/// 无痕会话背景极淡斜纹 + 柔和中心微光（纯装饰层，零点击拦截、无后台计时器）。
@MainActor
final class IncognitoBackdropNSView: FlippedNSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 2, bounds.height > 2 else { return }
        ctx.saveGState()

        // 中心冷银极淡径向微光（仅点亮 Hero 区域层次，不抢正文对比度）
        let center = CGPoint(x: bounds.midX, y: bounds.height * 0.42)
        let radius = min(bounds.width, bounds.height) * 0.46
        if let grad = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [IncognitoInk.silver.withAlphaComponent(0.06).cgColor,
                     IncognitoInk.silver.withAlphaComponent(0).cgColor] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: radius, options: [])
        }

        // -45° 极淡斜纹（间距 12pt，1.8% 冷银透明度）
        ctx.setStrokeColor(IncognitoInk.silver.withAlphaComponent(0.018).cgColor)
        ctx.setLineWidth(1)
        let step: CGFloat = 12
        let span = bounds.width + bounds.height
        var offset: CGFloat = -bounds.height
        while offset < span {
            ctx.move(to: CGPoint(x: offset, y: 0))
            ctx.addLine(to: CGPoint(x: offset + bounds.height, y: bounds.height))
            offset += step
        }
        ctx.strokePath()
        ctx.restoreGState()
    }
}

/// 顶栏「无痕」轻胶囊（像素帽图标 +「无痕」+ 冷银虚线描边）。
@MainActor
final class IncognitoHeaderPillNSView: FlippedNSView {
    private let badge = IncognitoHatBadgeNSView(size: 12)
    private let label = NSTextField(labelWithString: "无痕")
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [3, 2.5], lineWidth: 1)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.backgroundColor = IncognitoInk.pillFill.cgColor
        layer?.addSublayer(dashedBorder)

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = IncognitoInk.pillText
        label.configureSingleLine(truncation: .byClipping)

        addSubview(badge)
        addSubview(label)
        toolTip = "无痕模式：本会话内容不作为记忆、画像或知识库素材"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var preferredSize: NSSize {
        let lw = ceil(label.fittedWidth)
        let lh = ceil(label.fittedHeight)
        return NSSize(width: 8 + 12 + 5 + lw + 6, height: max(22, lh + 6))
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        layer?.cornerRadius = h * 0.5
        DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: h * 0.5,
                                color: IncognitoInk.pillBorder, visible: true)
        badge.frame = NSRect(x: 8, y: floor((h - 12) / 2), width: 12, height: 12)
        let lw = ceil(label.fittedWidth)
        let lh = ceil(label.fittedHeight)
        label.frame = NSRect(x: 8 + 12 + 5, y: floor((h - lh) / 2), width: lw, height: lh)
    }
}

/// 对话流中的记忆开关分界线（居中虚线胶囊 + 左右虚线横轨）。
@MainActor
final class MemoryBoundaryNSView: FlippedNSView {
    private let leftLine = DashedHairlineNSView(color: IncognitoInk.silver.withAlphaComponent(0.26))
    private let rightLine = DashedHairlineNSView(color: IncognitoInk.silver.withAlphaComponent(0.26))
    private let pill = FlippedNSView()
    private let pillBorder = DashedBorderHelper.makeLayer(dash: [3, 2.5], lineWidth: 1)
    private let badge = IncognitoHatBadgeNSView(size: 12)
    private let label = NSTextField(labelWithString: "")
    private var event: MemoryBoundaryEvent = .disabled

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(leftLine)
        addSubview(rightLine)

        pill.wantsLayer = true
        pill.layer?.backgroundColor = IncognitoInk.silver.withAlphaComponent(0.08).cgColor
        pill.layer?.addSublayer(pillBorder)

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = IncognitoInk.pillText
        label.configureSingleLine(truncation: .byTruncatingTail)

        pill.addSubview(badge)
        pill.addSubview(label)
        addSubview(pill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(event: MemoryBoundaryEvent) {
        self.event = event
        switch event {
        case .disabled:
            badge.isHidden = false
            label.stringValue = "已关闭记忆，后续内容不再记忆"
            label.textColor = IncognitoInk.pillText
        case .enabled:
            badge.isHidden = true
            label.stringValue = "已恢复记忆生成"
            label.textColor = NSColor.white.withAlphaComponent(0.68)
        }
        needsLayout = true
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        36
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let showBadge = !badge.isHidden
        let lh = ceil(label.fittedHeight)
        let padL: CGFloat = showBadge ? 10 : 12
        let padR: CGFloat = 8
        let iconBlock: CGFloat = showBadge ? (12 + 6) : 0
        let maxLabelW = max(60, w - 40 - padL - padR - iconBlock)
        let lw = min(ceil(label.fittedWidth), maxLabelW)
        let pillW = padL + iconBlock + lw + padR
        let pillH = max(24, lh + 8)
        let pillX = floor((w - pillW) / 2)
        let pillY = floor((h - pillH) / 2)

        pill.frame = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        pill.layer?.cornerRadius = pillH * 0.5
        DashedBorderHelper.sync(pillBorder, in: pill.bounds, cornerRadius: pillH * 0.5,
                                color: IncognitoInk.pillBorder, visible: true)
        if showBadge {
            badge.frame = NSRect(x: padL, y: floor((pillH - 12) / 2), width: 12, height: 12)
        }
        label.frame = NSRect(x: padL + iconBlock, y: floor((pillH - lh) / 2), width: lw, height: lh)

        let lineY = floor(h / 2) - 0.5
        let gap: CGFloat = 10
        leftLine.frame = NSRect(x: 0, y: lineY, width: max(0, pillX - gap), height: 2)
        let rx = pill.frame.maxX + gap
        rightLine.frame = NSRect(x: rx, y: lineY, width: max(0, w - rx), height: 2)
    }
}
