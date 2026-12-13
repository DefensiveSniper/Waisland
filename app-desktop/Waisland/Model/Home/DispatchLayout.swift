import CoreGraphics

/// 画布排版:左边一列 WAI 枢纽(定时任务、主会话),右边是框起工单与外部会话的框;框内每行一张工单,
/// 它的子智能体在右边竖排一列,其它智能体在下面排成两列网格。只由图本身决定,同一张图永远排出同一个结果,节点与框互不重叠。
struct DispatchLayout: Equatable {
    struct Metrics: Equatable {
        var nodeSize: CGSize
        var subSize: CGSize
        var hubWidth: CGFloat
        var mainHeight: CGFloat
        var jobHeight: CGFloat
        /// 节点下方留给「最近一步」的一行(放大态写进节点里,为 0)
        var tail: CGFloat
        /// 工单与子智能体之间留给连线的距离
        var linkGap: CGFloat
        var cellGap: CGFloat
        var rowGap: CGFloat
        var boxPadX: CGFloat
        var boxPadTop: CGFloat
        var boxPadBottom: CGFloat
        var boxGap: CGFloat
        var hubGap: CGFloat
        var hubSpacing: CGFloat
        var columnHeight: CGFloat
        var margin: CGFloat
        var labelHeight: CGFloat
        /// 框上方留出的一条横向通道,通往后几列的连线从这里走
        var lane: CGFloat

        static let board = Metrics(
            nodeSize: CGSize(width: 188, height: 52), subSize: CGSize(width: 144, height: 44),
            hubWidth: 136, mainHeight: 56, jobHeight: 44, tail: 22, linkGap: 40, cellGap: 16,
            rowGap: 12, boxPadX: 16, boxPadTop: 30, boxPadBottom: 12, boxGap: 20, hubGap: 56,
            hubSpacing: 60, columnHeight: 400, margin: 8, labelHeight: 24, lane: 12)

        static let expanded = Metrics(
            nodeSize: CGSize(width: 208, height: 72), subSize: CGSize(width: 192, height: 56),
            hubWidth: 148, mainHeight: 64, jobHeight: 48, tail: 0, linkGap: 48, cellGap: 20,
            rowGap: 20, boxPadX: 20, boxPadTop: 34, boxPadBottom: 18, boxGap: 24, hubGap: 64,
            hubSpacing: 76, columnHeight: 640, margin: 8, labelHeight: 26, lane: 14)

        /// 列高跟着视口走:一屏放得下就不缩小。
        func fitting(height: CGFloat) -> Metrics {
            var copy = self
            copy.columnHeight = max(260, height - margin * 2 - lane - 24)
            return copy
        }
    }

    /// 节点卡片的矩形(不含下方的「最近一步」行)
    var frames: [DispatchNode.ID: CGRect] = [:]
    var boxes: [DispatchGroup.ID: CGRect] = [:]
    /// 紧贴枢纽列的那一列框:主会话到它们的连线走竖直总线
    var firstColumn: Set<DispatchGroup.ID> = []
    var hubLabel: CGPoint?
    var busX: CGFloat = 0
    /// 框上方通道的纵坐标;框左侧列间空隙的半宽
    var laneY: CGFloat = 0
    var gutter: CGFloat = 0
    var size: CGSize = .zero
    var tail: CGFloat = 0

    /// 节点连同下方「最近一步」行占的区域,互不重叠的判据。
    func cell(_ id: DispatchNode.ID) -> CGRect? {
        guard let frame = frames[id] else { return nil }
        guard tail > 0, Self.hasTail(id) else { return frame }
        return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height + tail)
    }

    /// 只有工单与外部会话下方有「最近一步」行。
    private static func hasTail(_ id: DispatchNode.ID) -> Bool {
        switch id {
        case .ticket, .external: return true
        case .main, .job, .subagent: return false
        }
    }

    static func size(of node: DispatchNode, _ m: Metrics) -> CGSize {
        switch node.kind {
        case .main: return CGSize(width: m.hubWidth, height: m.mainHeight)
        case .job: return CGSize(width: m.hubWidth, height: m.jobHeight)
        case .subagent: return m.subSize
        case .ticket, .external: return m.nodeSize
        }
    }

    /// 按视口排:试几种列高,取不用缩小或缩得最少的那一种(并列取列高最小的)。
    static func compute(_ graph: DispatchGraph, metrics m: Metrics, fitting view: CGSize) -> DispatchLayout {
        guard view.width > 0, view.height > 0 else { return compute(graph, metrics: m) }
        var best: (layout: DispatchLayout, zoom: CGFloat)?
        for factor in [1, 1.25, 1.5, 2, 3] as [CGFloat] {
            let layout = compute(graph, metrics: m.fitting(height: view.height * factor))
            let zoom = min(1, view.width / layout.size.width, view.height / layout.size.height)
            if best == nil || zoom > best!.zoom + 0.001 { best = (layout, zoom) }
        }
        return best!.layout
    }

    static func compute(_ graph: DispatchGraph, metrics m: Metrics) -> DispatchLayout {
        var layout = DispatchLayout()
        layout.tail = m.tail
        layout.laneY = m.margin + m.lane / 2
        layout.gutter = m.boxGap / 2
        var maxX: CGFloat = m.margin
        var maxY: CGFloat = m.margin

        // 枢纽列
        var hubRight: CGFloat?
        if !graph.hub.isEmpty {
            layout.hubLabel = CGPoint(x: m.margin, y: m.margin)
            var y = m.margin + m.labelHeight
            for (index, node) in graph.hub.enumerated() {
                if index > 0 { y += m.hubSpacing }
                let size = size(of: node, m)
                let frame = CGRect(origin: CGPoint(x: m.margin, y: y), size: size)
                layout.frames[node.id] = frame
                y = frame.maxY
            }
            hubRight = m.margin + m.hubWidth
            maxX = max(maxX, m.margin + m.hubWidth)
            maxY = max(maxY, y)
        }
        if let main = layout.frames[.main] { layout.busX = main.maxX + m.hubGap * 0.4 }

        // 先在原点排好每个框的内容,再整体平移进列里
        let boxed = graph.groups.map { group -> (DispatchGroup, CGSize, [DispatchNode.ID: CGRect]) in
            let (size, frames) = layoutBox(group, m)
            return (group, size, frames)
        }
        let columnLimit = max(m.columnHeight, boxed.map(\.1.height).max() ?? 0)
        let top = m.margin + m.lane
        var columnX = hubRight.map { $0 + m.hubGap } ?? m.margin
        var columnY = top
        var columnWidth: CGFloat = 0
        var columnIndex = 0
        for (group, size, frames) in boxed {
            if columnY > top, columnY + size.height > top + columnLimit {
                columnX += columnWidth + m.boxGap
                columnY = top
                columnWidth = 0
                columnIndex += 1
            }
            let origin = CGPoint(x: columnX, y: columnY)
            let box = CGRect(origin: origin, size: size)
            layout.boxes[group.id] = box
            if columnIndex == 0 { layout.firstColumn.insert(group.id) }
            for (id, frame) in frames {
                layout.frames[id] = frame.offsetBy(dx: origin.x, dy: origin.y)
            }
            columnY = box.maxY + m.boxGap
            columnWidth = max(columnWidth, size.width)
            maxX = max(maxX, box.maxX)
            maxY = max(maxY, box.maxY)
        }
        layout.size = CGSize(width: maxX + m.margin, height: maxY + m.margin)
        return layout
    }

    /// 一个框的尺寸与框内各节点的位置(相对框左上角)。
    private static func layoutBox(_ group: DispatchGroup, _ m: Metrics) -> (CGSize, [DispatchNode.ID: CGRect]) {
        var frames: [DispatchNode.ID: CGRect] = [:]
        var y = m.boxPadTop
        var contentWidth: CGFloat = m.nodeSize.width
        for row in group.rows {
            guard let worker = row.first else { continue }
            frames[worker.id] = CGRect(origin: CGPoint(x: m.boxPadX, y: y), size: m.nodeSize)
            var rowHeight = m.nodeSize.height + m.tail
            // 第一个子智能体与工单中线对齐,其余往下排
            let subX = m.boxPadX + m.nodeSize.width + m.linkGap
            var subY = y + max(0, (m.nodeSize.height - m.subSize.height) / 2)
            for sub in row.dropFirst() {
                frames[sub.id] = CGRect(origin: CGPoint(x: subX, y: subY), size: m.subSize)
                rowHeight = max(rowHeight, subY + m.subSize.height - y)
                subY += m.subSize.height + m.rowGap / 2
            }
            let rowWidth = row.count > 1 ? m.nodeSize.width + m.linkGap + m.subSize.width : m.nodeSize.width
            contentWidth = max(contentWidth, rowWidth)
            y += rowHeight + m.rowGap
        }
        if !group.externals.isEmpty {
            let columns = min(group.externals.count, 2)
            let cellHeight = m.nodeSize.height + m.tail
            for (index, node) in group.externals.enumerated() {
                let col = index % columns, row = index / columns
                frames[node.id] = CGRect(x: m.boxPadX + CGFloat(col) * (m.nodeSize.width + m.cellGap),
                                         y: y + CGFloat(row) * (cellHeight + m.rowGap),
                                         width: m.nodeSize.width, height: m.nodeSize.height)
            }
            let rows = (group.externals.count + columns - 1) / columns
            contentWidth = max(contentWidth, CGFloat(columns) * m.nodeSize.width + CGFloat(columns - 1) * m.cellGap)
            y += CGFloat(rows) * cellHeight + CGFloat(rows - 1) * m.rowGap + m.rowGap
        }
        let height = y - m.rowGap + m.boxPadBottom
        return (CGSize(width: contentWidth + m.boxPadX * 2, height: max(height, m.boxPadTop + m.boxPadBottom)), frames)
    }

    // MARK: - 连线

    /// 一条连线的折线点;`curved` 时按三次曲线画(起点、两控制点、终点)。
    struct EdgePath: Equatable {
        var points: [CGPoint]
        var curved: Bool
    }

    func path(for edge: DispatchEdge, groupOf: (DispatchNode.ID) -> DispatchGroup.ID?) -> EdgePath? {
        guard let a = frames[edge.from], let b = frames[edge.to] else { return nil }
        let inset: CGFloat = 4
        switch (edge.from, edge.to) {
        case (.job, .main):
            return EdgePath(points: [CGPoint(x: a.midX, y: a.maxY), CGPoint(x: b.midX, y: b.minY - inset)], curved: false)
        case (.main, _):
            let start = CGPoint(x: a.maxX, y: a.midY)
            let end = CGPoint(x: b.minX - inset, y: b.midY)
            guard busX < b.minX, let group = groupOf(edge.to), let box = boxes[group] else {
                let dx = max(40, (end.x - start.x) * 0.45)
                return EdgePath(points: [start, CGPoint(x: start.x + dx, y: start.y),
                                         CGPoint(x: end.x - dx, y: end.y), end], curved: true)
            }
            if firstColumn.contains(group) {
                return EdgePath(points: [start, CGPoint(x: busX, y: start.y), CGPoint(x: busX, y: end.y), end],
                                curved: false)
            }
            // 后几列:沿框上方的通道走到目标框左侧的列间空隙再下去,不穿过别的框
            let gutterX = box.minX - gutter
            return EdgePath(points: [start, CGPoint(x: busX, y: start.y), CGPoint(x: busX, y: laneY),
                                     CGPoint(x: gutterX, y: laneY), CGPoint(x: gutterX, y: end.y), end],
                            curved: false)
        default:
            let start = CGPoint(x: a.maxX, y: a.midY)
            let end = CGPoint(x: b.minX - inset, y: b.midY)
            guard abs(start.y - end.y) > 0.5 else { return EdgePath(points: [start, end], curved: false) }
            let elbow = (a.maxX + b.minX) / 2
            return EdgePath(points: [start, CGPoint(x: elbow, y: start.y), CGPoint(x: elbow, y: end.y), end],
                            curved: false)
        }
    }
}
