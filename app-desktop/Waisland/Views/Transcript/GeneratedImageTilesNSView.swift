import AppKit
import QuartzCore

// MARK: - 生成图像媒体分流（256×256 画框 vs 普通 32pt 附图缩略图）

struct GeneratedImageTileItem: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case generating
        case completed(path: String)
    }

    let id: String
    let phase: Phase
}

enum GeneratedImageMedia {
    /// 把助手消息的媒体拆成两路：生图任务走 256×256 独立画框，其余附图与文件保留 32pt 附件条。
    static func partition(for message: ChatMessage) -> (tiles: [GeneratedImageTileItem], attachments: [URL]) {
        guard message.role == .assistant else {
            let urls = (message.imagePaths + message.filePaths).map { URL(fileURLWithPath: $0) }
            return ([], urls)
        }

        var tiles: [GeneratedImageTileItem] = []
        var claimedPaths = Set<String>()

        for step in message.steps where step.isImageGeneration {
            if let path = step.imagePath, !path.isEmpty {
                tiles.append(GeneratedImageTileItem(id: step.id, phase: .completed(path: path)))
                claimedPaths.insert(path)
            } else if message.isStreaming && step.state == .running {
                tiles.append(GeneratedImageTileItem(id: step.id, phase: .generating))
            }
        }

        var attachments: [URL] = []
        for path in message.imagePaths {
            if claimedPaths.contains(path) { continue }
            if isGeneratedImagePath(path) {
                tiles.append(GeneratedImageTileItem(id: "path:\(path)", phase: .completed(path: path)))
                claimedPaths.insert(path)
            } else {
                attachments.append(URL(fileURLWithPath: path))
            }
        }
        attachments.append(contentsOf: message.filePaths.map { URL(fileURLWithPath: $0) })
        return (tiles, attachments)
    }

    static func isGeneratedImagePath(_ path: String) -> Bool {
        path.contains("/generated_images/")
    }
}

// MARK: - 单个 256×256 pt 生图画框（C1 纯粹石墨灰 + 极淡「W」像素织机 → 原地翻折成图）

@MainActor
final class GeneratedImageTileNSView: WaiAnimatedNSView, ContextMenuHandling {
    static let preferredSide: CGFloat = 256
    private static let cornerRadius: CGFloat = 12
    private static let gridCount = 12
    private static let revealDuration: CFTimeInterval = 0.58

    // C1 纯粹石墨灰 Pantone 色阶：426 C 暗底 → Cool Gray 11 C → Cool Gray 10 C → 极淡 W 峰 Cool Gray 9 C。
    private static let c1Low:  (CGFloat, CGFloat, CGFloat) = (30 / 255, 31 / 255, 33 / 255)
    private static let c1Mid:  (CGFloat, CGFloat, CGFloat) = (44 / 255, 46 / 255, 50 / 255)
    private static let c1High: (CGFloat, CGFloat, CGFloat) = (66 / 255, 69 / 255, 74 / 255)
    private static let wPeak:  (CGFloat, CGFloat, CGFloat) = (98 / 255, 102 / 255, 110 / 255)
    private static let wBoost: CGFloat = 0.62
    private static let wScaleLift: CGFloat = 0.05

    // 12×12 居中对称 8×6「W」掩码（左右各 2 格、上下各 3 格）。
    private static let wMask: [[Bool]] = [
        "............",
        "............",
        "............",
        "..#......#..",
        "..#......#..",
        "..#..##..#..",
        "..#.#..#.#..",
        "..##....##..",
        "...#....#...",
        "............",
        "............",
        "............",
    ].map { $0.map { $0 == "#" } }

    let tileID: String
    private var phase: GeneratedImageTileItem.Phase
    private var completedURL: URL?
    private var fullImage: NSImage?
    private var squareCGImage: CGImage?
    private var revealStartTime: CFTimeInterval?
    private var animStartTime: CFTimeInterval = CACurrentMediaTime()
    private var currentTime: CFTimeInterval = CACurrentMediaTime()
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var popover: NSPopover?

    init(item: GeneratedImageTileItem) {
        self.tileID = item.id
        self.phase = item.phase
        super.init(frame: NSRect(x: 0, y: 0, width: Self.preferredSide, height: Self.preferredSide))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.clear.cgColor
        applyPhase(item.phase, animateReveal: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(to item: GeneratedImageTileItem) {
        guard item.phase != phase else { return }
        let wasGenerating = (phase == .generating)
        applyPhase(item.phase, animateReveal: wasGenerating)
    }

    private func applyPhase(_ newPhase: GeneratedImageTileItem.Phase, animateReveal: Bool) {
        phase = newPhase
        switch newPhase {
        case .generating:
            completedURL = nil
            fullImage = nil
            squareCGImage = nil
            revealStartTime = nil
            animStartTime = CACurrentMediaTime()
            currentTime = animStartTime
            hovering = false
            updateHoverBorder()
            window?.invalidateCursorRects(for: self)
        case .completed(let path):
            let url = URL(fileURLWithPath: path)
            completedURL = url
            let img = ImageCache.image(atPath: path)
            fullImage = img
            squareCGImage = img.flatMap(Self.croppedSquareCGImage(from:))
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if animateReveal && !reduced && squareCGImage != nil {
                revealStartTime = CACurrentMediaTime()
                currentTime = revealStartTime ?? CACurrentMediaTime()
            } else {
                revealStartTime = nil
            }
            window?.invalidateCursorRects(for: self)
        }
        syncDisplayLink()
        needsDisplay = true
    }

    override func visibilityDidChange() {
        syncDisplayLink()
    }

    private var needsAnimationLoop: Bool {
        switch phase {
        case .generating:
            return true
        case .completed:
            return revealStartTime != nil
        }
    }

    private func syncDisplayLink() {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldRun = needsAnimationLoop && isEffectivelyVisible && !reduced
        if shouldRun {
            guard displayLink == nil else { return }
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        currentTime = now
        if let start = revealStartTime, now - start >= Self.revealDuration {
            revealStartTime = nil
            syncDisplayLink()
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let side = min(bounds.width, bounds.height)
        guard side > 1 else { return }

        let revealT: CGFloat
        switch phase {
        case .generating:
            revealT = 0
        case .completed:
            if let start = revealStartTime {
                revealT = min(1, max(0, CGFloat((currentTime - start) / Self.revealDuration)))
            } else {
                revealT = 1
            }
        }

        if revealT >= 1 {
            drawSettledImage(in: ctx, side: side)
            return
        }

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 静态截图或减弱动态下取固定相位（t = 1.6s），保持极淡「W」轮廓柔和可见。
        let t: CGFloat = (reduced || displayLink == nil)
            ? 1.6
            : CGFloat(currentTime - animStartTime) * 1.5
        let breathRaw = max(0, sin(t * 0.92))
        let wBreath = pow(breathRaw, 1.85)

        let n = Self.gridCount
        let step = side / CGFloat(n)
        let maxDiag = CGFloat(2 * (n - 1))

        for r in 0..<n {
            for c in 0..<n {
                let diag = CGFloat(c + r) / maxDiag
                let cellReveal: CGFloat = revealT <= 0
                    ? 0
                    : Self.easeOutCubic((revealT * 1.45 - diag * 0.55) / 0.45)

                let x = CGFloat(c) * step
                let y = CGFloat(r) * step

                let primary = (sin(CGFloat(c + r) * 0.52 - t * 1.85) + 1) * 0.5
                let subtle = (cos(CGFloat(c - r) * 0.42 + t * 0.95) + 1) * 0.5
                let energy = primary * 0.78 + subtle * 0.22

                let wVis: CGFloat = Self.wMask[r][c]
                    ? wBreath * (0.48 + 0.52 * primary) * Self.wBoost
                    : 0

                let baseScale = min(1, 0.76 + energy * 0.18 + wVis * Self.wScaleLift)
                let scale: CGFloat = if cellReveal > 0 {
                    cellReveal < 0.5
                        ? baseScale * (1 - cellReveal * 0.34)
                        : 0.78 + (cellReveal - 0.5) * 0.44
                } else {
                    baseScale
                }
                let finalGap = (2.3 * (side / 256)) * (1 - cellReveal)
                let size = (step - finalGap) * (cellReveal >= 0.86 ? 1 : min(1, scale))
                let ox = x + (step - size) * 0.5
                let oy = y + (step - size) * 0.5
                let rad = (3.5 * (side / 256)) * (1 - cellReveal)
                let cellRect = CGRect(x: ox, y: oy, width: size, height: size)
                let path = CGPath(roundedRect: cellRect, cornerWidth: rad, cornerHeight: rad, transform: nil)

                if cellReveal < 0.5 || squareCGImage == nil {
                    var col = energy < 0.55
                        ? Self.mixColor(Self.c1Low, Self.c1Mid, t: energy / 0.55)
                        : Self.mixColor(Self.c1Mid, Self.c1High, t: (energy - 0.55) / 0.45)
                    if wVis > 0.01 {
                        col = Self.mixColor(col, Self.wPeak, t: min(1, wVis))
                    }
                    ctx.setFillColor(red: col.0, green: col.1, blue: col.2, alpha: 1)
                    ctx.addPath(path)
                    ctx.fillPath()
                } else if let cg = squareCGImage {
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.clip()
                    ctx.translateBy(x: 0, y: side)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
                    ctx.restoreGState()
                }
            }
        }
    }

    private func drawSettledImage(in ctx: CGContext, side: CGFloat) {
        if let cg = squareCGImage {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: side)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            ctx.restoreGState()
            return
        }
        // 历史会话的原图文件若已被移走，给静默深灰占位而非空白。
        ctx.setFillColor(red: 34 / 255, green: 36 / 255, blue: 40 / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        if let icon = waiSymbolImage("photo", pointSize: 28, weight: .regular) {
            let tinted = icon.tinted(with: NSColor.white.withAlphaComponent(0.35))
            let iw = tinted.size.width
            let ih = tinted.size.height
            tinted.draw(in: NSRect(x: (side - iw) * 0.5, y: (side - ih) * 0.5, width: iw, height: ih))
        }
    }

    // MARK: - 悬停与点击放大

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if fullImage != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard fullImage != nil, !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateHoverBorder()
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        updateHoverBorder()
    }

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        guard let item = copyImageItem() else { return false }
        let point = window.convertPoint(toScreen: locationInWindow)
        FloatingMenu.present([item], anchor: NSRect(origin: point, size: .zero), host: window)
        return true
    }

    func copyImageItem(pasteboard: NSPasteboard = .general) -> DeskMenuItem? {
        // 菜单打开时锁定完整原图，避免消息行复用后复制到另一张图。
        guard let fullImage else { return nil }
        return DeskMenuItem(title: "复制图片", icon: "photo.on.rectangle") {
            pasteboard.clearContents()
            pasteboard.writeObjects([fullImage])
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p), let fullImage, let url = completedURL else { return }
        presentEnlarged(fullImage, url: url)
    }

    private func updateHoverBorder() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if hovering && fullImage != nil {
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
        CATransaction.commit()
    }

    private func presentEnlarged(_ image: NSImage, url: URL) {
        if DesktopImagePreview.present(from: self, url: url, image: image) { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let maxSide: CGFloat = 560
        let raw = image.size
        let scale = min(1, min(maxSide / max(1, raw.width), maxSide / max(1, raw.height)))
        let imgSize = NSSize(width: max(48, ceil(raw.width * scale)), height: max(48, ceil(raw.height * scale)))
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

    // MARK: - Helpers

    private static func croppedSquareCGImage(from image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        if w == h { return cg }
        let side = min(w, h)
        let crop = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
        return cg.cropping(to: crop) ?? cg
    }

    private static func easeOutCubic(_ x: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, x))
        let inv = 1 - clamped
        return 1 - inv * inv * inv
    }

    private static func mixColor(
        _ a: (CGFloat, CGFloat, CGFloat),
        _ b: (CGFloat, CGFloat, CGFloat),
        t: CGFloat
    ) -> (CGFloat, CGFloat, CGFloat) {
        (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
    }
}

private extension NSImage {
    func tinted(with color: NSColor) -> NSImage {
        let copy = NSImage(size: size)
        copy.lockFocus()
        defer { copy.unlockFocus() }
        let rect = NSRect(origin: .zero, size: size)
        draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        return copy
    }
}

// MARK: - 256×256 生图画框容器（支持单张或多张自动换行，按 id 原地复用以衔接过渡动画）

@MainActor
final class GeneratedImageTilesNSView: FlippedNSView {
    private static let spacing: CGFloat = 10
    private var items: [GeneratedImageTileItem] = []
    private var tilesByID: [String: GeneratedImageTileNSView] = [:]
    private var orderedTiles: [GeneratedImageTileNSView] = []

    func reset() {
        items.removeAll()
        orderedTiles.forEach { $0.removeFromSuperview() }
        orderedTiles.removeAll()
        tilesByID.removeAll()
    }

    func configure(items newItems: [GeneratedImageTileItem]) {
        guard newItems != items else { return }
        items = newItems
        let keepIDs = Set(newItems.map(\.id))
        for (id, view) in tilesByID where !keepIDs.contains(id) {
            view.removeFromSuperview()
            tilesByID.removeValue(forKey: id)
        }
        orderedTiles = newItems.map { item in
            if let existing = tilesByID[item.id] {
                existing.update(to: item)
                return existing
            }
            let tile = GeneratedImageTileNSView(item: item)
            tilesByID[item.id] = tile
            addSubview(tile)
            return tile
        }
        needsLayout = true
    }

    private func tileSide(for maxWidth: CGFloat) -> CGFloat {
        min(GeneratedImageTileNSView.preferredSide, max(120, floor(maxWidth)))
    }

    func preferredSize(maxWidth: CGFloat) -> NSSize {
        guard !orderedTiles.isEmpty else { return .zero }
        let side = tileSide(for: maxWidth)
        let columns = max(1, Int(floor((maxWidth + Self.spacing) / (side + Self.spacing))))
        let usedCols = min(columns, orderedTiles.count)
        let rows = Int(ceil(Double(orderedTiles.count) / Double(usedCols)))
        let w = CGFloat(usedCols) * side + CGFloat(max(0, usedCols - 1)) * Self.spacing
        let h = CGFloat(rows) * side + CGFloat(max(0, rows - 1)) * Self.spacing
        return NSSize(width: min(maxWidth, w), height: h)
    }

    override func layout() {
        super.layout()
        guard !orderedTiles.isEmpty, bounds.width > 1 else { return }
        let side = tileSide(for: bounds.width)
        let columns = max(1, Int(floor((bounds.width + Self.spacing) / (side + Self.spacing))))
        for (idx, tile) in orderedTiles.enumerated() {
            let col = idx % columns
            let row = idx / columns
            let x = CGFloat(col) * (side + Self.spacing)
            let y = CGFloat(row) * (side + Self.spacing)
            tile.frame = NSRect(x: x, y: y, width: side, height: side)
        }
    }
}
