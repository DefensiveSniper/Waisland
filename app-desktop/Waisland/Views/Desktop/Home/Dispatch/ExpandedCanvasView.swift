import AppKit
import SwiftUI

/// 应用内放大的「正在进行」:铺满内容区(侧边栏保留),顶栏有显示范围、缩放、适配与收起(Esc);
/// 拖动平移、⌘ 滚轮缩放、左下角小地图,点节点在右侧出详情。
struct ExpandedCanvasView: View {
    let feed: HomeFeed
    let router: HomeRouter
    let navigation: DesktopNavigation

    // 相机与排版缓存用非 Observable 盒保存，平移/缩放不触发外层图构建与重排
    @State private var cameraBox = CameraBox()
    @State private var layoutCache = LayoutCache()
    @State private var scope: DispatchGraph.Scope = .all
    @State private var selected: DispatchNode.ID?
    @State private var choseInitialSelection = false
    @ObservedObject private var themeStore = ThemeStore.shared

    private var camera: CanvasCameraModel { cameraBox.model }

    var body: some View {
        let full = feed.graph(now: Date())
        let graph = full.filtered(scope)
        VStack(spacing: 0) {
            header(full)
            HStack(spacing: 0) {
                GeometryReader { geo in
                    let fitting = CGSize(width: geo.size.width - 48, height: geo.size.height - 96)
                    let layout = layoutCache.resolve(graph: graph, fitting: fitting)
                    canvas(graph: graph, layout: layout)
                }
                if let id = selected, let node = full.node(id) {
                    ExpandedInspectorClock(node: node, feed: feed, router: router,
                                           onClose: { selected = nil })
                        .frame(width: 300)
                }
            }
        }
        .sidebarFill()
        .onAppear { selectInitialNode(full) }
    }

    /// 打开时先选中第一个在跑的工单,详情栏直接有内容。
    private func selectInitialNode(_ graph: DispatchGraph) {
        guard !choseInitialSelection else { return }
        choseInitialSelection = true
        selected = graph.nodes.first { $0.kind == .ticket && $0.isActive }?.id
    }

    // MARK: - 顶栏

    private func header(_ graph: DispatchGraph) -> some View {
        let waiting = feed.needsYou().count
        return HStack(spacing: 10) {
            HStack(spacing: 10) {
                Text("正在进行")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeskInk.primary)
                LiveBadge()
                Text("WAI \(graph.waiActiveCount) 在跑 · 其它智能体 \(graph.externalCount) 个会话 · \(waiting) 项等你")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .lineLimit(1)
            }
            .allowsHitTesting(false)
            Spacer(minLength: 8)
            scopePicker
            zoomGroup
            CanvasTextButton(title: "适配", height: 28) { camera.fit() }
            Button { collapse() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("收起").font(.system(size: 12))
                    Text("esc").font(.system(size: 10.5)).opacity(0.75)
                }
                .foregroundStyle(HomeInk.runningSoft)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(WaiInk.running.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .sidebarHeaderLeading(24)
        .padding(.trailing, 16)
        .frame(height: 52)
        .background {
            if !themeStore.active.isDefault {
                DeskInk.window
                    .overlay { ThemeHeaderGlowOverlay() }
                    .allowsHitTesting(false)
            }
        }
        .windowDraggable()
        .overlay(alignment: .bottom) {
            if themeStore.active.isDefault {
                Rectangle().fill(DeskInk.hairline).frame(height: 1)
            } else {
                ThemeHeaderHairlineOverlay()
            }
        }
    }

    private var scopePicker: some View {
        HStack(spacing: 2) {
            scopeButton("全部", .all)
            scopeButton("WAI", .wai)
            scopeButton("其它智能体", .others)
        }
        .padding(2)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func scopeButton(_ title: String, _ value: DispatchGraph.Scope) -> some View {
        let on = scope == value
        return Button {
            scope = value
            camera.fit()
        } label: {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(on ? 0.95 : 0.7))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(on ? Color.white.opacity(0.14) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var zoomGroup: some View {
        ZoomControlGroup(camera: camera)
    }

    // MARK: - 画布

    private func canvas(graph: DispatchGraph, layout: DispatchLayout) -> some View {
        ZStack(alignment: .bottomLeading) {
            HomeInk.expandedCanvas
            TiledDotGrid(spacing: 20)
            CanvasViewport(camera: camera, contentSize: layout.size) {
                ExpandedStageClock(graph: graph, layout: layout, selected: selected,
                                   onTap: { node in selected = node.id },
                                   onDoubleTap: { node in router.open(node) })
            }
            HStack(alignment: .bottom, spacing: 16) {
                CanvasMinimap(graph: graph, layout: layout, camera: camera)
                HStack(spacing: 12) {
                    legendDot(WaiInk.running, "WAI 在跑")
                    legendDot(WaiInk.waiting, "等你")
                    legendDot(WaiInk.done, "其它智能体")
                    Text("外部会话经 hook 实时上报 · 拖动平移 · ⌘ 滚轮缩放")
                }
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.64))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(HomeInk.panel.opacity(0.92), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
            }
            .padding(16)
        }
        .clipped()
        .background(CanvasEventMonitor(onScroll: handleScroll, onEscape: handleEscape))
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }

    // MARK: - 输入

    /// ⌘ 滚轮以指针为中心缩放,普通滚动平移。
    private func handleScroll(_ event: NSEvent, at point: CGPoint) {
        let precise = event.hasPreciseScrollingDeltas
        let dx = event.scrollingDeltaX * (precise ? 1 : 8)
        let dy = event.scrollingDeltaY * (precise ? 1 : 8)
        if event.modifierFlags.contains(.command) {
            camera.zoom(to: camera.zoom * exp(dy * 0.01), around: point)
        } else {
            camera.pan(by: CGSize(width: dx, height: dy))
        }
    }

    /// Esc 收起;设置弹窗开着时让给它。
    private func handleEscape() -> Bool {
        guard navigation.settings == nil else { return false }
        collapse()
        return true
    }

    private func collapse() {
        navigation.homeCanvasExpanded = false
    }
}

@MainActor
private final class CameraBox {
    let model = CanvasCameraModel(maxFitZoom: 1, padding: 24, bottomInset: 48)
}

@MainActor
private final class LayoutCache {
    private var lastGraph: DispatchGraph?
    private var lastFitting: CGSize = .zero
    private var cached: DispatchLayout?

    func resolve(graph: DispatchGraph, fitting: CGSize) -> DispatchLayout {
        let rounded = CGSize(width: fitting.width.rounded(), height: fitting.height.rounded())
        if let cached, lastGraph == graph, lastFitting == rounded {
            return cached
        }
        let next = DispatchLayout.compute(graph, metrics: .expanded, fitting: fitting)
        lastGraph = graph
        lastFitting = rounded
        cached = next
        return next
    }
}

private struct ZoomControlGroup: View {
    @ObservedObject var camera: CanvasCameraModel

    var body: some View {
        HStack(spacing: 2) {
            CanvasIconButton(system: "minus", help: "缩小", background: .clear) { camera.step(-0.1) }
            Text("\(Int((camera.zoom * 100).rounded()))%")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.8))
                .frame(minWidth: 40)
            CanvasIconButton(system: "plus", help: "放大", background: .clear) { camera.step(0.1) }
        }
        .padding(2)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// 仅当图中存在耗时/倒计时节点时才启用局部 1Hz 时钟，不触发外层排版与底纹重绘。
private struct ExpandedStageClock: View {
    let graph: DispatchGraph
    let layout: DispatchLayout
    let selected: DispatchNode.ID?
    let onTap: (DispatchNode) -> Void
    let onDoubleTap: (DispatchNode) -> Void

    private var needsClock: Bool {
        graph.nodes.contains { node in
            (node.kind == .ticket && node.status == .running)
                || node.kind == .subagent
                || (node.kind == .job && node.dueAt != nil)
        }
    }

    var body: some View {
        if needsClock {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                CanvasStage(graph: graph, layout: layout, expanded: true, now: ctx.date, selected: selected,
                            onTap: onTap, onDoubleTap: onDoubleTap)
            }
        } else {
            CanvasStage(graph: graph, layout: layout, expanded: true, now: Date(), selected: selected,
                        onTap: onTap, onDoubleTap: onDoubleTap)
        }
    }
}

private struct ExpandedInspectorClock: View {
    let node: DispatchNode
    let feed: HomeFeed
    let router: HomeRouter
    let onClose: () -> Void

    private var needsClock: Bool {
        (node.status == .running && node.startedAt != nil) || (node.status == .scheduled && node.dueAt != nil)
    }

    var body: some View {
        if needsClock {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                NodeInspector(node: node, now: ctx.date, feed: feed, router: router, onClose: onClose)
            }
        } else {
            NodeInspector(node: node, now: Date(), feed: feed, router: router, onClose: onClose)
        }
    }
}

/// 用单张小纹理平铺代替逐帧 3,000 点 Canvas 重绘；非默认主题切为暖金+冰蓝雪星点阵。
private struct TiledDotGrid: View {
    let spacing: CGFloat
    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        Image(nsImage: Self.tile(spacing: spacing, theme: themeStore.active))
            .resizable(resizingMode: .tile)
            .allowsHitTesting(false)
    }

    @MainActor
    private static var cache: [String: NSImage] = [:]

    @MainActor
    private static func tile(spacing: CGFloat, theme: ResolvedTheme) -> NSImage {
        let step = max(2, Int(spacing.rounded()))
        let key = "\(step)-\(theme.id)"
        if let cached = cache[key] { return cached }
        let side = CGFloat(step)
        let img: NSImage
        if theme.isDefault {
            img = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
                NSColor.white.withAlphaComponent(0.08).setFill()
                NSBezierPath(ovalIn: NSRect(x: side / 2 - 0.5, y: side / 2 - 0.5, width: 1, height: 1)).fill()
                return true
            }
        } else {
            let tileSide = side * 2
            let warm = theme.tokens.accent.withAlpha(0.09).nsColor
            let frost = NSColor(srgbRed: 184 / 255, green: 216 / 255, blue: 1, alpha: 0.08)
            img = NSImage(size: NSSize(width: tileSide, height: tileSide), flipped: true) { _ in
                let centers: [(CGFloat, CGFloat, Bool)] = [
                    (side * 0.5, side * 0.5, true),
                    (side * 1.5, side * 0.5, false),
                    (side * 0.5, side * 1.5, false),
                    (side * 1.5, side * 1.5, true),
                ]
                for (cx, cy, isStar) in centers {
                    if isStar {
                        warm.setFill()
                        NSBezierPath(rect: NSRect(x: cx - 1.5, y: cy - 0.4, width: 3, height: 0.8)).fill()
                        NSBezierPath(rect: NSRect(x: cx - 0.4, y: cy - 1.5, width: 0.8, height: 3)).fill()
                    } else {
                        frost.setFill()
                        NSBezierPath(ovalIn: NSRect(x: cx - 0.75, y: cy - 0.75, width: 1.5, height: 1.5)).fill()
                    }
                }
                return true
            }
        }
        cache[key] = img
        return img
    }
}

/// 小地图:同一份排版缩小绘制,蓝框是视口;点按把那里移到视口中心。
struct CanvasMinimap: View {
    let graph: DispatchGraph
    let layout: DispatchLayout
    @ObservedObject var camera: CanvasCameraModel

    private let size = CGSize(width: 134, height: 96)

    var body: some View {
        let scale = min(size.width / max(layout.size.width, 1), size.height / max(layout.size.height, 1))
        Canvas { ctx, _ in
            for group in graph.groups {
                guard let box = layout.boxes[group.id] else { continue }
                ctx.stroke(Path(roundedRect: scaled(box, scale), cornerRadius: 3),
                           with: .color(Color.white.opacity(0.3)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
            for node in graph.nodes {
                guard let frame = layout.frames[node.id] else { continue }
                ctx.fill(Path(roundedRect: scaled(frame, scale), cornerRadius: 1.5), with: .color(color(node)))
            }
            let view = scaled(camera.visibleRect, scale).intersection(CGRect(origin: .zero, size: size))
            if !view.isNull {
                ctx.stroke(Path(roundedRect: view, cornerRadius: 3), with: .color(HomeInk.runningText.opacity(0.8)),
                           lineWidth: 1.5)
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            camera.center(on: CGPoint(x: value.location.x / scale, y: value.location.y / scale))
        })
        .padding(8)
        .background(HomeInk.panel.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
    }

    private func scaled(_ rect: CGRect, _ scale: CGFloat) -> CGRect {
        CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
    }

    private func color(_ node: DispatchNode) -> Color {
        switch node.status {
        case .waiting: return WaiInk.waiting.opacity(0.6)
        case .running: return (node.kind == .external ? WaiInk.done : WaiInk.running).opacity(0.6)
        default: return Color.white.opacity(0.25)
        }
    }
}

/// 只在放大画布存在期间生效的本地事件监听:指针在画布上时接管滚轮,窗口在前时接管 Esc;视图移除即注销。
struct CanvasEventMonitor: NSViewRepresentable {
    let onScroll: (NSEvent, CGPoint) -> Void
    let onEscape: () -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handlers = (onScroll, onEscape)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.handlers = (onScroll, onEscape)
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.uninstall()
    }

    final class MonitorView: NSView {
        var handlers: ((NSEvent, CGPoint) -> Void, () -> Bool)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { uninstall() } else { install() }
        }

        private func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .keyDown {
                    // 正在输入框里打字时 Esc 留给输入框
                    guard event.keyCode == 53, window.isKeyWindow, !(window.firstResponder is NSTextView),
                          event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else { return event }
                    return self.handlers?.1() == true ? nil : event
                }
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(point) else { return event }
                self.handlers?.0(event, point)
                return nil
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
