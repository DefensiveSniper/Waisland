import XCTest
@testable import Waisland

final class MemoryGraphSceneTests: XCTestCase {
    /// 场景必须只生成中心、实际存在的分类和真实事实节点。
    func testSceneBuildsOnlyPersistedFactsAndUsedCategories() {
        let facts = [
            makeFact(id: "a", category: "preference", value: "喜欢安静环境"),
            makeFact(id: "b", category: "tool", value: "常用终端"),
        ]

        let scene = MemoryGraphScene.make(facts: facts)

        XCTAssertEqual(scene.nodes.count, 5)
        XCTAssertEqual(scene.edges.count, 4)
        XCTAssertNotNil(scene.node(id: MemoryGraphScene.categoryNodeID(.preference)))
        XCTAssertNotNil(scene.node(id: MemoryGraphScene.categoryNodeID(.tool)))
        XCTAssertNil(scene.node(id: MemoryGraphScene.categoryNodeID(.identity)))
    }

    /// 未知持久化分类必须进入“其他”，不能丢失用户已经保存的事实。
    func testUnknownCategoryIsPreservedAsOther() {
        let scene = MemoryGraphScene.make(facts: [
            makeFact(id: "a", category: "custom", value: "一条自定义事实")
        ])

        XCTAssertEqual(scene.factCount(in: .other), 1)
        XCTAssertNotNil(scene.node(id: MemoryGraphScene.factNodeID("a")))
    }

    /// 聚焦事实时只保留“中心 → 所属分类 → 事实”这一条真实路径。
    func testFactFocusContainsOnlyItsStructuralPath() {
        let scene = MemoryGraphScene.make(facts: [
            makeFact(id: "a", category: "preference", value: "喜欢安静环境"),
            makeFact(id: "b", category: "tool", value: "常用终端"),
        ])

        let focused = scene.focusedNodeIDs(selectedID: MemoryGraphScene.factNodeID("a"))

        XCTAssertEqual(focused, [
            MemoryGraphScene.rootID,
            MemoryGraphScene.categoryNodeID(.preference),
            MemoryGraphScene.factNodeID("a"),
        ])
    }

    /// 语义关系只连接当前场景中真实存在的事实，旧向量不得形成悬空边。
    func testSceneFiltersSemanticLinksToVisibleFacts() {
        let facts = [
            makeFact(id: "a", category: "preference", value: "喜欢安静环境"),
            makeFact(id: "b", category: "communication", value: "希望回答简洁"),
        ]
        let scene = MemoryGraphScene.make(facts: facts, semanticLinks: [
            MemoryGraphSemanticLink(sourceFactID: "a", targetFactID: "b", score: 0.78),
            MemoryGraphSemanticLink(sourceFactID: "a", targetFactID: "stale", score: 0.91),
        ])

        XCTAssertEqual(scene.semanticEdges.count, 1)
        XCTAssertEqual(scene.semanticNeighbors(of: MemoryGraphScene.factNodeID("a")).first?.node.fact?.factId,
                       "b")
    }

    /// 语义开关关闭时只聚焦结构路径，开启后才加入无向语义邻居。
    func testFactFocusAddsSemanticNeighborsOnlyWhenRequested() {
        let facts = [
            makeFact(id: "a", category: "preference", value: "喜欢安静环境"),
            makeFact(id: "b", category: "communication", value: "希望回答简洁"),
        ]
        let scene = MemoryGraphScene.make(facts: facts, semanticLinks: [
            MemoryGraphSemanticLink(sourceFactID: "a", targetFactID: "b", score: 0.78),
        ])
        let selected = MemoryGraphScene.factNodeID("a")

        XCTAssertFalse(scene.focusedNodeIDs(selectedID: selected)
            .contains(MemoryGraphScene.factNodeID("b")))
        XCTAssertTrue(scene.focusedNodeIDs(selectedID: selected, includeSemanticNeighbors: true)
            .contains(MemoryGraphScene.factNodeID("b")))
    }

    /// 观察镜头只基于已有日期、置信度和来源字段筛选，不生成额外事实。
    func testMemoryGraphLensesUsePersistedObservationFields() {
        let now = MemoryGraphDate.parse("2026-07-17")!
        let recent = makeFact(id: "recent", category: "preference", value: "最近确认",
                              confidence: 0.82, source: "distill",
                              lastConfirmed: "2026-07-01")
        let old = makeFact(id: "old", category: "preference", value: "很久以前",
                           confidence: 0.61, source: "distill",
                           lastConfirmed: "2026-01-01")
        let remembered = makeFact(id: "remembered", category: "tool", value: "主动记住",
                                  confidence: 0.9, source: "remember",
                                  lastConfirmed: "2026-06-01")

        XCTAssertTrue(MemoryGraphLens.recent.matches(recent, now: now))
        XCTAssertFalse(MemoryGraphLens.recent.matches(old, now: now))
        XCTAssertTrue(MemoryGraphLens.lowConfidence.matches(old, now: now))
        XCTAssertTrue(MemoryGraphLens.remembered.matches(remembered, now: now))
        XCTAssertFalse(MemoryGraphLens.remembered.matches(recent, now: now))
    }

    /// 构造图谱测试使用的最小画像事实。
    private func makeFact(id: String, category: String, value: String,
                          confidence: Double = 0.8, source: String = "distill",
                          lastConfirmed: String = "2026-07-01") -> EvolveProfileFact {
        EvolveProfileFact(factId: id, category: category, key: id, value: value,
                          confidence: confidence, source: source, firstSeen: "2026-01-01",
                          lastConfirmed: lastConfirmed, confirmations: 2)
    }
}
