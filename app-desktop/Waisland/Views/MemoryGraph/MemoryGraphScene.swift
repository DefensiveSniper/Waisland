import Foundation

/// 记忆图谱中可观察的画像分类；分类值与 profile.jsonl 的 category 字段保持一一对应。
enum MemoryGraphCategory: String, CaseIterable, Identifiable {
    case identity
    case preference
    case communication
    case context
    case tool
    case decision
    case person
    case other

    var id: String { rawValue }

    /// 把持久化分类映射到稳定的可视分类，未知值统一进入“其他”。
    static func resolve(_ rawValue: String) -> MemoryGraphCategory {
        MemoryGraphCategory(rawValue: rawValue) ?? .other
    }

    /// 返回面向用户的分类名称。
    var label: String {
        switch self {
        case .identity: return "身份"
        case .preference: return "偏好"
        case .communication: return "沟通"
        case .context: return "正在做"
        case .tool: return "常用工具"
        case .decision: return "决定"
        case .person: return "人物"
        case .other: return "其他"
        }
    }
}

/// 图谱节点的职责类型：中心用户、画像分类或真实画像事实。
enum MemoryGraphNodeKind: Equatable {
    case root
    case category(MemoryGraphCategory)
    case fact
}

/// 只读图谱节点；事实节点始终携带 profile.jsonl 中真实存在的画像事实。
struct MemoryGraphNode: Identifiable, Equatable {
    let id: String
    let kind: MemoryGraphNodeKind
    let title: String
    let fact: EvolveProfileFact?
}

/// 只读有向边，仅表达“用户包含分类”与“分类包含事实”两种可验证关系。
struct MemoryGraphEdge: Identifiable, Equatable {
    let sourceID: String
    let targetID: String
    var id: String { "\(sourceID)->\(targetID)" }
}

/// 两个事实节点间的无向语义相似关系，不表达分类、因果或更新方向。
struct MemoryGraphSemanticEdge: Identifiable, Equatable {
    let sourceID: String
    let targetID: String
    let score: Double
    var id: String { "\(sourceID)<->\(targetID)" }

    /// 返回与指定节点相连的另一端节点标识。
    func neighbor(of nodeID: String) -> String? {
        if sourceID == nodeID { return targetID }
        if targetID == nodeID { return sourceID }
        return nil
    }
}

/// 详情检查器使用的语义邻居视图模型。
struct MemoryGraphSemanticNeighbor: Identifiable, Equatable {
    let node: MemoryGraphNode
    let score: Double
    var id: String { node.id }
}

/// 从画像事实构造出的可丢弃视图模型，不参与 remember、recall 或向量索引。
struct MemoryGraphScene: Equatable {
    static let rootID = "memory-root"

    let nodes: [MemoryGraphNode]
    let edges: [MemoryGraphEdge]
    let semanticEdges: [MemoryGraphSemanticEdge]

    /// 将 profile 事实投影成“你 → 分类 → 事实”的确定性有向图。
    static func make(facts: [EvolveProfileFact],
                     semanticLinks: [MemoryGraphSemanticLink] = []) -> MemoryGraphScene {
        let sortedFacts = facts.sorted {
            let left = MemoryGraphCategory.resolve($0.category)
            let right = MemoryGraphCategory.resolve($1.category)
            if left != right {
                return categoryOrder(left) < categoryOrder(right)
            }
            if $0.confidence != $1.confidence {
                return $0.confidence > $1.confidence
            }
            return ($0.value, $0.factId) < ($1.value, $1.factId)
        }

        var nodes = [MemoryGraphNode(id: rootID, kind: .root, title: "你", fact: nil)]
        var edges: [MemoryGraphEdge] = []
        let grouped = Dictionary(grouping: sortedFacts) { MemoryGraphCategory.resolve($0.category) }

        for category in MemoryGraphCategory.allCases where grouped[category]?.isEmpty == false {
            let categoryID = categoryNodeID(category)
            nodes.append(MemoryGraphNode(id: categoryID, kind: .category(category),
                                         title: category.label, fact: nil))
            edges.append(MemoryGraphEdge(sourceID: rootID, targetID: categoryID))

            for fact in grouped[category] ?? [] {
                let factID = factNodeID(fact.factId)
                nodes.append(MemoryGraphNode(id: factID, kind: .fact,
                                             title: fact.value, fact: fact))
                edges.append(MemoryGraphEdge(sourceID: categoryID, targetID: factID))
            }
        }

        let factIDs = Set(sortedFacts.map(\.factId))
        let semanticEdges = semanticLinks
            .filter {
                $0.sourceFactID != $0.targetFactID
                    && factIDs.contains($0.sourceFactID)
                    && factIDs.contains($0.targetFactID)
            }
            .map {
                MemoryGraphSemanticEdge(sourceID: factNodeID($0.sourceFactID),
                                        targetID: factNodeID($0.targetFactID),
                                        score: $0.score)
            }
            .sorted { ($0.score, $0.id) > ($1.score, $1.id) }

        return MemoryGraphScene(nodes: nodes, edges: edges, semanticEdges: semanticEdges)
    }

    /// 返回指定标识对应的节点。
    func node(id: String?) -> MemoryGraphNode? {
        guard let id else { return nil }
        return nodes.first { $0.id == id }
    }

    /// 返回当前选中节点应聚焦的节点集合，用于压暗无关星体。
    func focusedNodeIDs(selectedID: String?, includeSemanticNeighbors: Bool = false) -> Set<String> {
        guard let selected = node(id: selectedID) else {
            return Set(nodes.map(\.id))
        }
        switch selected.kind {
        case .root:
            return Set(nodes.map(\.id))
        case .category:
            let children = edges.filter { $0.sourceID == selected.id }.map(\.targetID)
            return Set([Self.rootID, selected.id] + children)
        case .fact:
            guard let parent = edges.first(where: { $0.targetID == selected.id })?.sourceID else {
                return [selected.id]
            }
            var focused: Set<String> = [Self.rootID, parent, selected.id]
            if includeSemanticNeighbors {
                for edge in semanticEdges {
                    if let neighbor = edge.neighbor(of: selected.id) {
                        focused.insert(neighbor)
                    }
                }
            }
            return focused
        }
    }

    /// 返回事实节点的语义邻居及相似度，供详情检查器解释无向细线。
    func semanticNeighbors(of nodeID: String) -> [MemoryGraphSemanticNeighbor] {
        semanticEdges.compactMap { edge in
            guard let neighborID = edge.neighbor(of: nodeID),
                  let neighbor = node(id: neighborID)
            else { return nil }
            return MemoryGraphSemanticNeighbor(node: neighbor, score: edge.score)
        }.sorted { ($0.score, $0.node.id) > ($1.score, $1.node.id) }
    }

    /// 返回某个分类下实际保存的事实数量。
    func factCount(in category: MemoryGraphCategory) -> Int {
        nodes.reduce(into: 0) { count, node in
            if node.fact.map({ MemoryGraphCategory.resolve($0.category) == category }) == true {
                count += 1
            }
        }
    }

    /// 生成稳定的分类节点标识。
    static func categoryNodeID(_ category: MemoryGraphCategory) -> String {
        "memory-category:\(category.rawValue)"
    }

    /// 生成稳定的事实节点标识。
    static func factNodeID(_ factID: String) -> String {
        "memory-fact:\(factID)"
    }

    /// 返回分类在图谱中的固定顺序，保证每次打开布局一致。
    private static func categoryOrder(_ category: MemoryGraphCategory) -> Int {
        MemoryGraphCategory.allCases.firstIndex(of: category) ?? Int.max
    }
}
