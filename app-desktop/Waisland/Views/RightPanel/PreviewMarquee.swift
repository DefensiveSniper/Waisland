import AppKit
import Combine
import Quartz
import QuartzCore
import ScreenCaptureKit
import WebKit

/// 文件预览框选后，可将选区截图和注释一起加入会话草稿。

// MARK: - 图形

/// 虚线框加纸飞机，机头是光标的热点。坐标在 32×32 的画布上，左上为原点。
enum MarqueeArt {
    private static let edgeColor = NSColor(srgbRed: 0x8D / 255, green: 0xC8 / 255, blue: 0xEA / 255, alpha: 1)

    static let minimumSide: CGFloat = 6

    static func rect(from start: CGPoint, to point: CGPoint, in bounds: CGRect) -> CGRect {
        let x = min(max(point.x, 0), bounds.width), y = min(max(point.y, 0), bounds.height)
        return CGRect(x: min(start.x, x), y: min(start.y, y), width: abs(x - start.x), height: abs(y - start.y))
    }

    static func makeBox() -> CAShapeLayer {
        let boxLayer = CAShapeLayer()
        boxLayer.fillColor = Self.edgeColor.withAlphaComponent(0.16).cgColor
        boxLayer.strokeColor = Self.edgeColor.cgColor
        boxLayer.lineWidth = 1.5
        boxLayer.lineDashPattern = [5, 3.5]
        boxLayer.isHidden = true
        return boxLayer
    }

    static func update(_ boxLayer: CAShapeLayer, rect: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect {
            boxLayer.isHidden = false
            boxLayer.frame = rect
            boxLayer.path = CGPath(roundedRect: CGRect(origin: .zero, size: rect.size),
                                   cornerWidth: 2, cornerHeight: 2, transform: nil)
        } else {
            boxLayer.isHidden = true
        }
        CATransaction.commit()
    }

    static let frame = CGRect(x: 10, y: 11, width: 18, height: 16)
    private static let tip = CGPoint(x: 4, y: 4)
    private static let wingLeft = CGPoint(x: 9.1, y: 18.4)
    private static let notch = CGPoint(x: 12.8, y: 12.8)
    private static let wingRight = CGPoint(x: 18.4, y: 9.3)

    static var plane: CGPath {
        let path = CGMutablePath()
        path.addLines(between: [tip, wingLeft, notch, wingRight])
        path.closeSubpath()
        return path
    }

    static var fold: CGPath {
        let path = CGMutablePath()
        path.addLines(between: [notch, tip])
        return path
    }

    static let cursor = NSCursor(image: cursorImage, hotSpot: tip)

    private static var cursorImage: NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            drawCursor(context)
            return true
        }
    }

    /// 白描边托底，放在白纸和深色图片上都看得清。
    private static func drawCursor(_ context: CGContext) {
        let ink = CGColor(gray: 0.07, alpha: 1)
        let paper = CGColor(gray: 1, alpha: 1)
        let box = CGPath(roundedRect: frame, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        context.setLineJoin(.round)
        context.setLineCap(.butt)
        context.addPath(box)
        context.setStrokeColor(paper)
        context.setLineWidth(3)
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [3, 2.2])
        context.addPath(box)
        context.setStrokeColor(ink)
        context.setLineWidth(1.3)
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])

        context.addPath(plane)
        context.setStrokeColor(paper)
        context.setLineWidth(3.6)
        context.strokePath()
        context.addPath(plane)
        context.setFillColor(paper)
        context.fillPath()
        context.addPath(plane)
        context.setStrokeColor(ink)
        context.setLineWidth(1.4)
        context.strokePath()
        context.addPath(fold)
        context.setLineCap(.round)
        context.setLineWidth(1.1)
        context.strokePath()
    }

    /// 网页里的光标写法：预览页自己也要显示这个光标，否则 WebKit 会按文字改回 I 形。
    static let cssCursor: String = {
        let scale = 2
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32 * scale, pixelsHigh: 32 * scale,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return "crosshair" }
        context.translateBy(x: 0, y: CGFloat(32 * scale))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        drawCursor(context)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return "crosshair" }
        return "-webkit-image-set(url(\"data:image/png;base64,\(png.base64EncodedString())\") 2x) "
            + "\(Int(tip.x)) \(Int(tip.y)), crosshair"
    }()
}

// MARK: - 纯 AppKit 框选浮层

@MainActor
final class PreviewMarqueeOverlayNSView: FlippedNSView {
    let url: URL
    private let reply = PageReply()
    private let catcher = MarqueeCatcherView()
    private let boxLayer = MarqueeArt.makeBox()
    private var replyOverlay: PageReplyOverlayNSView?
    private var anchorCancellable: AnyCancellable?

    init(url: URL, surface: SurfaceState?, exit: @escaping () -> Void) {
        self.url = url
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true

        catcher.reply = reply
        catcher.showBox = { [weak self] rect in self?.updateBox(rect) }
        catcher.exit = exit
        addSubview(catcher)

        layer?.addSublayer(boxLayer)

        if let surface {
            let overlay = PageReplyOverlayNSView(reply: reply, source: { "来自文件预览 \(url.path)" }, surface: surface)
            addSubview(overlay)
            replyOverlay = overlay
        }

        reply.clearsDocumentSelection = { [weak self] in self?.updateBox(nil) }
        anchorCancellable = reply.$anchor
            .receive(on: DispatchQueue.main)
            .sink { [weak self] anchor in
                if anchor == nil { self?.updateBox(nil) }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        catcher.frame = bounds
        replyOverlay?.frame = bounds
    }

    func tearDown() {
        anchorCancellable?.cancel()
        anchorCancellable = nil
        reply.close()
    }

    private func updateBox(_ rect: CGRect?) {
        MarqueeArt.update(boxLayer, rect: rect)
    }
}

/// 接框选的鼠标；滚轮交给底下的预览，页面照常能滚。
final class MarqueeCatcherView: NSView {
    var reply: PageReply?
    var showBox: ((CGRect?) -> Void)?
    var exit: (() -> Void)?

    private var start: CGPoint?
    private var latest: CGRect?
    private var base: CGImage?
    private var waitingForBase = false
    private var drag = 0
    private var keyMonitor: Any?
    private var pointerMonitor: Any?
    private weak var markedPage: WKWebView?
    private var previewMarked = false
    private var wasOnReply = false
    private var tracking: NSTrackingArea?

    private static let baseDelay: Duration = .milliseconds(60)
    // 非零透明度背景拦住 WindowServer 跨进程图层命中测试，避免穿透到 QuickLook 的 NSRemoteView。
    private static let hitTestFill = CGColor(gray: 0, alpha: 1.0 / 255.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        wantsLayer = true
        layer?.backgroundColor = Self.hitTestFill
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = Self.hitTestFill
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: MarqueeArt.cursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if pointerIsHere { MarqueeArt.cursor.set() }
    }

    override func mouseEntered(with event: NSEvent) {
        if pointerIsHere { MarqueeArt.cursor.set() }
        markPage()
    }

    override func mouseExited(with event: NSEvent) {
        releaseCursor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeKeyMonitor()
            removePointerMonitor()
            releaseCursor()
            markedPage?.evaluateJavaScript("WAIOffice.setMarquee(null)", completionHandler: nil)
            markedPage = nil
            previewMarked = false
            return
        }
        installKeyMonitor()
        installPointerMonitor()
        DispatchQueue.main.async { [weak self] in self?.markPage() }
    }

    private func installPointerMonitor() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .cursorUpdate]) { [weak self] event in
            guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor else { return event }
            let point = event.locationInWindow
            guard self.bounds.contains(self.convert(point, from: nil)), self.isTopmost(at: point) else {
                self.wasOnReply = true
                return event
            }
            MarqueeArt.cursor.set()
            if !self.previewMarked { self.markPage() }
            let leavingReply = self.wasOnReply && event.type == .mouseMoved
            if event.type == .mouseMoved { self.wasOnReply = false }
            return leavingReply ? event : nil
        }
    }

    private func removePointerMonitor() {
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pointerMonitor = nil
    }

    private func isTopmost(at point: NSPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) === self
    }

    private var pointerIsHere: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        let point = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(point, from: nil)) else { return false }
        return isTopmost(at: point)
    }

    private func releaseCursor() {
        if NSCursor.current === MarqueeArt.cursor { NSCursor.arrow.set() }
    }

    private func markPage() {
        guard let found = preview() else { return }
        previewMarked = true
        guard let page = found as? WKWebView else { return }
        markedPage = page
        let cursor = (try? JSONEncoder().encode(MarqueeArt.cssCursor)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        page.evaluateJavaScript("WAIOffice.setMarquee(\(cursor))") { [weak self] _, error in
            if error != nil { self?.previewMarked = false }
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, event.window === self.window,
                  self.reply?.composing != true else { return event }
            if self.reply?.anchor != nil || self.start != nil {
                self.clear()
            } else {
                self.exit?()
            }
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func clear() {
        drag += 1
        start = nil
        latest = nil
        reply?.close()
        showBox?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        guard reply?.composing != true else { return }
        clear()
        start = convert(event.locationInWindow, from: nil)
        base = nil
        waitingForBase = !(preview() is WKWebView)
        guard waitingForBase else { return }
        let current = drag
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.baseDelay)
            guard let self, self.drag == current else { return }
            self.base = await self.captureWindow()
            guard self.drag == current else { return }
            self.waitingForBase = false
            if let latest = self.latest { self.showBox?(latest) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        MarqueeArt.cursor.set()
        let point = convert(event.locationInWindow, from: nil)
        let rect = MarqueeArt.rect(from: start, to: point, in: bounds)
        latest = rect
        if !waitingForBase { showBox?(rect) }
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        guard let rect = latest, rect.width >= MarqueeArt.minimumSide, rect.height >= MarqueeArt.minimumSide else {
            clear()
            return
        }
        let current = drag
        Task { @MainActor [weak self] in await self?.finish(rect, drag: current) }
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let page = preview() else { return }
        let inner = page.hitTest(page.superview?.convert(point, from: self) ?? point) ?? page
        inner.scrollWheel(with: event)
        if reply?.composing == true {
            showBox?(nil)
        } else if reply?.anchor != nil {
            clear()
        }
    }

    private func finish(_ rect: CGRect, drag current: Int) async {
        var image: CGImage?
        var detail = RegionDetail(text: "", label: "")
        if let page = preview() as? WKWebView {
            let area = convert(rect, to: page)
            let configuration = WKSnapshotConfiguration()
            configuration.rect = area
            let shot = try? await page.takeSnapshot(configuration: configuration)
            image = shot?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            detail = await Self.regionDetail(page, rect: area)
        } else {
            while waitingForBase, drag == current {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if let base {
                let scale = CGFloat(base.width) / max(bounds.width, 1)
                let crop = CGRect(x: rect.minX * scale, y: rect.minY * scale,
                                  width: rect.width * scale, height: rect.height * scale).integral
                image = base.cropping(to: crop)
            }
        }
        guard drag == current else { return }
        guard let image else {
            clear()
            return
        }
        let file = await Task.detached(priority: .userInitiated) {
            NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                .flatMap(PastedImageStore.savePNG)
        }.value
        guard let file else {
            if drag == current { clear() }
            return
        }
        guard drag == current, let reply else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let label = detail.label.isEmpty ? "框选区域" : detail.label + "框选区域"
        reply.documentSelected(PageReply.Anchor(target: .region(label: label, text: detail.text, image: file),
                                                first: rect, last: rect))
    }

    private struct RegionDetail {
        var text: String
        var label: String
    }

    private static func regionDetail(_ page: WKWebView, rect: CGRect) async -> RegionDetail {
        let script = "WAIOffice.regionText({x:\(rect.minX),y:\(rect.minY),width:\(rect.width),height:\(rect.height)})"
        let result = try? await page.evaluateJavaScript(script) as? [String: Any]
        return RegionDetail(text: result?["text"] as? String ?? "", label: result?["label"] as? String ?? "")
    }

    private func captureWindow() async -> CGImage? {
        guard let window else { return nil }
        let windowID = CGWindowID(window.windowNumber)
        let inWindow = convert(bounds, to: nil)
        let windowHeight = window.frame.height
        let sourceRect = CGRect(x: inWindow.minX, y: windowHeight - inWindow.maxY,
                                width: inWindow.width, height: inWindow.height)
        guard sourceRect.width > 1, sourceRect.height > 1,
              let content = try? await SCShareableContent.excludingDesktopWindows(
                  false, onScreenWindowsOnly: true),
              let scWindow = content.windows.first(where: { $0.windowID == windowID })
        else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(max(1, filter.pointPixelScale))
        cfg.sourceRect = sourceRect
        cfg.width = max(2, Int((sourceRect.width * scale).rounded()))
        cfg.height = max(2, Int((sourceRect.height * scale).rounded()))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    private func preview() -> NSView? {
        guard window != nil else { return nil }
        let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
        var ancestor = superview
        while let current = ancestor {
            if let found = Self.topmostPreview(in: current, at: center, excluding: self) { return found }
            ancestor = current.superview
        }
        return nil
    }

    private static func topmostPreview(in view: NSView, at point: CGPoint, excluding: NSView) -> NSView? {
        for child in view.subviews.reversed() where child !== excluding && !child.isHidden {
            guard child.convert(child.bounds, to: nil).contains(point) else { continue }
            if child is WKWebView || child is QLPreviewView { return child }
            if let found = topmostPreview(in: child, at: point, excluding: excluding) { return found }
        }
        return nil
    }
}
