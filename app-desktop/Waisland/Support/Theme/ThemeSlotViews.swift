import AppKit
import QuartzCore
import SwiftUI

// MARK: - 通用声明式槽位挂载器

/// 通用 AppKit 主题槽位视图：自动订阅主题变更、透传点击并按强度与留白退化。
@MainActor
final class ThemeSlotNSView: WaiAnimatedNSView {
    let slotID: ThemeSlotID
    private let store: ThemeStore
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    var currentGutter: CGFloat? { didSet { if currentGutter != oldValue { updateVisibilityAndDisplay() } } }
    var isDockVisible: Bool = false { didSet { if isDockVisible != oldValue { updateVisibilityAndDisplay() } } }
    var isActiveWorkState: Bool = false { didSet { if isActiveWorkState != oldValue { updateVisibilityAndDisplay() } } }
    var borderGlowOpacityOverride: CGFloat? { didSet { if borderGlowOpacityOverride != oldValue { needsDisplay = true } } }
    var customPathProvider: ((CGRect) -> CGPath)? { didSet { needsDisplay = true } }
    var mirrorsHorizontally: Bool = false { didSet { if mirrorsHorizontally != oldValue { syncImageLayers(); needsDisplay = true } } }

    private var cachedSpec: ThemeSlotSpec?
    private var cachedTheme: ResolvedTheme = .default
    private var imageLayers: [CALayer] = []

    init(slotID: ThemeSlotID, store: ThemeStore? = nil) {
        self.slotID = slotID
        self.store = store ?? .shared
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        clipsToBounds = false
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: self.store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.masksToBounds = false
        syncImageLayers()
    }

    func applyTheme() {
        cachedTheme = store.active
        cachedSpec = cachedTheme.slot(slotID)
        updateVisibilityAndDisplay()
    }

    private func updateVisibilityAndDisplay() {
        guard let spec = cachedSpec,
              store.isOrnamentActive(for: spec.requiredLevel),
              !(spec.hideWhenDockVisible == true && isDockVisible),
              !(spec.activeOnly == true && !isActiveWorkState) else {
            isHidden = true
            clearImageLayers()
            return
        }
        let fade = responsiveFade(for: spec)
        if fade <= 0.01 {
            isHidden = true
            clearImageLayers()
            return
        }
        isHidden = false
        alphaValue = fade
        syncImageLayers()
        needsDisplay = true
    }

    private func responsiveFade(for spec: ThemeSlotSpec) -> CGFloat {
        if let minWidth = spec.minWidth, bounds.width > 1, bounds.width < CGFloat(minWidth) {
            return 0
        }
        guard let gutter = currentGutter else { return 1 }
        if let fadeStart = spec.fadeStartGutter, let minGutter = spec.minGutter, minGutter > fadeStart {
            if gutter <= CGFloat(fadeStart) { return 0 }
            if gutter >= CGFloat(minGutter) { return 1 }
            return (gutter - CGFloat(fadeStart)) / CGFloat(minGutter - fadeStart)
        }
        if let minGutter = spec.minGutter, gutter < CGFloat(minGutter) {
            return 0
        }
        return 1
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let spec = cachedSpec,
              bounds.width >= 0.5, bounds.height >= 0.5 else { return }
        drawSpec(spec, in: bounds, ctx: ctx, depth: 0)
    }

    private func drawSpec(_ spec: ThemeSlotSpec, in rect: CGRect, ctx: CGContext, depth: Int) {
        guard depth <= ThemeSlotSpec.maxCompositeDepth,
              store.isOrnamentActive(for: spec.requiredLevel) else { return }
        let baseOpacity = min(1, max(0, CGFloat(spec.opacity ?? 1)))

        ctx.saveGState()
        if let blend = spec.blendMode {
            ctx.setBlendMode(cgBlendMode(blend))
        }
        defer { ctx.restoreGState() }

        switch spec.kind {
        case .composite:
            for layerSpec in spec.layers ?? [] where layerSpec.kind != .particles {
                drawSpec(layerSpec, in: rect, ctx: ctx, depth: depth + 1)
            }
        case .image:
            // 图片图元由非裁剪子 CALayer 承载，允许负 offset 探出容器边界。
            break
        case .svg:
            drawSVG(spec, in: rect, opacity: baseOpacity, ctx: ctx)
        case .pixelArt:
            drawPixelArt(spec, in: rect, opacity: baseOpacity, ctx: ctx)
        case .pattern:
            drawPattern(spec, in: rect, opacity: min(0.12, baseOpacity), ctx: ctx)
        case .borderGlow:
            drawBorderGlow(spec, in: rect, opacity: borderGlowOpacityOverride ?? baseOpacity, ctx: ctx)
        case .gradientLine:
            drawGradientLine(spec, in: rect, opacity: baseOpacity, ctx: ctx)
        case .particles, .unsupported:
            break
        }
    }

    private func clearImageLayers() {
        guard !imageLayers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayers.forEach { $0.removeFromSuperlayer() }
        imageLayers.removeAll()
        CATransaction.commit()
    }

    private func syncImageLayers() {
        guard !isHidden, let spec = cachedSpec, let rootLayer = layer,
              bounds.width >= 0.5, bounds.height >= 0.5 else {
            clearImageLayers()
            return
        }
        var specs: [ThemeSlotSpec] = []
        collectImageSpecs(spec, depth: 0, into: &specs)
        guard !specs.isEmpty else {
            clearImageLayers()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        while imageLayers.count > specs.count {
            imageLayers.removeLast().removeFromSuperlayer()
        }
        while imageLayers.count < specs.count {
            let sub = CALayer()
            sub.contentsGravity = .resizeAspect
            sub.masksToBounds = false
            rootLayer.addSublayer(sub)
            imageLayers.append(sub)
        }

        for (index, item) in specs.enumerated() {
            let sub = imageLayers[index]
            guard let rel = item.asset,
                  let url = cachedTheme.assetURL(relativePath: rel),
                  let image = ImageCache.image(at: url) else {
                sub.isHidden = true
                continue
            }
            let target = anchoredRect(for: item, contentSize: image.size, in: bounds)
            guard target.width > 0.5, target.height > 0.5 else {
                sub.isHidden = true
                continue
            }
            sub.isHidden = false
            sub.contents = image
            sub.contentsScale = window?.backingScaleFactor ?? 2
            sub.transform = mirrorsHorizontally ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
            sub.frame = target
            sub.opacity = Float(min(1, max(0, CGFloat(item.opacity ?? 1))))
            sub.compositingFilter = caBlendFilterName(item.blendMode)
        }
    }

    private func collectImageSpecs(_ spec: ThemeSlotSpec, depth: Int, into out: inout [ThemeSlotSpec]) {
        guard depth <= ThemeSlotSpec.maxCompositeDepth,
              store.isOrnamentActive(for: spec.requiredLevel) else { return }
        switch spec.kind {
        case .image:
            out.append(spec)
        case .composite:
            for child in spec.layers ?? [] {
                collectImageSpecs(child, depth: depth + 1, into: &out)
            }
        default:
            break
        }
    }

    private func caBlendFilterName(_ mode: ThemeBlendMode?) -> String? {
        switch mode ?? .normal {
        case .normal: return nil
        case .lighten: return "lightenBlendMode"
        case .screen: return "screenBlendMode"
        case .plusLighter: return "plusL"
        }
    }

    private func drawSVG(_ spec: ThemeSlotSpec, in rect: CGRect, opacity: CGFloat, ctx: CGContext) {
        guard let d = spec.svgPath, let path = SVGPath.parse(d) else { return }
        let box: CGRect
        if let vb = spec.svgViewBox, vb.count == 4, vb[2] > 0, vb[3] > 0 {
            box = CGRect(x: vb[0], y: vb[1], width: vb[2], height: vb[3])
        } else {
            box = path.boundingBoxOfPath
        }
        guard box.width > 0, box.height > 0 else { return }
        let target = anchoredRect(for: spec, contentSize: box.size, in: rect)
        let scale = min(target.width / box.width, target.height / box.height)
        var xform = CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: target.midX - box.midX * scale,
            ty: target.midY - box.midY * scale
        )
        guard let transformed = path.copy(using: &xform) else { return }
        let fillHex = spec.colors?.first
        let color = fillHex.flatMap(ThemeColor.init(hex:)) ?? cachedTheme.tokens.accent
        ctx.setAlpha(opacity)
        ctx.addPath(transformed)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    private func drawPixelArt(_ spec: ThemeSlotSpec, in rect: CGRect, opacity: CGFloat, ctx: CGContext) {
        guard let art = spec.pixelArt, !art.isEmpty,
              let palette = spec.pixelPalette else { return }
        let colors = palette.compactMapValues(ThemeColor.init(hex:))
        let rows = art.count
        let cols = art.map(\.count).max() ?? 0
        guard rows > 0, cols > 0 else { return }
        let target = anchoredRect(for: spec, contentSize: CGSize(width: cols * 2, height: rows * 2), in: rect)
        let cell = min(target.width / CGFloat(cols), target.height / CGFloat(rows))
        let ox = target.minX + (target.width - cell * CGFloat(cols)) / 2
        let oy = target.minY + (target.height - cell * CGFloat(rows)) / 2
        ctx.setAlpha(opacity)
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() where ch != "." {
                guard let color = colors[String(ch)] else { continue }
                ctx.setFillColor(color.cgColor)
                ctx.fill(CGRect(
                    x: ox + CGFloat(c) * cell + 0.15,
                    y: oy + CGFloat(r) * cell + 0.15,
                    width: max(0.5, cell - 0.3),
                    height: max(0.5, cell - 0.3)
                ))
            }
        }
    }

    private func drawPattern(_ spec: ThemeSlotSpec, in rect: CGRect, opacity: CGFloat, ctx: CGContext) {
        guard let rel = spec.asset,
              let url = cachedTheme.assetURL(relativePath: rel),
              let image = ImageCache.image(at: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let tileW = spec.size.flatMap { $0.count >= 2 ? CGFloat($0[0]) : nil } ?? image.size.width
        let tileH = spec.size.flatMap { $0.count >= 2 ? CGFloat($0[1]) : nil } ?? image.size.height
        let tile = CGSize(width: max(8, tileW), height: max(8, tileH))
        ctx.setAlpha(opacity)
        ctx.clip(to: rect)
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                ctx.draw(cgImage, in: CGRect(x: x, y: y, width: tile.width, height: tile.height))
                x += tile.width
            }
            y += tile.height
        }
    }

    private func drawBorderGlow(_ spec: ThemeSlotSpec, in rect: CGRect, opacity: CGFloat, ctx: CGContext) {
        guard opacity > 0.005 else { return }
        let lineWidth = CGFloat(spec.lineWidth ?? 1.25)
        let path = customPathProvider?(rect) ?? CGPath(
            roundedRect: rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            cornerWidth: 16,
            cornerHeight: 16,
            transform: nil
        )
        let startColor = cachedTheme.tokens.islandRimStart.withAlpha(Double(opacity))
        let endColor = cachedTheme.tokens.islandRimEnd.withAlpha(Double(opacity))
        ctx.addPath(path)
        ctx.setLineWidth(lineWidth)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [startColor.cgColor, endColor.cgColor, startColor.cgColor] as CFArray,
            locations: [0, 0.55, 1]
        ) else { return }
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.minY),
            end: CGPoint(x: rect.midX, y: rect.maxY),
            options: []
        )
    }

    private func drawGradientLine(_ spec: ThemeSlotSpec, in rect: CGRect, opacity: CGFloat, ctx: CGContext) {
        let hexes = spec.colors ?? []
        let cgColors: [CGColor]
        if hexes.count >= 2 {
            cgColors = hexes.compactMap { ThemeColor(hex: $0)?.cgColor }
        } else {
            cgColors = [
                cachedTheme.tokens.accentSecondary.withAlpha(0.18).cgColor,
                cachedTheme.tokens.accent.withAlpha(0.58).cgColor,
                cachedTheme.tokens.accentSecondary.withAlpha(0.52).cgColor,
                cachedTheme.tokens.accent.withAlpha(0.58).cgColor,
                cachedTheme.tokens.accentSecondary.withAlpha(0.18).cgColor,
            ]
        }
        guard cgColors.count >= 2,
              let gradient = CGGradient(
                  colorsSpace: CGColorSpaceCreateDeviceRGB(),
                  colors: cgColors as CFArray,
                  locations: nil
              ) else { return }
        ctx.setAlpha(opacity)
        ctx.clip(to: rect)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.midY),
            end: CGPoint(x: rect.maxX, y: rect.midY),
            options: []
        )
    }

    private func anchoredRect(for spec: ThemeSlotSpec, contentSize: CGSize, in rect: CGRect) -> CGRect {
        let insetTop = CGFloat(spec.inset?.first ?? 0)
        let insetSide = CGFloat((spec.inset?.count ?? 0) > 1 ? spec.inset![1] : 0)
        let insetRect = rect.insetBy(dx: insetSide, dy: insetTop)
        let ox = CGFloat(spec.offset?.first ?? 0)
        let oy = CGFloat((spec.offset?.count ?? 0) > 1 ? spec.offset![1] : 0)

        let explicitW = spec.size.flatMap { $0.count >= 2 ? CGFloat($0[0]) : nil }
        let explicitH = spec.size.flatMap { $0.count >= 2 ? CGFloat($0[1]) : nil } ?? spec.height.map { CGFloat($0) }

        let aspect = (contentSize.width > 0 && contentSize.height > 0) ? contentSize.width / contentSize.height : 1
        let w: CGFloat
        let h: CGFloat
        switch spec.anchor ?? .fill {
        case .topStretch, .bottomStretch:
            h = explicitH ?? min(insetRect.height, contentSize.height > 0 ? contentSize.height : insetRect.height)
            w = explicitW ?? min(insetRect.width, h * aspect)
        case .fill:
            w = explicitW ?? insetRect.width
            h = explicitH ?? insetRect.height
        default:
            w = explicitW ?? (explicitH.map { $0 * aspect } ?? min(insetRect.width, contentSize.width))
            h = explicitH ?? (explicitW.map { $0 / max(aspect, 0.01) } ?? min(insetRect.height, contentSize.height))
        }

        let origin: CGPoint
        switch spec.anchor ?? .fill {
        case .topLeading:
            origin = CGPoint(x: insetRect.minX + ox, y: insetRect.minY + oy)
        case .topTrailing:
            origin = CGPoint(x: insetRect.maxX - w + ox, y: insetRect.minY + oy)
        case .bottomLeading:
            origin = CGPoint(x: insetRect.minX + ox, y: insetRect.maxY - h + oy)
        case .bottomTrailing:
            origin = CGPoint(x: insetRect.maxX - w + ox, y: insetRect.maxY - h + oy)
        case .topStretch:
            origin = CGPoint(x: insetRect.midX - w / 2 + ox, y: insetRect.minY + oy)
        case .bottomStretch:
            origin = CGPoint(x: insetRect.midX - w / 2 + ox, y: insetRect.maxY - h + oy)
        case .leftEdge:
            origin = CGPoint(x: insetRect.minX + ox, y: insetRect.maxY - h + oy)
        case .rightEdge:
            origin = CGPoint(x: insetRect.maxX - w + ox, y: insetRect.maxY - h + oy)
        case .center, .fill, .unknown:
            origin = CGPoint(x: insetRect.midX - w / 2 + ox, y: insetRect.midY - h / 2 + oy)
        }
        return CGRect(origin: origin, size: CGSize(width: w, height: h))
    }

    private func cgBlendMode(_ mode: ThemeBlendMode) -> CGBlendMode {
        switch mode {
        case .normal: return .normal
        case .lighten: return .lighten
        case .screen: return .screen
        case .plusLighter: return .plusLighter
        }
    }
}

// MARK: - 暖夜散景 + 六瓣飘雪 + S3-A 双层立体底雪

/// 会话区与首页的冬夜氛围底画布：暖夜散景、暗绿杉树剪影、六瓣飘雪与双层立体雪坡。
@MainActor
final class ThemeSnowfallNSView: WaiAnimatedNSView {
    private enum ParticleKind {
        case crystal
        case flurry
        case fairyLight
    }

    private struct Flake {
        var kind: ParticleKind
        var centerSparse: Bool
        var x: CGFloat
        var y: CGFloat
        var radius: CGFloat
        var vy: CGFloat
        var swayAmp: CGFloat
        var phase: CGFloat
        var rotation: CGFloat
        var vrot: CGFloat
        var alpha: CGFloat
        var colorIndex: Int
        var twinklePhase: CGFloat
    }

    /// 供顶栏与会话区底画布共用的顶部暖夜椭圆径向柔光，保证 y=52 上下零断层衔接。
    static func drawTopAmbientGlow(in ctx: CGContext, width: CGFloat, theme: ResolvedTheme) {
        guard !theme.isDefault, width > 1 else { return }
        let colors = [
            theme.tokens.accentSecondary.withAlpha(0.14).cgColor,
            theme.tokens.accent.withAlpha(0.08).cgColor,
            NSColor.clear.cgColor,
        ]
        guard let grad = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: [0, 0.42, 1]
        ) else { return }
        ctx.saveGState()
        ctx.translateBy(x: width * 0.5, y: 0)
        ctx.scaleBy(x: 1.4, y: 0.65)
        ctx.drawRadialGradient(
            grad,
            startCenter: .zero,
            startRadius: 0,
            endCenter: .zero,
            endRadius: width * 0.42,
            options: []
        )
        ctx.restoreGState()
    }

    private static let binStep: CGFloat = 4
    private static let frameInterval: TimeInterval = 1.0 / 30.0

    let slotID: ThemeSlotID
    private let store: ThemeStore
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var frameTimer: Timer?
    private var wasVisible = false

    var gutterWidth: CGFloat = 156 { didSet { if abs(gutterWidth - oldValue) > 1 { rebuildScene() } } }
    var shelterRange: ClosedRange<CGFloat>? { didSet { if shelterRange != oldValue { seedBottomDrift(); needsDisplay = true } } }
    var showsBokehAndTrees: Bool = true { didSet { if showsBokehAndTrees != oldValue { needsDisplay = true } } }
    var showsBottomDrift: Bool = true { didSet { if showsBottomDrift != oldValue { needsDisplay = true } } }
    var densityScale: CGFloat = 1.0 { didSet { if densityScale != oldValue { rebuildScene() } } }
    var isActiveWorkState: Bool = false { didSet { if isActiveWorkState != oldValue { syncRunningState() } } }
    var onParticleNearLedge: ((CGFloat, CGFloat) -> Bool)?

    private var particleSpec: ThemeSlotSpec?
    private var flakes: [Flake] = []
    private var backDrift: [CGFloat] = []
    private var frontDrift: [CGFloat] = []
    private var lastSeedSize: CGSize = .zero

    init(slotID: ThemeSlotID = .chatSideMargins, store: ThemeStore? = nil) {
        self.slotID = slotID
        self.store = store ?? .shared
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        clipsToBounds = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: self.store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        frameTimer?.invalidate()
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastSeedSize.width) > 2 || abs(bounds.height - lastSeedSize.height) > 2 {
            rebuildScene()
        }
    }

    override func visibilityDidChange() {
        let visible = isEffectivelyVisible
        guard visible != wasVisible else { return }
        wasVisible = visible
        syncRunningState()
    }

    func applyTheme() {
        particleSpec = extractParticleSpec(from: store.active.slot(slotID))
        rebuildScene()
        syncRunningState()
    }

    private func extractParticleSpec(from spec: ThemeSlotSpec?) -> ThemeSlotSpec? {
        guard let spec else { return nil }
        if spec.kind == .particles { return spec }
        if spec.kind == .composite {
            return spec.layers?.first { $0.kind == .particles }
        }
        return nil
    }

    private var shouldShow: Bool {
        guard let spec = particleSpec, !store.active.isDefault else { return false }
        guard store.ornamentLevel != .off else { return false }
        if spec.activeOnly == true && !isActiveWorkState { return false }
        return true
    }

    private func syncRunningState() {
        guard shouldShow else {
            stopTimer()
            isHidden = true
            return
        }
        isHidden = false
        needsDisplay = true
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if isEffectivelyVisible && !reduceMotion {
            startTimerIfNeeded()
        } else {
            stopTimer()
        }
    }

    private func startTimerIfNeeded() {
        guard frameTimer == nil else { return }
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func rebuildScene() {
        guard bounds.width > 10, bounds.height > 10 else { return }
        lastSeedSize = bounds.size
        seedBottomDrift()
        populateFlakes()
        needsDisplay = true
    }

    private func seedBottomDrift() {
        let w = bounds.width
        guard w > 10 else { backDrift = []; frontDrift = []; return }
        let bins = max(2, Int(ceil(w / Self.binStep)) + 1)
        let isSubtle = store.ornamentLevel == .subtle
        let scale: CGFloat = isSubtle ? 0.36 : 1.0
        let accum = particleSpec?.accumulation
        let maxBack = accum?.clampedBackHeight ?? 28
        let maxFront = accum?.clampedBottomHeight ?? 22
        let shelter = shelterRange ?? (w * 0.2...w * 0.8)

        var back = [CGFloat](repeating: 0, count: bins)
        var front = [CGFloat](repeating: 0, count: bins)
        for i in 0..<bins {
            let x = CGFloat(i) * Self.binStep
            let inShelter = x > shelter.lowerBound + 6 && x < shelter.upperBound - 6
            let edgeDist = min(abs(x - shelter.lowerBound), abs(x - shelter.upperBound))
            let bBack: CGFloat = inShelter ? max(0.56, 1 - min(1, edgeDist / 48) * 0.44) : 1
            let bFront: CGFloat = inShelter ? max(0.58, 1 - min(1, edgeDist / 42) * 0.42) : 1
            let wBack = 21.5 + 4.2 * sin(x * 0.012 + 1.4) + 2.2 * cos(x * 0.029)
            let wFront = 16.5 + 3.6 * sin(x * 0.016 + 0.5) + 1.9 * cos(x * 0.039)
            back[i] = min(maxBack, max(0, wBack * bBack * scale))
            front[i] = min(maxFront, max(0, wFront * bFront * scale))
        }
        backDrift = back
        frontDrift = front
    }

    private func populateFlakes() {
        guard shouldShow, let spec = particleSpec, bounds.width > 10, bounds.height > 10 else {
            flakes = []
            return
        }
        let narrow = gutterWidth < 72
        let mult = densityScale * (narrow ? 0.58 : 1.0)
        let cap = max(6, min(ThemeSlotSpec.maxParticleCount, Int((Double(spec.clampedParticleCount) * Double(mult)).rounded())))
        let nFairy = max(2, Int((Double(cap) * 0.33).rounded()))
        let nCrystal = max(3, Int((Double(cap - nFairy) * 0.44).rounded()))
        let nFlurry = max(3, cap - nFairy - nCrystal)

        let minPtsPerSec = CGFloat(spec.speedRange?.first ?? 28)
        let maxPtsPerSec = CGFloat((spec.speedRange?.count ?? 0) > 1 ? spec.speedRange![1] : Double(minPtsPerSec) * 1.9)
        let dt = CGFloat(Self.frameInterval)
        let minStep = max(0.35, minPtsPerSec * dt)
        let maxStep = max(minStep + 0.25, maxPtsPerSec * dt)

        var rng = SeededGenerator(seed: UInt64(Int(bounds.width) * 73856093 ^ Int(bounds.height) * 19349663 ^ 0x5A17))
        var next: [Flake] = []
        next.reserveCapacity(cap)

        func pickX(centerSparse: Bool) -> CGFloat {
            if centerSparse || narrow {
                return 10 + rng.nextCGFloat() * max(20, bounds.width - 20)
            }
            let g = min(max(gutterWidth, 64), bounds.width * 0.42)
            let onLeft = rng.nextCGFloat() < 0.5
            let raw = onLeft ? rng.nextCGFloat() * g : bounds.width - rng.nextCGFloat() * g
            return min(max(raw, 8), bounds.width - 8)
        }

        func speed(_ scale: CGFloat = 1) -> CGFloat {
            (minStep + rng.nextCGFloat() * (maxStep - minStep)) * scale
        }

        for i in 0..<nCrystal {
            let g = min(max(gutterWidth, 64), bounds.width * 0.42)
            let sx = (i % 2 == 0)
                ? 14 + rng.nextCGFloat() * max(24, g - 24)
                : bounds.width - 14 - rng.nextCGFloat() * max(24, g - 24)
            let y = 16 + ((CGFloat(i) + rng.nextCGFloat() * 0.7) / CGFloat(nCrystal)) * max(60, bounds.height - 46)
            next.append(Flake(
                kind: .crystal,
                centerSparse: false,
                x: min(max(sx, 10), bounds.width - 10),
                y: y,
                radius: 3.0 + rng.nextCGFloat() * 2.5,
                vy: speed(0.90),
                swayAmp: 0.30 + rng.nextCGFloat() * 0.26,
                phase: rng.nextCGFloat() * .pi * 2,
                rotation: rng.nextCGFloat() * .pi,
                vrot: (rng.nextCGFloat() - 0.5) * 0.028,
                alpha: 0.56 + rng.nextCGFloat() * 0.26,
                colorIndex: 0,
                twinklePhase: 0
            ))
        }
        let centerCount = max(2, nFlurry / 4)
        for i in 0..<nFlurry {
            let isCenter = i < centerCount
            next.append(Flake(
                kind: .flurry,
                centerSparse: isCenter,
                x: pickX(centerSparse: isCenter),
                y: rng.nextCGFloat() * max(20, bounds.height - 18),
                radius: isCenter ? (1.1 + rng.nextCGFloat() * 0.9) : (1.1 + rng.nextCGFloat() * 1.15),
                vy: speed(1.05),
                swayAmp: 0.22 + rng.nextCGFloat() * 0.22,
                phase: rng.nextCGFloat() * .pi * 2,
                rotation: 0,
                vrot: 0,
                alpha: isCenter ? (0.09 + rng.nextCGFloat() * 0.05) : (0.46 + rng.nextCGFloat() * 0.30),
                colorIndex: 0,
                twinklePhase: 0
            ))
        }
        for i in 0..<nFairy {
            next.append(Flake(
                kind: .fairyLight,
                centerSparse: false,
                x: pickX(centerSparse: false),
                y: rng.nextCGFloat() * max(20, bounds.height - 22),
                radius: 1.1 + rng.nextCGFloat() * 1.0,
                vy: speed(0.84),
                swayAmp: 0.24 + rng.nextCGFloat() * 0.18,
                phase: rng.nextCGFloat() * .pi * 2,
                rotation: 0,
                vrot: 0,
                alpha: 0.72 + rng.nextCGFloat() * 0.24,
                colorIndex: i % 3,
                twinklePhase: rng.nextCGFloat() * .pi * 2
            ))
        }
        flakes = next
    }

    private func stepFrame() {
        guard isEffectivelyVisible, shouldShow, !flakes.isEmpty else {
            stopTimer()
            return
        }
        let narrow = gutterWidth < 72
        let shelter = shelterRange ?? (bounds.width * 0.2...bounds.width * 0.8)
        let maxFrontCap = particleSpec?.accumulation?.clampedBottomHeight ?? 22

        for idx in flakes.indices {
            flakes[idx].y += flakes[idx].vy
            flakes[idx].phase += 0.036
            flakes[idx].x += sin(flakes[idx].phase) * flakes[idx].swayAmp
            if flakes[idx].kind == .crystal {
                flakes[idx].rotation += flakes[idx].vrot
            } else if flakes[idx].kind == .fairyLight {
                flakes[idx].twinklePhase += 0.09
            }

            var landed = false
            if flakes[idx].kind != .fairyLight, let hitLedge = onParticleNearLedge,
               hitLedge(flakes[idx].x, flakes[idx].y) {
                landed = true
            }
            if !landed && showsBottomDrift && !frontDrift.isEmpty {
                let bi = min(frontDrift.count - 1, max(0, Int((flakes[idx].x / Self.binStep).rounded())))
                if flakes[idx].y >= bounds.height - frontDrift[bi] {
                    if flakes[idx].kind != .fairyLight {
                        let inShelter = flakes[idx].x > shelter.lowerBound + 6 && flakes[idx].x < shelter.upperBound - 6
                        let cap: CGFloat = inShelter ? min(14.5, maxFrontCap) : min(23.5, maxFrontCap)
                        deposit(into: &frontDrift, index: bi, amount: 0.24, maxVal: cap, radius: 5)
                    }
                    landed = true
                }
            }
            if landed || flakes[idx].y > bounds.height + 10 {
                flakes[idx].y = -10
                if flakes[idx].centerSparse || narrow {
                    flakes[idx].x = CGFloat.random(in: 10...max(12, bounds.width - 10))
                } else {
                    let g = min(max(gutterWidth, 64), bounds.width * 0.42)
                    flakes[idx].x = Bool.random()
                        ? CGFloat.random(in: 8...max(10, g))
                        : CGFloat.random(in: max(8, bounds.width - g)...max(10, bounds.width - 8))
                }
            }
        }
        needsDisplay = true
    }

    private func deposit(into arr: inout [CGFloat], index: Int, amount: CGFloat, maxVal: CGFloat, radius: Int) {
        let start = max(0, index - radius)
        let end = min(arr.count - 1, index + radius)
        for j in start...end {
            let d = CGFloat(j - index) / max(1, CGFloat(radius) * 0.6)
            arr[j] = min(maxVal, arr[j] + amount * exp(-d * d))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              shouldShow, bounds.width > 10, bounds.height > 10 else { return }
        if showsBokehAndTrees {
            Self.drawTopAmbientGlow(in: ctx, width: bounds.width, theme: store.active)
            if gutterWidth >= 64 {
                let gutterFade = min(1, max(0, (gutterWidth - 64) / 56))
                drawBokehAndTrees(in: ctx, fade: gutterFade)
            }
        }
        drawFlakes(in: ctx)
        if showsBottomDrift && (particleSpec?.accumulation?.bottomFloor?.enabled ?? true) {
            drawBottomSnow(in: ctx, isSubtle: false)
        }
    }

    private func drawBokehAndTrees(in ctx: CGContext, fade: CGFloat) {
        let space = CGColorSpaceCreateDeviceRGB()
        func drawOrb(center: CGPoint, radius: CGFloat, hex: String, peakAlpha: Double) {
            guard let base = ThemeColor(hex: hex) else { return }
            let cols = [
                base.withAlpha(peakAlpha * Double(fade)).cgColor,
                base.withAlpha(peakAlpha * 0.32 * Double(fade)).cgColor,
                NSColor.clear.cgColor,
            ]
            guard let g = CGGradient(colorsSpace: space, colors: cols as CFArray, locations: [0, 0.56, 1]) else { return }
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
        let h = bounds.height
        let w = bounds.width
        drawOrb(center: CGPoint(x: 42, y: h * 0.26), radius: 54, hex: "#FFB81C", peakAlpha: 0.25)
        drawOrb(center: CGPoint(x: 94, y: h * 0.44), radius: 34, hex: "#BA0C2F", peakAlpha: 0.20)
        drawOrb(center: CGPoint(x: 36, y: h * 0.68), radius: 44, hex: "#FFB81C", peakAlpha: 0.22)
        drawOrb(center: CGPoint(x: w - 44, y: h * 0.30), radius: 52, hex: "#FFB81C", peakAlpha: 0.25)
        drawOrb(center: CGPoint(x: w - 92, y: h * 0.50), radius: 36, hex: "#BA0C2F", peakAlpha: 0.20)
        drawOrb(center: CGPoint(x: w - 40, y: h * 0.72), radius: 38, hex: "#FFB81C", peakAlpha: 0.22)

        // 底部低对比暗绿叠层杉树剪影与暖白微灯点。
        ctx.saveGState()
        ctx.setAlpha(0.56 * fade)
        let pineA = ThemeColor(hex: "#153528")!.cgColor
        let pineB = ThemeColor(hex: "#10291F")!.cgColor
        let lightCol = ThemeColor(hex: "#FFE6A3")!.withAlpha(0.75).cgColor

        func drawTriangle(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, color: CGColor) {
            ctx.setFillColor(color)
            ctx.beginPath()
            ctx.move(to: p1); ctx.addLine(to: p2); ctx.addLine(to: p3); ctx.closePath()
            ctx.fillPath()
        }
        // 左侧双树
        drawTriangle(CGPoint(x: 48, y: h - 168), CGPoint(x: 10, y: h - 78), CGPoint(x: 86, y: h - 78), color: pineA)
        drawTriangle(CGPoint(x: 48, y: h - 114), CGPoint(x: 4, y: h - 12), CGPoint(x: 92, y: h - 12), color: pineA)
        drawTriangle(CGPoint(x: 108, y: h - 98), CGPoint(x: 82, y: h - 12), CGPoint(x: 134, y: h - 12), color: pineB)
        // 右侧双树
        drawTriangle(CGPoint(x: w - 56, y: h - 152), CGPoint(x: w - 94, y: h - 70), CGPoint(x: w - 18, y: h - 70), color: pineA)
        drawTriangle(CGPoint(x: w - 56, y: h - 102), CGPoint(x: w - 102, y: h - 12), CGPoint(x: w - 10, y: h - 12), color: pineB)

        ctx.setFillColor(lightCol)
        for pt in [
            CGPoint(x: 48, y: h - 168), CGPoint(x: 38, y: h - 104), CGPoint(x: 58, y: h - 64),
            CGPoint(x: w - 56, y: h - 152), CGPoint(x: w - 66, y: h - 90), CGPoint(x: w - 44, y: h - 56),
        ] {
            ctx.fillEllipse(in: CGRect(x: pt.x - 1.9, y: pt.y - 1.9, width: 3.8, height: 3.8))
        }
        ctx.restoreGState()
    }

    private func drawFlakes(in ctx: CGContext) {
        let space = CGColorSpaceCreateDeviceRGB()
        for f in flakes {
            switch f.kind {
            case .crystal:
                drawCrystal(at: CGPoint(x: f.x, y: f.y), radius: f.radius, rotation: f.rotation, alpha: f.alpha, ctx: ctx)
            case .flurry:
                let c0 = NSColor(srgbRed: 246 / 255, green: 250 / 255, blue: 1, alpha: f.alpha).cgColor
                let c1 = NSColor(srgbRed: 232 / 255, green: 242 / 255, blue: 1, alpha: f.alpha * 0.52).cgColor
                let c2 = NSColor(srgbRed: 232 / 255, green: 242 / 255, blue: 1, alpha: 0).cgColor
                if let g = CGGradient(colorsSpace: space, colors: [c0, c1, c2] as CFArray, locations: [0, 0.55, 1]) {
                    let pt = CGPoint(x: f.x, y: f.y)
                    ctx.drawRadialGradient(g, startCenter: pt, startRadius: 0, endCenter: pt, endRadius: f.radius, options: [])
                }
            case .fairyLight:
                let baseHex = f.colorIndex == 0 ? "#FFB81C" : (f.colorIndex == 1 ? "#FFE6A3" : "#FF6B85")
                guard let base = ThemeColor(hex: baseHex) else { continue }
                let pulse: CGFloat = 0.68 + 0.32 * sin(f.twinklePhase)
                let a = Double(f.alpha * pulse)
                let pt = CGPoint(x: f.x, y: f.y)
                let haloR = f.radius * 2.8
                let cols = [
                    base.withAlpha(a * 0.55).cgColor,
                    base.withAlpha(a * 0.16).cgColor,
                    NSColor.clear.cgColor,
                ]
                if let g = CGGradient(colorsSpace: space, colors: cols as CFArray, locations: [0, 0.5, 1]) {
                    ctx.drawRadialGradient(g, startCenter: pt, startRadius: 0, endCenter: pt, endRadius: haloR, options: [])
                }
                ctx.setFillColor(base.withAlpha(min(1, a * 1.15)).cgColor)
                ctx.fillEllipse(in: CGRect(x: f.x - f.radius, y: f.y - f.radius, width: f.radius * 2, height: f.radius * 2))
            }
        }
    }

    private func drawCrystal(at center: CGPoint, radius r: CGFloat, rotation: CGFloat, alpha: CGFloat, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: rotation)
        ctx.setStrokeColor(NSColor(srgbRed: 244 / 255, green: 248 / 255, blue: 1, alpha: alpha).cgColor)
        ctx.setLineWidth(r > 4.3 ? 1.05 : 0.85)
        ctx.setLineCap(.round)
        ctx.beginPath()
        for a in 0..<3 {
            let ang = CGFloat(a) * .pi / 3
            let ca = cos(ang), sa = sin(ang)
            ctx.move(to: CGPoint(x: -ca * r, y: -sa * r))
            ctx.addLine(to: CGPoint(x: ca * r, y: sa * r))
        }
        let bLen = r * 0.34, bPos = r * 0.58
        for a in 0..<6 {
            let ang = CGFloat(a) * .pi / 3
            let bx = cos(ang) * bPos, by = sin(ang) * bPos
            ctx.move(to: CGPoint(x: bx, y: by))
            ctx.addLine(to: CGPoint(x: bx + cos(ang + 0.65) * bLen, y: by + sin(ang + 0.65) * bLen))
            ctx.move(to: CGPoint(x: bx, y: by))
            ctx.addLine(to: CGPoint(x: bx + cos(ang - 0.65) * bLen, y: by + sin(ang - 0.65) * bLen))
        }
        ctx.strokePath()
        ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: min(0.92, alpha * 1.15)).cgColor)
        let dotR = max(0.8, r * 0.18)
        ctx.fillEllipse(in: CGRect(x: -dotR, y: -dotR, width: dotR * 2, height: dotR * 2))
        ctx.restoreGState()
    }

    private func drawBottomSnow(in ctx: CGContext, isSubtle: Bool) {
        guard backDrift.count >= 2, frontDrift.count >= 2 else { return }
        let h = bounds.height
        let w = bounds.width
        let space = CGColorSpaceCreateDeviceRGB()

        func traceTop(of arr: [CGFloat], continuePath: Bool, into path: CGMutablePath) {
            let first = CGPoint(x: 0, y: h - arr[0])
            if continuePath { path.addLine(to: first) } else { path.move(to: first) }
            if arr.count > 2 {
                for i in 1..<(arr.count - 1) {
                    let xc = CGFloat(i) * Self.binStep, yc = h - arr[i]
                    let xn = CGFloat(i + 1) * Self.binStep, yn = h - arr[i + 1]
                    path.addQuadCurve(to: CGPoint(x: (xc + xn) * 0.5, y: (yc + yn) * 0.5), control: CGPoint(x: xc, y: yc))
                }
            }
            path.addLine(to: CGPoint(x: CGFloat(arr.count - 1) * Self.binStep, y: h - arr[arr.count - 1]))
        }

        // 后层冷冬蓝远景雪丘。
        ctx.saveGState()
        let backPath = CGMutablePath()
        backPath.move(to: CGPoint(x: 0, y: h))
        traceTop(of: backDrift, continuePath: true, into: backPath)
        backPath.addLine(to: CGPoint(x: w, y: h))
        backPath.closeSubpath()
        ctx.addPath(backPath)
        ctx.clip()
        if let bg = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(srgbRed: 159 / 255, green: 182 / 255, blue: 212 / 255, alpha: isSubtle ? 0.28 : 0.46).cgColor,
                NSColor(srgbRed: 118 / 255, green: 144 / 255, blue: 178 / 255, alpha: 0.22).cgColor,
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: h - 28), end: CGPoint(x: 0, y: h), options: [])
        }
        ctx.restoreGState()

        // 前层饱满乳白近景雪坡 + 两侧微暖散景反光。
        ctx.saveGState()
        let frontPath = CGMutablePath()
        frontPath.move(to: CGPoint(x: 0, y: h))
        traceTop(of: frontDrift, continuePath: true, into: frontPath)
        frontPath.addLine(to: CGPoint(x: w, y: h))
        frontPath.closeSubpath()
        ctx.addPath(frontPath)
        ctx.clip()
        if let fg = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(srgbRed: 247 / 255, green: 250 / 255, blue: 1, alpha: isSubtle ? 0.68 : 0.94).cgColor,
                NSColor(srgbRed: 222 / 255, green: 234 / 255, blue: 249 / 255, alpha: isSubtle ? 0.58 : 0.88).cgColor,
                NSColor(srgbRed: 192 / 255, green: 210 / 255, blue: 234 / 255, alpha: isSubtle ? 0.48 : 0.82).cgColor,
            ] as CFArray,
            locations: [0, 0.52, 1]
        ) {
            ctx.drawLinearGradient(fg, start: CGPoint(x: 0, y: h - 22), end: CGPoint(x: 0, y: h), options: [])
        }
        if !isSubtle, let wg = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(srgbRed: 1, green: 214 / 255, blue: 132 / 255, alpha: 0.16).cgColor,
                NSColor(srgbRed: 1, green: 214 / 255, blue: 132 / 255, alpha: 0).cgColor,
            ] as CFArray,
            locations: [0, 1]
        ) {
            for gx in [CGFloat(64), w - 64] {
                let pt = CGPoint(x: gx, y: h - 6)
                ctx.drawRadialGradient(wg, startCenter: pt, startRadius: 2, endCenter: pt, endRadius: 92, options: [])
            }
        }
        ctx.restoreGState()

        // 顶部高光白脊与雪面微晶反光点。
        ctx.saveGState()
        let ridge = CGMutablePath()
        traceTop(of: frontDrift, continuePath: false, into: ridge)
        ctx.addPath(ridge)
        ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: isSubtle ? 0.62 : 0.94).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        if !isSubtle {
            ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.86).cgColor)
            for frac: CGFloat in [0.07, 0.14, 0.34, 0.62, 0.85, 0.93] {
                let gx = w * frac
                let gi = min(frontDrift.count - 1, max(0, Int((gx / Self.binStep).rounded())))
                let gy = h - frontDrift[gi] * 0.52
                ctx.fill(CGRect(x: gx - 1, y: gy - 1, width: 2, height: 2))
            }
        }
        ctx.restoreGState()
    }
}

// MARK: - S3-A 蓬松柔光顶沿积雪檐

/// 输入框与后台任务卡顶沿的 S3-A 蓬松积雪檐：带圆润微垂雪檐与向下柔投影，绝不遮挡文字与挂件。
@MainActor
final class ThemeSnowLedgeNSView: FlippedNSView {
    private struct LedgeCurve {
        let x0: CGFloat
        let x1: CGFloat
        let y: CGFloat
        let maxH: CGFloat
        let maxLip: CGFloat
        var heights: [CGFloat]
        var lips: [CGFloat]
    }

    private static let binStep: CGFloat = 4

    let slotID: ThemeSlotID
    private let store: ThemeStore
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    var dockFrame: CGRect? { didSet { if dockFrame != oldValue { rebuildLedges() } } }
    var composerFrame: CGRect = .zero { didSet { if composerFrame != oldValue { rebuildLedges() } } }
    var dockRightAvoidWidth: CGFloat = 52 { didSet { if dockRightAvoidWidth != oldValue { rebuildLedges() } } }
    var composerRightAvoidWidth: CGFloat = 60 { didSet { if composerRightAvoidWidth != oldValue { rebuildLedges() } } }

    private var ledges: [LedgeCurve] = []
    private var accumulationSpec: ThemeAccumulationSpec?

    init(slotID: ThemeSlotID = .chatSideMargins, store: ThemeStore? = nil) {
        self.slotID = slotID
        self.store = store ?? .shared
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        clipsToBounds = false
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: self.store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme() {
        accumulationSpec = extractAccumulation(from: store.active.slot(slotID))
        rebuildLedges()
    }

    private func extractAccumulation(from spec: ThemeSlotSpec?) -> ThemeAccumulationSpec? {
        guard let spec else { return nil }
        if spec.kind == .particles { return spec.accumulation }
        if spec.kind == .composite {
            return spec.layers?.first { $0.kind == .particles }?.accumulation
        }
        return nil
    }

    private var shouldShow: Bool {
        guard !store.active.isDefault,
              store.ornamentLevel != .off,
              let accum = accumulationSpec,
              !(accum.surfaceLedges ?? []).isEmpty else { return false }
        return true
    }

    /// 供 ThemeSnowfallNSView 回调：雪粒落到顶沿时做微量高斯平滑堆积。
    @discardableResult
    func acceptParticle(atX x: CGFloat, y: CGFloat) -> Bool {
        guard shouldShow, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        let isSubtle = store.ornamentLevel == .subtle
        for idx in ledges.indices {
            let l = ledges[idx]
            if x >= l.x0 + 4 && x <= l.x1 - 4 && y >= l.y - 6 && y <= l.y + 3 {
                let bin = min(l.heights.count - 1, max(0, Int(((x - l.x0) / Self.binStep).rounded())))
                let cap = isSubtle ? l.maxH * 0.5 : min(ThemeAccumulationSpec.maxLedgeHeight, l.maxH + 1.2)
                let start = max(0, bin - 4)
                let end = min(l.heights.count - 1, bin + 4)
                let amount: CGFloat = isSubtle ? 0.08 : 0.22
                for j in start...end {
                    let d = CGFloat(j - bin) / 2.4
                    ledges[idx].heights[j] = min(cap, ledges[idx].heights[j] + amount * exp(-d * d))
                }
                needsDisplay = true
                return true
            }
        }
        return false
    }

    private func rebuildLedges() {
        guard shouldShow, let accum = accumulationSpec else {
            ledges = []
            isHidden = true
            return
        }
        let maxH = accum.clampedLedgeHeight
        let maxLip = accum.clampedLedgeLip
        let isSubtle = store.ornamentLevel == .subtle
        let surfaceSet = Set(accum.surfaceLedges ?? [])

        var built: [LedgeCurve] = []
        let hasDock = dockFrame.map { $0.height > 4 && $0.width > 40 } ?? false

        if hasDock, let dRect = dockFrame, composerFrame.width > 40 {
            if surfaceSet.contains("dock.top") {
                let dx0 = dRect.minX + 8
                let dx1 = dRect.maxX - dockRightAvoidWidth
                if dx1 - dx0 > 40 {
                    built.append(makeCurve(x0: dx0, x1: dx1, y: dRect.minY, maxH: min(13.5, maxH), maxLip: min(4.0, maxLip), isSubtle: isSubtle))
                }
            }
            if surfaceSet.contains("composer.top") {
                let kx0 = composerFrame.minX + 6
                let kx1 = dRect.minX + 12
                if kx1 - kx0 > 6 {
                    built.append(makeCurve(x0: kx0, x1: kx1, y: composerFrame.minY, maxH: min(7.5, maxH), maxLip: min(3.0, maxLip), isSubtle: isSubtle))
                }
            }
        } else if composerFrame.width > 40,
                  surfaceSet.contains("composer.top") || surfaceSet.contains("dispatchBar.top") {
            let kx0 = composerFrame.minX + 12
            let kx1 = composerFrame.maxX - composerRightAvoidWidth
            if kx1 - kx0 > 40 {
                built.append(makeCurve(x0: kx0, x1: kx1, y: composerFrame.minY, maxH: maxH, maxLip: maxLip, isSubtle: isSubtle))
            }
        }

        ledges = built
        isHidden = built.isEmpty
        needsDisplay = true
    }

    private func makeCurve(x0: CGFloat, x1: CGFloat, y: CGFloat, maxH: CGFloat, maxLip: CGFloat, isSubtle: Bool) -> LedgeCurve {
        let count = max(2, Int(ceil((x1 - x0) / Self.binStep)) + 1)
        var heights = [CGFloat](repeating: 0, count: count)
        var lips = [CGFloat](repeating: 0, count: count)
        for i in 0..<count {
            let t = CGFloat(i) / CGFloat(count - 1)
            let env = pow(sin(t * .pi), 0.52)
            let wave = maxH * 0.78 + 2.4 * sin(t * 10.5 + 0.4) + 1.3 * cos(t * 21.5)
            let lipWave = maxLip * 0.72 + maxLip * 0.28 * sin(t * 17.5 + 0.9)
            heights[i] = min(maxH, max(0, wave * env * (isSubtle ? 0.42 : 1.0)))
            lips[i] = min(maxLip, max(0, lipWave * pow(sin(t * .pi), 0.75) * (isSubtle ? 0.45 : 1.0)))
        }
        return LedgeCurve(x0: x0, x1: x1, y: y, maxH: maxH, maxLip: maxLip, heights: heights, lips: lips)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, shouldShow, !ledges.isEmpty else { return }
        let isSubtle = store.ornamentLevel == .subtle
        let space = CGColorSpaceCreateDeviceRGB()

        for l in ledges {
            let n = l.heights.count
            guard n >= 2 else { continue }

            let bodyPath = CGMutablePath()
            bodyPath.move(to: CGPoint(x: l.x0, y: l.y - l.heights[0]))
            if n > 2 {
                for i in 1..<(n - 1) {
                    let xc = l.x0 + CGFloat(i) * Self.binStep, yc = l.y - l.heights[i]
                    let xn = l.x0 + CGFloat(i + 1) * Self.binStep, yn = l.y - l.heights[i + 1]
                    bodyPath.addQuadCurve(to: CGPoint(x: (xc + xn) * 0.5, y: (yc + yn) * 0.5), control: CGPoint(x: xc, y: yc))
                }
            }
            bodyPath.addLine(to: CGPoint(x: l.x0 + CGFloat(n - 1) * Self.binStep, y: l.y - l.heights[n - 1]))
            for i in stride(from: n - 1, through: 1, by: -1) {
                let xc = l.x0 + CGFloat(i) * Self.binStep, yc = l.y + l.lips[i]
                let xp = l.x0 + CGFloat(i - 1) * Self.binStep, yp = l.y + l.lips[i - 1]
                bodyPath.addQuadCurve(to: CGPoint(x: (xc + xp) * 0.5, y: (yc + yp) * 0.5), control: CGPoint(x: xc, y: yc))
            }
            bodyPath.addLine(to: CGPoint(x: l.x0, y: l.y + l.lips[0]))
            bodyPath.closeSubpath()

            // 先绘柔和向下投影，再裁剪填充乳白到浅冬蓝立体雪峰。
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -2.5), blur: 5, color: NSColor.black.withAlphaComponent(0.44).cgColor)
            ctx.addPath(bodyPath)
            ctx.setFillColor(NSColor(srgbRed: 222 / 255, green: 235 / 255, blue: 250 / 255, alpha: isSubtle ? 0.64 : 0.92).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(bodyPath)
            ctx.clip()
            if let grad = CGGradient(
                colorsSpace: space,
                colors: [
                    NSColor(srgbRed: 249 / 255, green: 252 / 255, blue: 1, alpha: isSubtle ? 0.74 : 0.96).cgColor,
                    NSColor(srgbRed: 222 / 255, green: 235 / 255, blue: 250 / 255, alpha: isSubtle ? 0.64 : 0.92).cgColor,
                    NSColor(srgbRed: 186 / 255, green: 207 / 255, blue: 234 / 255, alpha: isSubtle ? 0.56 : 0.88).cgColor,
                ] as CFArray,
                locations: [0, 0.62, 1]
            ) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: 0, y: l.y - l.maxH),
                    end: CGPoint(x: 0, y: l.y + l.maxLip + 1),
                    options: []
                )
            }
            ctx.restoreGState()

            // 顶部高光亮脊。
            ctx.saveGState()
            let ridge = CGMutablePath()
            ridge.move(to: CGPoint(x: l.x0, y: l.y - l.heights[0]))
            if n > 2 {
                for i in 1..<(n - 1) {
                    let xc = l.x0 + CGFloat(i) * Self.binStep, yc = l.y - l.heights[i]
                    let xn = l.x0 + CGFloat(i + 1) * Self.binStep, yn = l.y - l.heights[i + 1]
                    ridge.addQuadCurve(to: CGPoint(x: (xc + xn) * 0.5, y: (yc + yn) * 0.5), control: CGPoint(x: xc, y: yc))
                }
            }
            ridge.addLine(to: CGPoint(x: l.x0 + CGFloat(n - 1) * Self.binStep, y: l.y - l.heights[n - 1]))
            ctx.addPath(ridge)
            ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: isSubtle ? 0.68 : 0.96).cgColor)
            ctx.setLineWidth(1.45)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }
}

/// 确定性伪随机数生成器，保证离屏快照与 ReduceMotion 每次出图雪景分布稳定。
private struct SeededGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }

    mutating func nextCGFloat() -> CGFloat {
        CGFloat((next() >> 33) & 0x7FFFFFFF) / CGFloat(0x7FFFFFFF)
    }
}

// MARK: - 全窗短时切肤飘雪彩带（window.ambientOverlay）

/// 运行时切换至非默认主题时触发一次 2.5s 透传飘雪彩带，平时隐藏零空转。
@MainActor
final class ThemeAmbientBurstNSView: WaiAnimatedNSView {
    private struct Piece {
        var x: CGFloat
        var y: CGFloat
        var vx: CGFloat
        var vy: CGFloat
        var width: CGFloat
        var height: CGFloat
        var rotation: CGFloat
        var vrot: CGFloat
        var isDot: Bool
        var color: CGColor
    }

    private static let duration: TimeInterval = 2.5
    private static let fadeStart: TimeInterval = 1.9
    private static let frameInterval: TimeInterval = 1.0 / 30.0

    private let store: ThemeStore
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var frameTimer: Timer?
    private var lastThemeID: String
    private var burstStart: CFTimeInterval = 0
    private var pieces: [Piece] = []

    init(store: ThemeStore? = nil) {
        let resolved = store ?? .shared
        self.store = resolved
        self.lastThemeID = resolved.active.id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        clipsToBounds = true
        isHidden = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: self.store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleThemeChange() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        frameTimer?.invalidate()
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func visibilityDidChange() {
        if !isEffectivelyVisible {
            stopBurst()
        }
    }

    func triggerBurst() {
        guard !store.active.isDefault,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              isEffectivelyVisible,
              bounds.width > 20, bounds.height > 20 else {
            stopBurst()
            return
        }
        let spec = store.active.slot(.windowAmbientOverlay)
        let count = min(ThemeSlotSpec.maxParticleCount, max(16, spec?.count ?? 48))
        let palette = (spec?.colors ?? ["#FFB81C", "#FFE8A3", "#BA0C2F", "#2B7A58", "#F4F8FF"])
            .compactMap(ThemeColor.init(hex:))
        guard !palette.isEmpty else { return }

        var next: [Piece] = []
        next.reserveCapacity(count)
        for i in 0..<count {
            next.append(Piece(
                x: CGFloat.random(in: 0...bounds.width),
                y: CGFloat.random(in: -140 ... -12),
                vx: CGFloat.random(in: -1.4...1.4),
                vy: CGFloat.random(in: 3.0...5.6),
                width: CGFloat.random(in: 4.0...7.5),
                height: CGFloat.random(in: 3.0...5.5),
                rotation: CGFloat.random(in: 0...(.pi * 2)),
                vrot: CGFloat.random(in: -0.16...0.16),
                isDot: i % 2 == 0,
                color: palette[i % palette.count].cgColor
            ))
        }
        pieces = next
        burstStart = CACurrentMediaTime()
        isHidden = false
        needsDisplay = true
        frameTimer?.invalidate()
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepBurst() }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func handleThemeChange() {
        let nextID = store.active.id
        guard nextID != lastThemeID else { return }
        lastThemeID = nextID
        if store.active.isDefault {
            stopBurst()
        } else {
            triggerBurst()
        }
    }

    private func stepBurst() {
        let elapsed = CACurrentMediaTime() - burstStart
        guard elapsed < Self.duration, isEffectivelyVisible else {
            stopBurst()
            return
        }
        for i in pieces.indices {
            pieces[i].x += pieces[i].vx
            pieces[i].y += pieces[i].vy
            pieces[i].rotation += pieces[i].vrot
        }
        needsDisplay = true
    }

    private func stopBurst() {
        frameTimer?.invalidate()
        frameTimer = nil
        pieces.removeAll()
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !pieces.isEmpty else { return }
        let elapsed = CACurrentMediaTime() - burstStart
        let alpha: CGFloat = elapsed > Self.fadeStart
            ? max(0, 1 - CGFloat((elapsed - Self.fadeStart) / (Self.duration - Self.fadeStart)))
            : 1
        ctx.setAlpha(alpha)
        for p in pieces {
            ctx.saveGState()
            ctx.translateBy(x: p.x, y: p.y)
            ctx.rotate(by: p.rotation)
            ctx.setFillColor(p.color)
            if p.isDot {
                let r = p.width * 0.45
                ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
            } else {
                ctx.fill(CGRect(x: -p.width / 2, y: -p.height / 2, width: p.width, height: p.height))
            }
            ctx.restoreGState()
        }
    }
}

// MARK: - SwiftUI 主题桥接原语（供 Home / Wiki / Spaces 直接复用）

/// 顶部无缝暖夜椭圆径向柔光，与会话区 ThemeSnowfallNSView.drawTopAmbientGlow 同源。
struct ThemeHeaderGlowOverlay: View {
    @ObservedObject private var store = ThemeStore.shared

    var body: some View {
        if !store.active.isDefault {
            Canvas { ctx, size in
                ctx.withCGContext { cg in
                    ThemeSnowfallNSView.drawTopAmbientGlow(in: cg, width: size.width, theme: store.active)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

/// 顶栏底缘 1px 主题渐变光丝（window.headerHairline），默认暗黑时保持透明。
struct ThemeHeaderHairlineOverlay: View {
    @ObservedObject private var store = ThemeStore.shared

    var body: some View {
        if !store.active.isDefault, let spec = store.active.slot(.windowHeaderHairline) {
            let colors: [Color] = {
                let parsed = (spec.colors ?? []).compactMap { ThemeColor(hex: $0)?.swiftUIColor }
                if parsed.count >= 2 { return parsed }
                return [
                    store.active.tokens.accentSecondary.withAlpha(0.24).swiftUIColor,
                    store.active.tokens.accent.withAlpha(0.72).swiftUIColor,
                    store.active.tokens.accentSecondary.withAlpha(0.68).swiftUIColor,
                    store.active.tokens.accent.withAlpha(0.72).swiftUIColor,
                    store.active.tokens.accentSecondary.withAlpha(0.24).swiftUIColor,
                ]
            }()
            LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                .opacity(spec.opacity ?? 1.0)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
    }
}

/// ThemeSlotNSView 的 SwiftUI 包装器，支持任意槽位声明式挂载。
struct ThemeSlotSwiftUIView: NSViewRepresentable {
    let slotID: ThemeSlotID
    var currentGutter: CGFloat? = nil
    var mirrorsHorizontally: Bool = false

    func makeNSView(context: Context) -> ThemeSlotNSView {
        let view = ThemeSlotNSView(slotID: slotID)
        view.currentGutter = currentGutter
        view.mirrorsHorizontally = mirrorsHorizontally
        return view
    }

    func updateNSView(_ view: ThemeSlotNSView, context: Context) {
        view.currentGutter = currentGutter
        view.mirrorsHorizontally = mirrorsHorizontally
    }
}

/// ThemeSnowfallNSView 的 SwiftUI 包装器，供 Home 看板复用雪花、彩灯、散景与双层底雪。
struct ThemeSnowfallSwiftUIView: NSViewRepresentable {
    var slotID: ThemeSlotID = .homeMarginsAndTimeline
    var gutterWidth: CGFloat = 140
    var shelterRange: ClosedRange<CGFloat>? = nil
    var showsBokehAndTrees: Bool = true
    var showsBottomDrift: Bool = true
    var densityScale: CGFloat = 0.78
    var onParticleNearLedge: ((CGFloat, CGFloat) -> Bool)? = nil

    func makeNSView(context: Context) -> ThemeSnowfallNSView {
        let view = ThemeSnowfallNSView(slotID: slotID)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: ThemeSnowfallNSView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: ThemeSnowfallNSView) {
        view.gutterWidth = gutterWidth
        view.shelterRange = shelterRange
        view.showsBokehAndTrees = showsBokehAndTrees
        view.showsBottomDrift = showsBottomDrift
        view.densityScale = densityScale
        view.onParticleNearLedge = onParticleNearLedge
    }
}

/// ThemeSnowLedgeNSView 的 SwiftUI 包装器，供 Home 底部派活栏复用顶沿蓬松积雪檐。
struct ThemeSnowLedgeSwiftUIView: NSViewRepresentable {
    var slotID: ThemeSlotID = .homeMarginsAndTimeline
    var dockFrame: CGRect? = nil
    var composerFrame: CGRect = .zero
    var composerRightAvoidWidth: CGFloat = 36

    func makeNSView(context: Context) -> ThemeSnowLedgeNSView {
        let view = ThemeSnowLedgeNSView(slotID: slotID)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: ThemeSnowLedgeNSView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: ThemeSnowLedgeNSView) {
        view.dockFrame = dockFrame
        view.composerFrame = composerFrame
        view.composerRightAvoidWidth = composerRightAvoidWidth
    }
}
