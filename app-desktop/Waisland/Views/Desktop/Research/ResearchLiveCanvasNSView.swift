import AppKit
import QuartzCore

/// 科研工作区上方的纯 AppKit 智能体进行时画布，沿用首页画布视觉语言与动效规范。
@MainActor
final class ResearchLiveCanvasNSView: FlippedNSView {
    var onSelectMember: ((String) -> Void)?

    private let headerDot = ResearchStatusDotNSView(color: WaiNSInk.running, size: 7, breathing: true, glowing: true)
    private let titleLabel = NSTextField(labelWithString: "智能体进行时画布")
    private let hintLabel = NSTextField(labelWithString: "· 点击节点在右侧面板查看详情")
    private let summaryLabel = NSTextField(labelWithString: "")

    private let stageView = FlippedNSView()
    private let motionLayerView = ResearchCanvasMotionNSView()
    private var nodeViews: [String: ResearchCanvasNodeNSView] = [:]

    private var graph: ResearchCanvasGraph?
    private var selectedMemberID: String?
    private var nodeFrames: [String: CGRect] = [:]
    private var groupBoxFrame: CGRect = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ResearchInk.canvasBg.cgColor
        layer?.borderColor = ResearchInk.hairline.cgColor
        layer?.borderWidth = 1

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ResearchInk.textSecondary
        titleLabel.configureSingleLine()

        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = ResearchInk.textMuted
        hintLabel.configureSingleLine(truncation: .byTruncatingTail)

        summaryLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        summaryLabel.textColor = ResearchInk.textMuted
        summaryLabel.alignment = .right
        summaryLabel.configureSingleLine(truncation: .byTruncatingTail)

        stageView.wantsLayer = true
        stageView.clipsToBounds = false
        stageView.addSubview(motionLayerView)

        addSubview(headerDot)
        addSubview(titleLabel)
        addSubview(hintLabel)
        addSubview(summaryLabel)
        addSubview(stageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(graph: ResearchCanvasGraph, selectedMemberID: String?) {
        let graphChanged = self.graph != graph
        let selectionChanged = self.selectedMemberID != selectedMemberID
        guard graphChanged || selectionChanged else { return }

        self.graph = graph
        self.selectedMemberID = selectedMemberID

        headerDot.configure(workerState: graph.hub.state, size: 7)
        summaryLabel.stringValue = graph.summary

        let nodes = graph.allNodes
        let validIDs = Set(nodes.map(\.id))
        for (id, view) in nodeViews where !validIDs.contains(id) {
            view.removeFromSuperview()
            nodeViews.removeValue(forKey: id)
        }
        for node in nodes {
            let view = nodeViews[node.id] ?? {
                let card = ResearchCanvasNodeNSView(nodeID: node.id)
                card.onSelect = { [weak self] id in self?.onSelectMember?(id) }
                stageView.addSubview(card)
                nodeViews[node.id] = card
                return card
            }()
            view.configure(node: node, selected: selectedMemberID == node.id)
        }
        needsLayout = true
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let workerCount = max(1, graph?.workers.count ?? 1)
        let stageH = Self.stageHeight(workerCount: workerCount, hasBg: !(graph?.backgroundWatchers.isEmpty ?? true))
        return 14 + 22 + 12 + stageH + 16
    }

    private static func stageHeight(workerCount: Int, hasBg: Bool) -> CGFloat {
        let rowsH = CGFloat(workerCount) * 54 + CGFloat(max(0, workerCount - 1)) * 14 + 42
        let bgMin: CGFloat = hasBg ? 216 : 168
        return max(218, max(rowsH, bgMin))
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 40 else { return }

        let padX: CGFloat = 18
        let barY: CGFloat = 14
        let barH: CGFloat = 22

        headerDot.frame = NSRect(x: padX, y: barY + floor((barH - 7) / 2), width: 7, height: 7)
        let titleW = titleLabel.fittedWidth
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: padX + 14, y: barY + floor((barH - titleH) / 2), width: titleW, height: titleH)

        let sumW = min(summaryLabel.fittedWidth, max(80, w * 0.44))
        let sumH = summaryLabel.fittedHeight
        summaryLabel.frame = NSRect(x: w - padX - sumW, y: barY + floor((barH - sumH) / 2), width: sumW, height: sumH)

        let hintX = titleLabel.frame.maxX + 8
        let hintW = max(0, summaryLabel.frame.minX - 10 - hintX)
        let hintH = hintLabel.fittedHeight
        hintLabel.isHidden = hintW < 64
        hintLabel.frame = NSRect(x: hintX, y: barY + floor((barH - hintH) / 2), width: hintW, height: hintH)

        let stageY = barY + barH + 12
        let stageW = max(1, w - padX * 2)
        let stageH = max(140, bounds.height - stageY - 16)
        stageView.frame = NSRect(x: padX, y: stageY, width: stageW, height: stageH)
        motionLayerView.frame = stageView.bounds

        layoutGraphNodes(in: stageView.bounds)
    }

    private func layoutGraphNodes(in stageBounds: CGRect) {
        guard let graph else { return }
        let w = stageBounds.width
        let h = stageBounds.height
        nodeFrames.removeAll(keepingCapacity: true)

        let hasBg = !graph.backgroundWatchers.isEmpty
        let leftColW = min(236, max(172, floor(w * 0.34)))
        let groupX = max(leftColW + 40, floor(w * 0.40))
        let groupW = max(160, w - groupX - 4)
        groupBoxFrame = CGRect(x: groupX, y: 2, width: groupW, height: max(100, h - 6))

        let hubH: CGFloat = 62
        let hubY: CGFloat = hasBg ? max(22, floor((h - 148) / 2)) : floor((h - hubH) / 2)
        let hubFrame = CGRect(x: 6, y: hubY, width: leftColW, height: hubH)
        nodeFrames[graph.hub.id] = hubFrame
        nodeViews[graph.hub.id]?.frame = hubFrame

        if hasBg {
            let bgH: CGFloat = 54
            var bgY = min(h - bgH - 8, hubFrame.maxY + 38)
            for watcher in graph.backgroundWatchers {
                let f = CGRect(x: 6, y: bgY, width: leftColW, height: bgH)
                nodeFrames[watcher.id] = f
                nodeViews[watcher.id]?.frame = f
                bgY += bgH + 10
            }
        }

        let workers = graph.workers
        let workerX = groupX + 14
        let workerW = max(140, groupW - 28)
        let workerH: CGFloat = 54
        let gap: CGFloat = 14
        let totalWorkersH = CGFloat(workers.count) * workerH + CGFloat(max(0, workers.count - 1)) * gap
        let availGroupH = max(workerH, groupBoxFrame.height - 30)
        var wy = groupBoxFrame.minY + 28 + max(0, floor((availGroupH - totalWorkersH) / 2))
        for worker in workers {
            let f = CGRect(x: workerX, y: wy, width: workerW, height: workerH)
            nodeFrames[worker.id] = f
            nodeViews[worker.id]?.frame = f
            wy += workerH + gap
        }

        motionLayerView.update(graph: graph, frames: nodeFrames, groupBox: groupBoxFrame)
    }

    var hubStateForTesting: ResearchWorkerState? { graph?.hub.state }
    var hubSubtitleForTesting: String? { graph?.hub.subtitle }
    var workerStatesForTesting: [String: ResearchWorkerState] {
        guard let graph else { return [:] }
        return Dictionary(uniqueKeysWithValues: (graph.workers + graph.backgroundWatchers).map { ($0.id, $0.state) })
    }
    var isAnimatingForTesting: Bool { motionLayerView.isAnimatingForTesting }
}

/// 画布底层绘制与动效（虚线分组框、贝塞尔连线与箭头、后台橙晕、在跑节点扫光）。
@MainActor
private final class ResearchCanvasMotionNSView: WaiAnimatedNSView {
    private var graph: ResearchCanvasGraph?
    private var frames: [String: CGRect] = [:]
    private var groupBox: CGRect = .zero
    private nonisolated(unsafe) var animTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        animTimer?.invalidate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(graph: ResearchCanvasGraph, frames: [String: CGRect], groupBox: CGRect) {
        self.graph = graph
        self.frames = frames
        self.groupBox = groupBox
        syncTimer()
        needsDisplay = true
    }

    override func visibilityDidChange() {
        syncTimer()
    }

    var isAnimatingForTesting: Bool { animTimer != nil }

    private var needsMotion: Bool {
        guard let graph else { return false }
        return graph.workers.contains(where: { $0.state == .working })
            || graph.backgroundWatchers.contains(where: { $0.state == .background || $0.state == .working })
    }

    private func syncTimer() {
        let shouldRun = isEffectivelyVisible && needsMotion
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldRun {
            guard animTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            }
            RunLoop.main.add(timer, forMode: .common)
            animTimer = timer
        } else {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let graph else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let t = reduced ? 0 : Date().timeIntervalSinceReferenceDate

        drawGroupBox(in: ctx, title: graph.groupTitle)
        drawBackgroundHalos(in: ctx, graph: graph, t: t, reduced: reduced)
        drawEdges(in: ctx, graph: graph, t: t, reduced: reduced)
        drawWorkerSweeps(in: ctx, graph: graph, t: t, reduced: reduced)
    }

    private func wave(_ t: Double, period: Double) -> CGFloat {
        CGFloat(0.5 - 0.5 * cos(t * 2 * .pi / period))
    }

    private func drawGroupBox(in ctx: CGContext, title: String) {
        guard groupBox.width > 20, groupBox.height > 20 else { return }
        let path = CGPath(roundedRect: groupBox.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.018).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.15).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.strokePath()
        ctx.restoreGState()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.52),
        ]
        (title as NSString).draw(at: NSPoint(x: groupBox.minX + 14, y: groupBox.minY + 7), withAttributes: attrs)

        if let graph, graph.workers.isEmpty {
            let hintText: String
            if graph.hub.subtitle.contains("已暂停") {
                hintText = "已暂停 · 在下方输入消息即可续跑"
            } else if graph.hub.state == .done {
                hintText = "本课题小验证闭环已完成"
            } else if graph.hub.state == .working {
                hintText = "主控正在规划研究任务，即将派发并发子智能体"
            } else {
                hintText = "在下方确定研究方向后，自动派发并发子智能体"
            }
            let hint = hintText as NSString
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byTruncatingTail
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5),
                .foregroundColor: ResearchInk.textMuted,
                .paragraphStyle: para,
            ]
            let insetBox = groupBox.insetBy(dx: 16, dy: 0)
            let lineH = ceil(hint.size(withAttributes: hintAttrs).height)
            let hy = groupBox.minY + 24 + floor((groupBox.height - 24 - lineH) / 2)
            let rect = CGRect(x: insetBox.minX, y: hy, width: max(0, insetBox.width), height: lineH)
            hint.draw(in: rect, withAttributes: hintAttrs)
        }
    }

    private func drawBackgroundHalos(in ctx: CGContext, graph: ResearchCanvasGraph, t: Double, reduced: Bool) {
        for watcher in graph.backgroundWatchers where watcher.state == .background || watcher.state == .working {
            guard let rect = frames[watcher.id] else { continue }
            let spread: CGFloat = reduced ? 3 : 2 + 4 * wave(t, period: 1.8)
            let haloRect = rect.insetBy(dx: -spread, dy: -spread)
            let path = CGPath(roundedRect: haloRect, cornerWidth: 10 + spread, cornerHeight: 10 + spread, transform: nil)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.setFillColor(WaiNSInk.waiting.withAlphaComponent(0.16).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    private func drawEdges(in ctx: CGContext, graph: ResearchCanvasGraph, t: Double, reduced: Bool) {
        guard let hubRect = frames[graph.hub.id] else { return }

        // Hub -> 并发子智能体（流动蓝虚线或静态灰虚线）
        let start = CGPoint(x: hubRect.maxX, y: hubRect.midY)
        for worker in graph.workers {
            guard let targetRect = frames[worker.id] else { continue }
            let end = CGPoint(x: targetRect.minX - 4, y: targetRect.midY)
            let midX = start.x + (end.x - start.x) * 0.5
            let c1 = CGPoint(x: midX, y: start.y)
            let c2 = CGPoint(x: midX, y: end.y)

            let path = CGMutablePath()
            path.move(to: start)
            path.addCurve(to: end, control1: c1, control2: c2)

            ctx.saveGState()
            ctx.setLineCap(.round)
            if worker.edgeStyle == .flowing {
                let phase: CGFloat = reduced ? 0 : CGFloat(-(t * 24).truncatingRemainder(dividingBy: 20))
                ctx.setStrokeColor(WaiNSInk.running.cgColor)
                ctx.setLineWidth(1.8)
                ctx.setLineDash(phase: phase, lengths: [5, 5])
            } else {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.30).cgColor)
                ctx.setLineWidth(1.6)
                ctx.setLineDash(phase: 0, lengths: [4, 4])
            }
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            let arrowColor = worker.edgeStyle == .flowing
                ? WaiNSInk.running
                : NSColor(srgbRed: 0x6F / 255, green: 0x70 / 255, blue: 0x72 / 255, alpha: 1)
            drawArrowHead(in: ctx, tip: CGPoint(x: targetRect.minX - 1, y: end.y), from: c2, color: arrowColor)
        }

        // Hub -> 后台监听节点（橙色实线 + 箭头）
        for watcher in graph.backgroundWatchers {
            guard let bgRect = frames[watcher.id] else { continue }
            let p0 = CGPoint(x: min(hubRect.midX, bgRect.midX), y: hubRect.maxY)
            let p1 = CGPoint(x: p0.x, y: bgRect.minY - 4)
            let alpha: CGFloat = reduced ? 0.85 : (0.45 + 0.50 * (1 - wave(t, period: 1.8)))

            ctx.saveGState()
            ctx.setStrokeColor(WaiNSInk.waiting.withAlphaComponent(alpha).cgColor)
            ctx.setLineWidth(1.8)
            ctx.setLineCap(.round)
            ctx.move(to: p0)
            ctx.addLine(to: p1)
            ctx.strokePath()
            ctx.restoreGState()

            drawArrowHead(in: ctx, tip: CGPoint(x: p0.x, y: bgRect.minY - 1), from: p0, color: WaiNSInk.waiting)
        }
    }

    private func drawArrowHead(in ctx: CGContext, tip: CGPoint, from: CGPoint, color: NSColor) {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let length: CGFloat = 6
        let halfW: CGFloat = 3.5
        let base = CGPoint(x: tip.x - cos(angle) * length, y: tip.y - sin(angle) * length)
        let p = CGMutablePath()
        p.move(to: tip)
        p.addLine(to: CGPoint(x: base.x + sin(angle) * halfW, y: base.y - cos(angle) * halfW))
        p.addLine(to: CGPoint(x: base.x - sin(angle) * halfW, y: base.y + cos(angle) * halfW))
        p.closeSubpath()
        ctx.saveGState()
        ctx.setFillColor(color.cgColor)
        ctx.addPath(p)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func drawWorkerSweeps(in ctx: CGContext, graph: ResearchCanvasGraph, t: Double, reduced: Bool) {
        for worker in graph.workers where worker.state == .working {
            guard let rect = frames[worker.id] else { continue }
            let track = CGRect(x: rect.minX + 2, y: rect.maxY + 3, width: max(10, rect.width - 4), height: 2)
            let trackPath = CGPath(roundedRect: track, cornerWidth: 1, cornerHeight: 1, transform: nil)
            ctx.saveGState()
            ctx.addPath(trackPath)
            ctx.setFillColor(WaiNSInk.running.withAlphaComponent(0.22).cgColor)
            ctx.fillPath()

            if !reduced {
                let progress = CGFloat((t.truncatingRemainder(dividingBy: 1.6)) / 1.6)
                let barW = track.width * 0.40
                let x = track.minX - barW + (track.width + barW) * progress
                ctx.addPath(trackPath)
                ctx.clip()
                let bar = CGRect(x: x, y: track.minY, width: barW, height: 2)
                ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 1, cornerHeight: 1, transform: nil))
                ctx.setFillColor(WaiNSInk.running.cgColor)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }
    }
}

/// 画布上的单个可点击节点卡（Coordinator / 子智能体 / 后台监听）。
@MainActor
private final class ResearchCanvasNodeNSView: FlippedNSView {
    let nodeID: String
    var onSelect: ((String) -> Void)?

    private var node: ResearchCanvasNode?
    private var selectedNode = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)
    private let selectionRing = CALayer()
    private let spriteView = PixelLogoNSView(state: .running, size: 24)
    private let dotView = ResearchStatusDotNSView(size: 7)
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    init(nodeID: String) {
        self.nodeID = nodeID
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ResearchInk.nodeSurface.cgColor
        layer?.addSublayer(dashedBorder)

        selectionRing.cornerRadius = 12
        selectionRing.cornerCurve = .continuous
        selectionRing.borderWidth = 3
        selectionRing.borderColor = ResearchInk.runningRing.cgColor
        selectionRing.isHidden = true
        layer?.addSublayer(selectionRing)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ResearchInk.textPrimary
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        metaLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        metaLabel.textColor = ResearchInk.textMuted
        metaLabel.alignment = .right
        metaLabel.configureSingleLine(truncation: .byTruncatingTail)

        subtitleLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = ResearchInk.textSecondary
        subtitleLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(spriteView)
        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(metaLabel)
        addSubview(subtitleLabel)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func configure(node: ResearchCanvasNode, selected: Bool) {
        self.node = node
        self.selectedNode = selected

        let isHub = node.kind == .coordinator
        spriteView.isHidden = !isHub
        dotView.isHidden = isHub

        if isHub {
            spriteView.state = ResearchInk.dotState(for: node.state)
            titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
            titleLabel.stringValue = node.title
            metaLabel.isHidden = true
            subtitleLabel.font = .systemFont(ofSize: 12)
            subtitleLabel.stringValue = node.subtitle
        } else if node.kind == .backgroundWatcher {
            dotView.configure(workerState: node.state, size: 7)
            titleLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
            titleLabel.stringValue = node.title
            metaLabel.isHidden = true
            subtitleLabel.font = .systemFont(ofSize: 11.5)
            subtitleLabel.stringValue = node.tail ?? node.subtitle
        } else {
            dotView.configure(workerState: node.state, size: 7)
            titleLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
            titleLabel.stringValue = node.title
            metaLabel.isHidden = node.subtitle.isEmpty
            metaLabel.stringValue = node.subtitle
            subtitleLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            subtitleLabel.stringValue = node.tail ?? ""
        }
        setAccessibilityLabel(node.title)
        applyBorder()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionRing.frame = bounds.insetBy(dx: -2, dy: -2)
        CATransaction.commit()
        applyBorder()

        guard let node else { return }
        let padX: CGFloat = 12
        let titleH = titleLabel.fittedHeight
        let subH = subtitleLabel.fittedHeight
        let lineGap: CGFloat = 4
        let textTop = floor((h - (titleH + lineGap + subH)) / 2)

        if node.kind == .coordinator {
            spriteView.frame = NSRect(x: padX, y: floor((h - 24) / 2), width: 24, height: 24)
            let tx = padX + 24 + 10
            let tw = max(1, w - tx - padX)
            titleLabel.frame = NSRect(x: tx, y: textTop, width: tw, height: titleH)
            subtitleLabel.frame = NSRect(x: tx, y: textTop + titleH + lineGap, width: tw, height: subH)
        } else {
            dotView.frame = NSRect(x: padX, y: textTop + floor((titleH - 7) / 2), width: 7, height: 7)
            let titleX = padX + 14
            var titleRight = w - padX
            if !metaLabel.isHidden {
                let mw = min(metaLabel.fittedWidth, max(48, (w - padX * 2) * 0.42))
                let mh = metaLabel.fittedHeight
                metaLabel.frame = NSRect(x: w - padX - mw, y: textTop + floor((titleH - mh) / 2), width: mw, height: mh)
                titleRight = metaLabel.frame.minX - 8
            }
            titleLabel.frame = NSRect(x: titleX, y: textTop, width: max(1, titleRight - titleX), height: titleH)
            subtitleLabel.frame = NSRect(x: padX, y: textTop + titleH + lineGap, width: max(1, w - padX * 2), height: subH)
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
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true
        applyBorder()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyBorder()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onSelect?(nodeID)
        }
    }

    private func applyBorder() {
        guard let node else { return }
        let isBg = node.kind == .backgroundWatcher && !selectedNode
        let borderColor: NSColor
        if selectedNode {
            borderColor = WaiNSInk.running
        } else if hovering {
            borderColor = NSColor.white.withAlphaComponent(0.36)
        } else {
            switch node.state {
            case .working: borderColor = WaiNSInk.running.withAlphaComponent(0.72)
            case .background: borderColor = WaiNSInk.waiting.withAlphaComponent(0.78)
            case .done: borderColor = WaiNSInk.done.withAlphaComponent(0.52)
            case .failed: borderColor = ResearchInk.danger.withAlphaComponent(0.72)
            case .waiting: borderColor = NSColor.white.withAlphaComponent(0.18)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionRing.isHidden = !selectedNode
        if isBg {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        } else {
            layer?.borderWidth = 1
            layer?.borderColor = borderColor.cgColor
        }
        CATransaction.commit()
        DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 10, color: borderColor, visible: isBg)
    }
}
