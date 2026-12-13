import SwiftUI

/// 「正在进行」画布的内容层,按排版坐标绘制:框、动效层(连线、脉冲、扫光)、节点与节点下的最近一步。
struct CanvasStage: View {
    let graph: DispatchGraph
    let layout: DispatchLayout
    let expanded: Bool
    let now: Date
    var selected: DispatchNode.ID?
    let onTap: (DispatchNode) -> Void
    var onDoubleTap: ((DispatchNode) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            boxes
            if let label = layout.hubLabel {
                Text("WAI")
                    .font(.system(size: expanded ? 11.5 : 11))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .offset(x: label.x, y: label.y + 4)
            }
            CanvasMotionLayer(graph: graph, layout: layout, expanded: expanded, reduceMotion: reduceMotion)
                .frame(width: layout.size.width, height: layout.size.height)
                .allowsHitTesting(false)
            ForEach(graph.nodes) { node in
                if let rect = layout.frames[node.id] {
                    nodeView(node, rect: rect)
                }
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .font(.system(size: 12.5))
    }

    private var boxes: some View {
        ForEach(graph.groups) { group in
            if let box = layout.boxes[group.id] {
                RoundedRectangle(cornerRadius: expanded ? 16 : 14, style: .continuous)
                    .fill(Color.white.opacity(0.02))
                    .overlay(RoundedRectangle(cornerRadius: expanded ? 16 : 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16),
                                      style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .overlay(alignment: .topLeading) {
                        Text(group.title)
                            .font(.system(size: expanded ? 11.5 : 11))
                            .foregroundStyle(Color.white.opacity(0.56))
                            .lineLimit(1)
                            .padding(.leading, 12)
                            .padding(.top, 7)
                    }
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
            }
        }
    }

    private func nodeView(_ node: DispatchNode, rect: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            tappable(DispatchNodeCard(node: node, expanded: expanded, now: now, selected: selected == node.id,
                                      reduceMotion: reduceMotion)
                .frame(width: rect.width, height: rect.height), node: node)
                .waiTooltip(help(node))
            if !expanded, layout.tail > 0 {
                DispatchNodeTail(node: node)
                    .frame(width: rect.width, alignment: .leading)
                    .offset(y: rect.height + 6)
                    .allowsHitTesting(false)
            }
        }
        .offset(x: rect.minX, y: rect.minY)
    }

    /// 只有放大态挂双击,非放大态的单击不用等双击判定。
    @ViewBuilder private func tappable<V: View>(_ view: V, node: DispatchNode) -> some View {
        if let onDoubleTap {
            view.onTapGesture(count: 2) { onDoubleTap(node) }.onTapGesture { onTap(node) }
        } else {
            view.onTapGesture { onTap(node) }
        }
    }

    private func help(_ node: DispatchNode) -> String {
        switch node.kind {
        case .main: return "打开主会话"
        case .ticket, .subagent: return expanded ? "单击看详情,双击打开" : "打开这张工单"
        case .job: return "在设置里查看定时任务"
        case .external: return expanded ? "单击看详情,双击跳过去" : "跳到它所在的终端或 App"
        }
    }
}

/// 画布上会动的部分集中在一个 `TimelineView`:在跑的连线流动、等确认的连线与节点闪橙、
/// 其它智能体在跑时外圈呼吸、工单在跑时节点下扫光。减弱动态效果时停在静止帧。
struct CanvasMotionLayer: View {
    let graph: DispatchGraph
    let layout: DispatchLayout
    let expanded: Bool
    let reduceMotion: Bool

    private var animates: Bool {
        !reduceMotion && (graph.edges.contains { $0.style == .flowing || $0.style == .waiting }
                          || graph.nodes.contains { $0.isActive })
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            Canvas { ctx, _ in
                drawHalos(&ctx, t: t)
                for edge in graph.edges { drawEdge(&ctx, edge, t: t) }
                drawSweeps(&ctx, t: t)
            }
        }
    }

    private func wave(_ t: Double, period: Double, offset: Double = 0) -> Double {
        0.5 - 0.5 * cos((t + offset) * 2 * .pi / period)
    }

    private func drawEdge(_ ctx: inout GraphicsContext, _ edge: DispatchEdge, t: Double) {
        guard let geometry = layout.path(for: edge, groupOf: graph.group(of:)) else { return }
        var path = Path()
        let points = geometry.points
        path.move(to: points[0])
        if geometry.curved, points.count == 4 {
            path.addCurve(to: points[3], control1: points[1], control2: points[2])
        } else {
            for point in points.dropFirst() { path.addLine(to: point) }
        }
        let color: Color
        var dash: [CGFloat] = []
        var phase: CGFloat = 0
        switch edge.style {
        case .flowing:
            color = WaiInk.running
            dash = [5, 5]
            phase = reduceMotion ? 0 : CGFloat(-(t * 25).truncatingRemainder(dividingBy: 20))
        case .waiting:
            color = WaiInk.waiting.opacity(reduceMotion ? 1 : 0.35 + 0.65 * (1 - wave(t, period: 1.6)))
        case .resting:
            color = Color.white.opacity(0.4)
        case .schedule:
            color = Color.white.opacity(0.32)
            dash = [4, 4]
        }
        ctx.stroke(path, with: .color(color),
                   style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: dash, dashPhase: phase))
        if let last = points.last {
            let before = geometry.curved ? points[2] : points[points.count - 2]
            ctx.fill(arrowHead(at: last, from: before), with: .color(edge.style == .flowing ? WaiInk.running
                                                                   : edge.style == .waiting ? WaiInk.waiting
                                                                   : Color(red: 0x6F / 255, green: 0x70 / 255, blue: 0x72 / 255)))
        }
    }

    private func arrowHead(at tip: CGPoint, from: CGPoint) -> Path {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let length: CGFloat = 6, width: CGFloat = 3.5
        let base = CGPoint(x: tip.x - cos(angle) * length, y: tip.y - sin(angle) * length)
        var p = Path()
        p.move(to: CGPoint(x: tip.x + cos(angle) * 1.5, y: tip.y + sin(angle) * 1.5))
        p.addLine(to: CGPoint(x: base.x + sin(angle) * width, y: base.y - cos(angle) * width))
        p.addLine(to: CGPoint(x: base.x - sin(angle) * width, y: base.y + cos(angle) * width))
        p.closeSubpath()
        return p
    }

    /// 等你确认的节点外一圈橙色脉冲;在跑的外部会话外一圈绿色呼吸。
    private func drawHalos(_ ctx: inout GraphicsContext, t: Double) {
        let radius: CGFloat = expanded ? 12 : 10
        for (index, node) in graph.nodes.enumerated() {
            guard let rect = layout.frames[node.id] else { continue }
            if node.status == .waiting {
                let spread = reduceMotion ? 3 : 6 * wave(t, period: 1.6)
                let ring = Path(roundedRect: rect.insetBy(dx: -spread, dy: -spread), cornerRadius: radius + spread)
                ctx.fill(ring, with: .color(WaiInk.waiting.opacity(0.18)))
            } else if node.kind == .external, node.status == .running {
                let spread = reduceMotion ? 2.5 : 5 * wave(t, period: 2.4, offset: Double(index) * 0.4)
                let ring = Path(roundedRect: rect.insetBy(dx: -spread, dy: -spread), cornerRadius: radius + spread)
                ctx.fill(ring, with: .color(WaiInk.done.opacity(0.14)))
            }
        }
    }

    /// 在跑的工单节点下一条细扫光,表示这一轮还在推进。
    private func drawSweeps(_ ctx: inout GraphicsContext, t: Double) {
        for node in graph.nodes where node.kind == .ticket && node.status == .running {
            guard let rect = layout.frames[node.id] else { continue }
            let track = CGRect(x: rect.minX, y: rect.maxY + 3, width: rect.width, height: 2)
            ctx.fill(Path(roundedRect: track, cornerRadius: 1), with: .color(WaiInk.running.opacity(0.2)))
            guard !reduceMotion else { continue }
            let progress = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
            let width = track.width * 0.4
            let x = track.minX - width + (track.width + width) * progress
            var clipped = ctx
            clipped.clip(to: Path(track))
            clipped.fill(Path(CGRect(x: x, y: track.minY, width: width, height: 2)), with: .color(WaiInk.running))
        }
    }
}

// MARK: - 视口

/// 画布的取景:缩放与内容左上角在视口里的位置。默认「适配」,手动缩放或拖动后保持用户的取景。
@MainActor
final class CanvasCameraModel: ObservableObject {
    static let zoomRange: ClosedRange<CGFloat> = 0.5...2

    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var origin: CGPoint = .zero
    @Published private(set) var fitted = true
    private(set) var viewSize: CGSize = .zero
    private(set) var contentSize: CGSize = .zero
    /// 适配时最多放到多大
    let maxFitZoom: CGFloat
    let padding: CGFloat
    /// 底部被小地图与图例压住的高度,适配时让开
    let bottomInset: CGFloat

    init(maxFitZoom: CGFloat = 1, padding: CGFloat = 12, bottomInset: CGFloat = 0) {
        self.maxFitZoom = maxFitZoom
        self.padding = padding
        self.bottomInset = bottomInset
    }

    func update(view: CGSize, content: CGSize) {
        guard view != viewSize || content != contentSize else { return }
        viewSize = view
        contentSize = content
        if fitted { applyFit() }
    }

    func fit() {
        fitted = true
        applyFit()
    }

    private func applyFit() {
        guard viewSize.width > 0, viewSize.height > 0, contentSize.width > 0, contentSize.height > 0 else { return }
        let usableHeight = viewSize.height - bottomInset
        let fit = min((viewSize.width - padding * 2) / contentSize.width,
                      (usableHeight - padding * 2) / contentSize.height)
        zoom = min(max(fit, Self.zoomRange.lowerBound), maxFitZoom)
        origin = CGPoint(x: (viewSize.width - contentSize.width * zoom) / 2,
                         y: max(padding, (usableHeight - contentSize.height * zoom) / 2))
    }

    /// 以视口里的一点为中心缩放(默认视口中心)。
    func zoom(to value: CGFloat, around point: CGPoint? = nil) {
        let next = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        guard next != zoom else { return }
        let anchor = point ?? CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        origin = CGPoint(x: anchor.x - (anchor.x - origin.x) * next / zoom,
                         y: anchor.y - (anchor.y - origin.y) * next / zoom)
        zoom = next
        fitted = false
    }

    func step(_ delta: CGFloat) {
        zoom(to: (zoom / 0.1).rounded() * 0.1 + delta)
    }

    func pan(by delta: CGSize) {
        origin.x += delta.width
        origin.y += delta.height
        fitted = false
    }

    func setOrigin(_ point: CGPoint) {
        origin = point
        fitted = false
    }

    /// 让内容坐标里的一点落到视口中心(小地图点选)。
    func center(on point: CGPoint) {
        setOrigin(CGPoint(x: viewSize.width / 2 - point.x * zoom, y: viewSize.height / 2 - point.y * zoom))
    }

    /// 视口在内容坐标里看到的范围。
    var visibleRect: CGRect {
        CGRect(x: -origin.x / zoom, y: -origin.y / zoom, width: viewSize.width / zoom, height: viewSize.height / zoom)
    }
}

/// 把内容层按取景缩放、平移后放进视口,拖动平移。
struct CanvasViewport<Content: View>: View {
    @ObservedObject var camera: CanvasCameraModel
    let contentSize: CGSize
    @ViewBuilder let content: () -> Content
    @State private var dragStart: CGPoint?

    var body: some View {
        GeometryReader { geo in
            content()
                .frame(width: contentSize.width, height: contentSize.height, alignment: .topLeading)
                .scaleEffect(camera.zoom, anchor: .topLeading)
                .offset(x: camera.origin.x, y: camera.origin.y)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .onAppear { camera.update(view: geo.size, content: contentSize) }
                .onChange(of: geo.size) { _, size in camera.update(view: size, content: contentSize) }
                .onChange(of: contentSize) { _, size in camera.update(view: geo.size, content: size) }
        }
        .clipped()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { value in
                let start = dragStart ?? camera.origin
                if dragStart == nil { dragStart = start }
                camera.setOrigin(CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height))
            }
            .onEnded { _ in dragStart = nil })
    }
}

/// 点阵底纹(画布背景)。
struct DotGrid: View {
    var spacing: CGFloat = 16

    var body: some View {
        Canvas { ctx, size in
            var dots = Path()
            var y = spacing / 2
            while y < size.height {
                var x = spacing / 2
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x - 0.5, y: y - 0.5, width: 1, height: 1))
                    x += spacing
                }
                y += spacing
            }
            ctx.fill(dots, with: .color(Color.white.opacity(0.08)))
        }
        .allowsHitTesting(false)
    }
}

/// 「实时」小标:蓝点呼吸。
struct LiveBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            StatusPulseDot(color: WaiInk.running, breathing: !reduceMotion)
            Text("实时")
        }
        .font(.system(size: 11))
        .foregroundStyle(HomeInk.runningText)
    }
}

struct CanvasIconButton: View {
    let system: String
    let help: String
    var background = Color.white.opacity(0.06)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        // 底色由调用方给,悬停、按下在它上面再铺一层白
        .buttonStyle(PhaseButtonStyle { [background] label, phase in
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            label
                .foregroundStyle(Color.white.opacity(phase.hovering || phase.pressed ? 0.95 : 0.75))
                .background(shape.fill(background)
                    .overlay(shape.fill(Color.white.opacity(ButtonInk.fill(rest: 0, hover: 0.06, phase)))))
        })
        .waiTooltip(help)
    }
}

struct CanvasTextButton: View {
    let title: String
    var height: CGFloat = 24
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .padding(.horizontal, 9)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .foregroundStyle(Color.white.opacity(phase.hovering || phase.pressed ? 0.95 : 0.8))
                .background(Color.white.opacity(ButtonInk.fill(rest: 0.06, hover: 0.12, phase)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        })
    }
}
