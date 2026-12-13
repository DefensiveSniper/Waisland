import SwiftUI

/// 用户画像的只读星空视图；数据只来自调用方传入的 profile 事实快照。
struct MemoryGraphView: View {
    let facts: [EvolveProfileFact]
    private let providedSemanticLinks: [MemoryGraphSemanticLink]?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String? = MemoryGraphScene.rootID
    @State private var resetID = UUID()
    @State private var appeared = false
    @State private var semanticLinks: [MemoryGraphSemanticLink]
    @State private var showSemanticLinks = true
    @State private var loadingSemanticLinks = false
    @State private var lens: MemoryGraphLens = .all
    @State private var lensAnchor = PillAnchorBox()
    @State private var sceneCache = SceneCache()

    private var resolved: SceneCache.Snapshot {
        sceneCache.resolve(facts: facts, lens: lens, semanticLinks: semanticLinks)
    }

    private var semanticLoadKey: String {
        facts.map(\.factId).sorted().joined(separator: "|")
    }

    /// 构造图谱；semanticLinks 为 nil 时从本地向量索引只读加载，非 nil 时用于离屏样例。
    init(facts: [EvolveProfileFact], semanticLinks: [MemoryGraphSemanticLink]? = nil) {
        self.facts = facts
        self.providedSemanticLinks = semanticLinks
        _semanticLinks = State(initialValue: semanticLinks ?? [])
    }

    var body: some View {
        let snap = resolved
        VStack(spacing: 0) {
            header(snap)
            Divider().overlay(Color.white.opacity(0.07))

            HStack(spacing: 0) {
                graphWorkspace(snap)
                Divider().overlay(Color.white.opacity(0.07))
                MemoryGraphInspector(scene: snap.scene, selectedID: selectedID,
                                     showSemanticLinks: showSemanticLinks)
                    .frame(width: 286)
                    .id(selectedID)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(minWidth: 920, idealWidth: 1_000, minHeight: 610, idealHeight: 660)
        .background(Color(red: 0.035, green: 0.043, blue: 0.059))
        .preferredColorScheme(.dark)
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : 0.985)
        .animation(.easeOut(duration: 0.34), value: appeared)
        .animation(.easeOut(duration: 0.22), value: selectedID)
        .animation(.easeInOut(duration: 0.24), value: lens)
        .onAppear { appeared = true }
        .onChange(of: lens) { _, _ in
            selectedID = MemoryGraphScene.rootID
        }
        .task(id: semanticLoadKey) {
            guard providedSemanticLinks == nil else { return }
            loadingSemanticLinks = true
            let validIDs = Set(facts.map(\.factId))
            semanticLinks = await Task.detached(priority: .userInitiated) {
                MemoryGraphDataSource.loadSemanticLinks(validFactIDs: validIDs)
            }.value
            loadingSemanticLinks = false
        }
    }

    private func header(_ snap: SceneCache.Snapshot) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.orange.opacity(0.14))
                Circle().fill(Color.orange.opacity(0.85)).frame(width: 7, height: 7)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text("记忆图谱")
                    .font(.system(size: 15, weight: .semibold))
                Text("只读视图，显示 \(snap.visibleFacts.count)/\(facts.count) 条画像事实，近 30 天新增 \(snap.recentCount) 条")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Label("结构边表示分类归属", systemImage: "arrow.right")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)

            Button {
                guard let view = lensAnchor.view else { return }
                let items = MemoryGraphLens.allCases.map { option in
                    DeskMenuItem.choice(option.label, checked: option == lens) { lens = option }
                }
                DropdownMenu.present(items, from: view)
            } label: {
                Label(lens.label, systemImage: lens == .all ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
                    .background(PillAnchorView(box: lensAnchor))
            }
            .buttonStyle(MemoryGraphToolbarButtonStyle(active: lens != .all))

            Button {
                showSemanticLinks.toggle()
            } label: {
                Label(loadingSemanticLinks ? "读取中" : "语义关系 \(snap.scene.semanticEdges.count)",
                      systemImage: showSemanticLinks ? "link.circle.fill" : "link.circle")
            }
            .buttonStyle(MemoryGraphToolbarButtonStyle(active: showSemanticLinks))
            .disabled(loadingSemanticLinks || snap.scene.semanticEdges.isEmpty)

            Button {
                resetID = UUID()
                selectedID = MemoryGraphScene.rootID
            } label: {
                Label("适应画布", systemImage: "scope")
            }
            .buttonStyle(MemoryGraphToolbarButtonStyle())

            Button("关闭") { dismiss() }
                .buttonStyle(MemoryGraphToolbarButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .background(Color.white.opacity(0.018))
    }

    private func graphWorkspace(_ snap: SceneCache.Snapshot) -> some View {
        ZStack(alignment: .bottomLeading) {
            MemoryGraphCanvas(scene: snap.scene, selectedID: $selectedID, resetID: resetID,
                              showSemanticLinks: showSemanticLinks)

            if snap.visibleFacts.isEmpty {
                emptyState
            } else {
                MemoryGraphLegend(scene: snap.scene, selectedID: $selectedID)
                    .padding(16)
            }

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Text("拖动画布、双指缩放，点击星体查看详情")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.18), in: Capsule())
                        .padding(16)
                }
            }
            .allowsHitTesting(false)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(Color.orange.opacity(0.8))
            Text("还没有画像记忆")
                .font(.system(size: 14, weight: .semibold))
            Text(lens == .all
                 ? "WAI 保存画像事实后，它们会从中心向外出现在这里。"
                 : "当前观察镜头没有匹配的画像事实。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    @MainActor
    private final class SceneCache {
        struct Snapshot {
            let visibleFacts: [EvolveProfileFact]
            let recentCount: Int
            let scene: MemoryGraphScene
        }

        private var lastFacts: [EvolveProfileFact]?
        private var lastLens: MemoryGraphLens?
        private var lastLinks: [MemoryGraphSemanticLink]?
        private var cached: Snapshot?

        func resolve(facts: [EvolveProfileFact], lens: MemoryGraphLens,
                     semanticLinks: [MemoryGraphSemanticLink]) -> Snapshot {
            if let cached, lastFacts == facts, lastLens == lens, lastLinks == semanticLinks {
                return cached
            }
            let visible = facts.filter { lens.matches($0) }
            let recent = facts.filter { MemoryGraphLens.recent.matches($0) }.count
            let scene = MemoryGraphScene.make(facts: visible, semanticLinks: semanticLinks)
            let snap = Snapshot(visibleFacts: visible, recentCount: recent, scene: scene)
            lastFacts = facts
            lastLens = lens
            lastLinks = semanticLinks
            cached = snap
            return snap
        }
    }
}

/// 图谱底部的分类图例，同时提供按分类聚焦的轻量入口。
private struct MemoryGraphLegend: View {
    let scene: MemoryGraphScene
    @Binding var selectedID: String?

    var body: some View {
        HStack(spacing: 13) {
            ForEach(MemoryGraphCategory.allCases) { category in
                let count = scene.factCount(in: category)
                if count > 0 {
                    Button {
                        selectedID = MemoryGraphScene.categoryNodeID(category)
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(category.graphColor).frame(width: 6, height: 6)
                            Text(category.label)
                            Text("\(count)").foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(.black.opacity(0.28), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.06)))
    }
}

/// 右侧只读检查器，根据选中节点展示全局、分类或真实画像事实详情。
private struct MemoryGraphInspector: View {
    let scene: MemoryGraphScene
    let selectedID: String?
    let showSemanticLinks: Bool

    private var selectedNode: MemoryGraphNode? {
        scene.node(id: selectedID) ?? scene.node(id: MemoryGraphScene.rootID)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let node = selectedNode {
                    switch node.kind {
                    case .root:
                        rootContent
                    case let .category(category):
                        categoryContent(category)
                    case .fact:
                        if let fact = node.fact { factContent(fact) }
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.white.opacity(0.016))
    }

    private var rootContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            inspectorHeading(symbol: "person.crop.circle.fill", color: .orange,
                             eyebrow: "画像中心", title: "WAI 记住的你")
            Text("这里展示 WAI 当前实际保存的画像事实。点击分类或星体，可以查看完整内容。")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(Color.white.opacity(0.07))

            VStack(spacing: 11) {
                ForEach(MemoryGraphCategory.allCases) { category in
                    let count = scene.factCount(in: category)
                    if count > 0 {
                        HStack(spacing: 9) {
                            Circle().fill(category.graphColor).frame(width: 7, height: 7)
                            Text(category.label).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(count)").monospacedDigit()
                        }
                        .font(.system(size: 11.5, weight: .medium))
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.07))
            MemorySourceLegend()

            inspectorFootnote("箭头表示画像事实所属的分类。")
        }
    }

    /// 构建分类节点的说明与事实数量。
    private func categoryContent(_ category: MemoryGraphCategory) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            inspectorHeading(symbol: category.graphSymbol, color: category.graphColor,
                             eyebrow: "画像分类", title: category.label)
            Text(category.graphDescription)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(Color.white.opacity(0.07))

            LabeledContent("已保存事实") {
                Text("\(scene.factCount(in: category)) 条").monospacedDigit()
            }
            .font(.system(size: 11.5))

            inspectorFootnote("选择外圈星体，可以查看这一分类下的完整记忆内容。")
        }
    }

    /// 构建真实画像事实的完整只读详情。
    private func factContent(_ fact: EvolveProfileFact) -> some View {
        let category = MemoryGraphCategory.resolve(fact.category)
        return VStack(alignment: .leading, spacing: 18) {
            inspectorHeading(symbol: category.graphSymbol, color: category.graphColor,
                             eyebrow: category.label, title: "记忆事实")

            Text(fact.value)
                .font(.system(size: 16, weight: .medium))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(Color.white.opacity(0.07))

            VStack(alignment: .leading, spacing: 13) {
                inspectorRow(label: "记忆键", value: fact.key.isEmpty ? "—" : fact.key)
                inspectorRow(label: "写入方式", value: sourceLabel(fact.source))
                inspectorRow(label: "首次出现", value: MemoryGraphDate.display(fact.firstSeen))
                inspectorRow(label: "最近确认", value: MemoryGraphDate.display(fact.lastConfirmed))
                inspectorRow(label: "确认次数", value: "\(max(1, fact.confirmations)) 次")
                inspectorRow(label: "证据来源", value: "\(max(fact.provenance.count, fact.confirmations)) 条")

                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("置信度").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((fact.confidence * 100).rounded()))%")
                            .monospacedDigit()
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.07))
                            Capsule().fill(category.graphColor)
                                .frame(width: proxy.size.width * max(0, min(1, fact.confidence)))
                        }
                    }
                    .frame(height: 4)
                }
                .font(.system(size: 11.5))
            }

            let neighbors = scene.semanticNeighbors(of: MemoryGraphScene.factNodeID(fact.factId))
            if showSemanticLinks, !neighbors.isEmpty {
                Divider().overlay(Color.white.opacity(0.07))
                VStack(alignment: .leading, spacing: 10) {
                    Text("语义接近")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(neighbors) { neighbor in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle()
                                .fill(MemoryGraphCategory.resolve(
                                    neighbor.node.fact?.category ?? ""
                                ).graphColor)
                                .frame(width: 5, height: 5)
                            Text(neighbor.node.title)
                                .font(.system(size: 11.5))
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Text("\(Int((neighbor.score * 100).rounded()))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }

            inspectorFootnote("内容来自本地画像记录，当前视图只读。")
        }
    }

    /// 构建检查器的图标、类型和标题区。
    private func inspectorHeading(symbol: String, color: Color,
                                  eyebrow: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 34, height: 34)
                .background(color.opacity(0.11), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(eyebrow.uppercased())
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.9)
                    .foregroundStyle(.tertiary)
                Text(title)
                    .font(.system(size: 18, weight: .semibold))
            }
        }
    }

    /// 构建一行左右对齐的事实元数据。
    private func inspectorRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.system(size: 11.5))
    }

    /// 构建检查器底部的只读边界说明。
    private func inspectorFootnote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    /// 将 profile 的 source 字段转换成用户可理解的写入方式。
    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "remember": return "主动记住"
        case "user_edit": return "用户修正"
        case "distill": return "跨会话固结"
        default: return source.isEmpty ? "画像固结" : source
        }
    }

}

/// 用最小图形解释事实星体的三种来源光环。
private struct MemorySourceLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("来源光环")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                sourceItem(label: "主动记住", style: .solid)
                sourceItem(label: "自动固结", style: .dashed)
                sourceItem(label: "用户修正", style: .double)
            }
        }
    }

    /// 构建一项来源光环图例。
    private func sourceItem(label: String, style: SourceRingStyle) -> some View {
        HStack(spacing: 5) {
            SourceRingSample(style: style)
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
        }
    }
}

/// 来源光环图例的三种线型。
private enum SourceRingStyle: Equatable {
    case solid
    case dashed
    case double
}

/// 用 SwiftUI Shape 复刻画布中的来源环编码。
private struct SourceRingSample: View {
    let style: SourceRingStyle

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.orange.opacity(0.75),
                        style: StrokeStyle(lineWidth: 1,
                                           dash: style == .dashed ? [2, 2] : []))
            if style == .double {
                Circle()
                    .stroke(Color.orange.opacity(0.45), lineWidth: 0.7)
                    .padding(-2.5)
            }
        }
        .frame(width: 10, height: 10)
    }
}

/// 图谱顶部工具按钮的克制样式。
private struct MemoryGraphToolbarButtonStyle: ButtonStyle {
    var active = false

    /// 根据悬停、按压状态生成轻量背景，不引入额外卡片层级；停用时整体压暗。
    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonStyle { [active] label, phase in
            label
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .foregroundStyle(active ? Color.cyan.opacity(0.92) : Color.primary)
                .background(
                    active ? Color.cyan.opacity(phase.pressed ? 0.14 : phase.hovering ? 0.115 : 0.09)
                        : Color.white.opacity(phase.pressed ? 0.10 : phase.hovering ? 0.075 : 0.055),
                    in: Capsule()
                )
                // 底色只差两个百分点看不出来,悬停主要靠描边提亮
                .overlay(Capsule().strokeBorder(
                    active ? Color.cyan.opacity(phase.hovering ? 0.32 : 0.16)
                        : Color.white.opacity(phase.hovering ? 0.18 : 0.07)
                ))
        }
        .makeBody(configuration: configuration)
    }
}
