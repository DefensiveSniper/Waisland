import SwiftUI

/// Obsidian 风格的只读星空画布，支持平移、缩放和节点聚焦。
struct MemoryGraphCanvas: View {
    let scene: MemoryGraphScene
    @Binding var selectedID: String?
    let resetID: UUID
    let showSemanticLinks: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settledScale: CGFloat = 1
    @State private var settledOffset: CGSize = .zero
    @State private var semanticOpacity: CGFloat = 0
    @State private var cache = RenderCache()
    @GestureState private var liveScale: CGFloat = 1
    @GestureState private var liveOffset: CGSize = .zero

    private var scale: CGFloat { min(2.2, max(0.72, settledScale * liveScale)) }
    private var offset: CGSize {
        CGSize(width: settledOffset.width + liveOffset.width,
               height: settledOffset.height + liveOffset.height)
    }

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
                Canvas { context, size in
                    let seconds = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                    drawBackground(context: &context, size: size, seconds: seconds)
                    drawGraph(context: &context, size: size, seconds: seconds)
                }
            }
            .contentShape(Rectangle())
            .gesture(panGesture)
            .simultaneousGesture(zoomGesture)
            .simultaneousGesture(
                SpatialTapGesture().onEnded { event in
                    selectedID = hitTest(location: event.location, size: proxy.size)
                }
            )
        }
        .onChange(of: resetID) { _, _ in
            withAnimation(.easeOut(duration: 0.32)) {
                settledScale = 1
                settledOffset = .zero
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.35)) {
                semanticOpacity = showSemanticLinks ? 1 : 0
            }
        }
        .onChange(of: showSemanticLinks) { _, visible in
            withAnimation(.easeInOut(duration: 0.24)) {
                semanticOpacity = visible ? 1 : 0
            }
        }
    }

    /// 生成画布平移手势，并在结束时固化偏移量。
    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($liveOffset) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                settledOffset.width += value.translation.width
                settledOffset.height += value.translation.height
            }
    }

    /// 生成画布缩放手势，并把缩放限制在可读范围内。
    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .updating($liveScale) { value, state, _ in
                state = value
            }
            .onEnded { value in
                settledScale = min(2.2, max(0.72, settledScale * value))
            }
    }

    /// 绘制暗色空间背景与低对比度星尘。
    private func drawBackground(context: inout GraphicsContext, size: CGSize, seconds: TimeInterval) {
        let rect = CGRect(origin: .zero, size: size)
        context.fill(Path(rect), with: .color(Color(red: 0.035, green: 0.043, blue: 0.059)))

        for star in Self.stars {
            let x = star.ux * size.width
            let y = star.uy * size.height
            let twinkle = 0.16 + 0.18 * (sin(seconds * 0.55 + star.phase) + 1) / 2
            let dot = CGRect(x: x - star.radius, y: y - star.radius,
                             width: star.radius * 2, height: star.radius * 2)
            context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(twinkle)))
        }

        let center = transformed(CGPoint(x: size.width / 2, y: size.height / 2), size: size)
        let glowRect = CGRect(x: center.x - 210, y: center.y - 210, width: 420, height: 420)
        context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(colors: [Color.orange.opacity(0.055), .clear]),
                center: center,
                startRadius: 0,
                endRadius: 210
            )
        )
    }

    /// 依次绘制有向边、普通节点与当前选中节点，保持选中目标位于最上层。
    private func drawGraph(context: inout GraphicsContext, size: CGSize, seconds: TimeInterval) {
        let resolved = cache.resolve(scene: scene, size: size)
        let layout = resolved.layout
        let focused = scene.focusedNodeIDs(
            selectedID: selectedID,
            includeSemanticNeighbors: semanticOpacity > 0.01
        )

        if semanticOpacity > 0.01 {
            for edge in scene.semanticEdges {
                guard let sourceNode = scene.node(id: edge.sourceID),
                      let targetNode = scene.node(id: edge.targetID),
                      let sourceGeometry = layout[edge.sourceID],
                      let targetGeometry = layout[edge.targetID]
                else { continue }
                drawSemanticEdge(context: &context, size: size, edge: edge,
                                 bendDirection: resolved.semanticBends[edge.id] ?? 1,
                                 sourceNode: sourceNode, targetNode: targetNode,
                                 sourceGeometry: sourceGeometry, targetGeometry: targetGeometry,
                                 phases: resolved.nodePhases, seconds: seconds)
            }
        }

        for edge in scene.edges {
            guard let sourceNode = scene.node(id: edge.sourceID),
                  let targetNode = scene.node(id: edge.targetID),
                  let sourceGeometry = layout[edge.sourceID],
                  let targetGeometry = layout[edge.targetID]
            else { continue }
            let isFocused = focused.contains(edge.sourceID) && focused.contains(edge.targetID)
            drawEdge(context: &context, size: size, sourceNode: sourceNode,
                     targetNode: targetNode, sourceGeometry: sourceGeometry,
                     targetGeometry: targetGeometry, phases: resolved.nodePhases,
                     pulseSeed: resolved.edgeSeeds[edge.id] ?? 0, seconds: seconds, focused: isFocused)
        }

        var selectedNode: (MemoryGraphNode, MemoryGraphNodeGeometry)?
        for node in scene.nodes {
            guard let geometry = layout[node.id] else { continue }
            if node.id == selectedID {
                selectedNode = (node, geometry)
                continue
            }
            drawNode(context: &context, size: size, node: node, geometry: geometry,
                     phase: resolved.nodePhases[node.id] ?? 0, seconds: seconds,
                     focused: focused.contains(node.id), selected: false)
        }
        if let (node, geometry) = selectedNode {
            drawNode(context: &context, size: size, node: node, geometry: geometry,
                     phase: resolved.nodePhases[node.id] ?? 0, seconds: seconds,
                     focused: focused.contains(node.id), selected: true)
        }
    }

    /// 绘制无箭头的语义相似细线；它只表达向量空间接近，不承担结构方向。
    private func drawSemanticEdge(context: inout GraphicsContext, size: CGSize,
                                  edge: MemoryGraphSemanticEdge, bendDirection: CGFloat,
                                  sourceNode: MemoryGraphNode, targetNode: MemoryGraphNode,
                                  sourceGeometry: MemoryGraphNodeGeometry,
                                  targetGeometry: MemoryGraphNodeGeometry,
                                  phases: [String: Double], seconds: TimeInterval) {
        let source = transformed(dynamicPoint(for: sourceNode, geometry: sourceGeometry,
                                              phase: phases[sourceNode.id] ?? 0, seconds: seconds), size: size)
        let target = transformed(dynamicPoint(for: targetNode, geometry: targetGeometry,
                                              phase: phases[targetNode.id] ?? 0, seconds: seconds), size: size)
        let midpoint = CGPoint(x: (source.x + target.x) / 2, y: (source.y + target.y) / 2)
        let dx = target.x - source.x
        let dy = target.y - source.y
        let length = max(1, hypot(dx, dy))
        let bend = min(22, length * 0.07) * bendDirection
        let control = CGPoint(x: midpoint.x - dy / length * bend,
                              y: midpoint.y + dx / length * bend)
        let selected = selectedID == edge.sourceID || selectedID == edge.targetID
        let strength = CGFloat(max(0, min(1, (edge.score - 0.64) / 0.16)))
        let opacity = semanticOpacity * (selected ? 0.42 : 0.08 + strength * 0.08)

        var path = Path()
        path.move(to: source)
        path.addQuadCurve(to: target, control: control)
        context.stroke(
            path,
            with: .color(Color.cyan.opacity(opacity)),
            style: StrokeStyle(lineWidth: selected ? 1.15 : 0.65,
                               lineCap: .round, dash: [3, 5])
        )
    }

    /// 绘制一条带箭头的结构边；选中路径会提高亮度并显示流动光点。
    private func drawEdge(context: inout GraphicsContext, size: CGSize,
                          sourceNode: MemoryGraphNode, targetNode: MemoryGraphNode,
                          sourceGeometry: MemoryGraphNodeGeometry,
                          targetGeometry: MemoryGraphNodeGeometry,
                          phases: [String: Double], pulseSeed: Double,
                          seconds: TimeInterval, focused: Bool) {
        let source = transformed(dynamicPoint(for: sourceNode, geometry: sourceGeometry,
                                              phase: phases[sourceNode.id] ?? 0, seconds: seconds), size: size)
        let target = transformed(dynamicPoint(for: targetNode, geometry: targetGeometry,
                                              phase: phases[targetNode.id] ?? 0, seconds: seconds), size: size)
        let dx = target.x - source.x
        let dy = target.y - source.y
        let length = max(1, hypot(dx, dy))
        let ux = dx / length
        let uy = dy / length
        let start = CGPoint(x: source.x + ux * sourceGeometry.radius * scale,
                            y: source.y + uy * sourceGeometry.radius * scale)
        let end = CGPoint(x: target.x - ux * (targetGeometry.radius * scale + 5),
                          y: target.y - uy * (targetGeometry.radius * scale + 5))

        var line = Path()
        line.move(to: start)
        line.addLine(to: end)
        context.stroke(line, with: .color(.white.opacity(focused ? 0.23 : 0.055)),
                       style: StrokeStyle(lineWidth: focused ? 1.05 : 0.7, lineCap: .round))

        let arrowLength: CGFloat = focused ? 6.5 : 5
        let arrowWidth: CGFloat = focused ? 3.5 : 2.6
        var arrow = Path()
        arrow.move(to: end)
        arrow.addLine(to: CGPoint(x: end.x - ux * arrowLength - uy * arrowWidth,
                                  y: end.y - uy * arrowLength + ux * arrowWidth))
        arrow.addLine(to: CGPoint(x: end.x - ux * arrowLength + uy * arrowWidth,
                                  y: end.y - uy * arrowLength - ux * arrowWidth))
        arrow.closeSubpath()
        context.fill(arrow, with: .color(.white.opacity(focused ? 0.34 : 0.08)))

        guard focused, selectedID != nil, !reduceMotion else { return }
        let progress = CGFloat((seconds * 0.15 + pulseSeed).truncatingRemainder(dividingBy: 1))
        let pulse = CGPoint(x: start.x + (end.x - start.x) * progress,
                            y: start.y + (end.y - start.y) * progress)
        let pulseRect = CGRect(x: pulse.x - 2, y: pulse.y - 2, width: 4, height: 4)
        var pulseContext = context
        pulseContext.addFilter(.shadow(color: .white.opacity(0.6), radius: 5))
        pulseContext.fill(Path(ellipseIn: pulseRect), with: .color(.white.opacity(0.75)))
    }

    /// 绘制中心、分类或事实节点，并按聚焦状态调整大小与亮度。
    private func drawNode(context: inout GraphicsContext, size: CGSize,
                          node: MemoryGraphNode, geometry: MemoryGraphNodeGeometry,
                          phase: Double, seconds: TimeInterval, focused: Bool, selected: Bool) {
        let point = transformed(dynamicPoint(for: node, geometry: geometry, phase: phase, seconds: seconds), size: size)
        let color = color(for: node)
        let radius = geometry.radius * scale * (selected ? 1.25 : 1)
        let opacity = focused ? 1.0 : 0.18

        if focused {
            let haloRadius = radius * (selected ? 3.2 : 2.15)
            let haloRect = CGRect(x: point.x - haloRadius, y: point.y - haloRadius,
                                  width: haloRadius * 2, height: haloRadius * 2)
            context.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(colors: [color.opacity(selected ? 0.28 : 0.14), .clear]),
                    center: point,
                    startRadius: 0,
                    endRadius: haloRadius
                )
            )
        }

        let rect = CGRect(x: point.x - radius, y: point.y - radius,
                          width: radius * 2, height: radius * 2)
        if case .fact = node.kind {
            drawFactSourceRing(context: &context, node: node, point: point,
                               radius: radius, color: color, opacity: opacity)
        }
        var nodeContext = context
        nodeContext.addFilter(.shadow(color: color.opacity(focused ? 0.55 : 0), radius: selected ? 9 : 5))
        nodeContext.fill(Path(ellipseIn: rect), with: .color(color.opacity(opacity)))
        if selected {
            nodeContext.stroke(Path(ellipseIn: rect.insetBy(dx: -3, dy: -3)),
                               with: .color(color.opacity(0.6)), lineWidth: 1)
        }

        drawLabel(context: &context, size: size, node: node, point: point,
                  focused: focused, selected: selected)
    }

    /// 用实线、虚线或双环表达写入来源，并用环上刻度表达确认次数。
    private func drawFactSourceRing(context: inout GraphicsContext, node: MemoryGraphNode,
                                    point: CGPoint, radius: CGFloat, color: Color,
                                    opacity: Double) {
        guard let fact = node.fact else { return }
        let ringRadius = radius + 4
        let ringRect = CGRect(x: point.x - ringRadius, y: point.y - ringRadius,
                              width: ringRadius * 2, height: ringRadius * 2)
        let ringColor = color.opacity(0.52 * opacity)

        switch fact.source {
        case "remember":
            context.stroke(Path(ellipseIn: ringRect), with: .color(ringColor),
                           style: StrokeStyle(lineWidth: 1.1))
        case "user_edit":
            context.stroke(Path(ellipseIn: ringRect), with: .color(ringColor),
                           style: StrokeStyle(lineWidth: 1.1))
            context.stroke(Path(ellipseIn: ringRect.insetBy(dx: -2.8, dy: -2.8)),
                           with: .color(ringColor.opacity(0.7)),
                           style: StrokeStyle(lineWidth: 0.75))
        default:
            context.stroke(Path(ellipseIn: ringRect), with: .color(ringColor),
                           style: StrokeStyle(lineWidth: 0.9, dash: [2, 2.4]))
        }

        let tickCount = min(8, max(0, fact.confirmations))
        guard tickCount > 1 else { return }
        let tickRadius = ringRadius + 3.2
        for index in 0..<tickCount {
            let angle = -CGFloat.pi / 2 + CGFloat(index) * (2 * CGFloat.pi / CGFloat(tickCount))
            let tickPoint = CGPoint(x: point.x + cos(angle) * tickRadius,
                                    y: point.y + sin(angle) * tickRadius)
            let tickRect = CGRect(x: tickPoint.x - 0.85, y: tickPoint.y - 0.85,
                                  width: 1.7, height: 1.7)
            context.fill(Path(ellipseIn: tickRect), with: .color(ringColor.opacity(0.9)))
        }
    }

    /// 绘制节点标题；事实标题保持短句，避免星图退化成文本列表。
    private func drawLabel(context: inout GraphicsContext, size: CGSize,
                           node: MemoryGraphNode, point: CGPoint,
                           focused: Bool, selected: Bool) {
        let shouldShow: Bool
        switch node.kind {
        case .root, .category:
            shouldShow = true
        case .fact:
            let denseGraph = scene.nodes.count > 36
            let highConfidence = (node.fact?.confidence ?? 0) >= 0.9
            shouldShow = selected || scale >= 1.15 || (!denseGraph && scale >= 0.92) || highConfidence
        }
        guard shouldShow else { return }

        let center = CGPoint(x: size.width / 2 + offset.width, y: size.height / 2 + offset.height)
        let placeOnRight: Bool
        if point.x < 145 {
            placeOnRight = true
        } else if point.x > size.width - 145 {
            placeOnRight = false
        } else {
            placeOnRight = point.x >= center.x
        }
        let label = shortened(node.title, limit: node.kind == .fact ? 16 : 10)
        let fontSize: CGFloat = node.kind == .fact ? 10.5 : 11.5
        var text = context.resolve(
            Text(label).font(.system(size: fontSize, weight: selected ? .semibold : .medium))
        )
        text.shading = .color(.white.opacity(focused ? (selected ? 0.94 : 0.68) : 0.14))
        let gap: CGFloat = node.kind == .fact ? 10 : 14
        let anchor: UnitPoint = placeOnRight ? .leading : .trailing
        let labelPoint = CGPoint(x: point.x + (placeOnRight ? gap : -gap), y: point.y)
        context.draw(text, at: labelPoint, anchor: anchor)
    }

    /// 将基础布局位置转换为当前缩放和平移后的屏幕坐标。
    private func transformed(_ point: CGPoint, size: CGSize) -> CGPoint {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        return CGPoint(
            x: center.x + (point.x - center.x) * scale + offset.width,
            y: center.y + (point.y - center.y) * scale + offset.height
        )
    }

    /// 为星体增加极轻微漂移，保持空间感但不改变图谱结构。
    private func dynamicPoint(for node: MemoryGraphNode, geometry: MemoryGraphNodeGeometry,
                              phase: Double, seconds: TimeInterval) -> CGPoint {
        guard !reduceMotion, case .fact = node.kind else { return geometry.point }
        return CGPoint(
            x: geometry.point.x + CGFloat(sin(seconds * 0.34 + phase)) * 1.8,
            y: geometry.point.y + CGFloat(cos(seconds * 0.29 + phase)) * 1.5
        )
    }

    /// 在屏幕坐标中寻找最近的可点击节点，未命中时返回 nil 以清除选择。
    private func hitTest(location: CGPoint, size: CGSize) -> String? {
        let layout = cache.resolve(scene: scene, size: size).layout
        var match: (id: String, distance: CGFloat)?
        for node in scene.nodes {
            guard let geometry = layout[node.id] else { continue }
            let point = transformed(geometry.point, size: size)
            let distance = hypot(location.x - point.x, location.y - point.y)
            let threshold = max(14, geometry.radius * scale + 8)
            if distance <= threshold, distance < (match?.distance ?? .greatestFiniteMagnitude) {
                match = (node.id, distance)
            }
        }
        return match?.id
    }

    /// 返回节点的可视颜色；事实节点沿用所属分类颜色。
    private func color(for node: MemoryGraphNode) -> Color {
        switch node.kind {
        case .root:
            return Color(red: 1.0, green: 0.84, blue: 0.55)
        case let .category(category):
            return category.graphColor
        case .fact:
            return MemoryGraphCategory.resolve(node.fact?.category ?? "").graphColor
        }
    }

    /// 截断画布标签，同时保留完整事实供右侧检查器展示。
    private func shortened(_ value: String, limit: Int) -> String {
        let normalized = value.replacingOccurrences(of: "\n", with: " ")
        guard normalized.count > limit else { return normalized }
        return String(normalized.prefix(limit)) + "…"
    }

    private struct Star {
        let ux: CGFloat
        let uy: CGFloat
        let phase: Double
        let radius: CGFloat
    }

    /// 预计算背景星尘坐标、相位与半径，避免 30fps 每帧做 480 次字符串哈希。
    private static let stars: [Star] = (0..<120).map { index in
        Star(ux: stableUnit("star-x-\(index)"),
             uy: stableUnit("star-y-\(index)"),
             phase: Double(stableUnit("star-phase-\(index)")) * 6.28,
             radius: 0.45 + stableUnit("star-size-\(index)") * 0.7)
    }

    /// 使用稳定 FNV-1a 哈希把字符串映射到 0...1。
    fileprivate static func stableUnit(_ value: String) -> CGFloat {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return CGFloat(hash % 10_000) / 10_000
    }

    /// 按 `(scene, size)` 缓存节点布局与确定性相位表，30fps 帧内零布局重算。
    @MainActor
    private final class RenderCache {
        struct Entry {
            let layout: [String: MemoryGraphNodeGeometry]
            let nodePhases: [String: Double]
            let semanticBends: [String: CGFloat]
            let edgeSeeds: [String: Double]
        }

        private var lastScene: MemoryGraphScene?
        private var lastSize: CGSize = .zero
        private var entry: Entry?

        func resolve(scene: MemoryGraphScene, size: CGSize) -> Entry {
            let rounded = CGSize(width: size.width.rounded(), height: size.height.rounded())
            if let entry, lastScene == scene, lastSize == rounded {
                return entry
            }
            let layout = MemoryGraphLayout.resolve(scene: scene, size: size)
            var nodePhases: [String: Double] = [:]
            nodePhases.reserveCapacity(scene.nodes.count)
            for node in scene.nodes {
                nodePhases[node.id] = Double(MemoryGraphCanvas.stableUnit(node.id)) * Double.pi * 2
            }
            var semanticBends: [String: CGFloat] = [:]
            semanticBends.reserveCapacity(scene.semanticEdges.count)
            for edge in scene.semanticEdges {
                semanticBends[edge.id] = MemoryGraphCanvas.stableUnit(edge.id) > 0.5 ? 1 : -1
            }
            var edgeSeeds: [String: Double] = [:]
            edgeSeeds.reserveCapacity(scene.edges.count)
            for edge in scene.edges {
                edgeSeeds[edge.id] = Double(MemoryGraphCanvas.stableUnit(edge.sourceID + "->" + edge.targetID))
            }
            let next = Entry(layout: layout, nodePhases: nodePhases,
                             semanticBends: semanticBends, edgeSeeds: edgeSeeds)
            lastScene = scene
            lastSize = rounded
            entry = next
            return next
        }
    }
}
