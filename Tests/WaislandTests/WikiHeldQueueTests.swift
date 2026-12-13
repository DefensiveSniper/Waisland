import XCTest
@testable import Waisland

@MainActor
final class WikiHeldQueueTests: XCTestCase {
    private let first = WikiBridge.HeldItem(id: "h1", agent: "claude-web", target: "pages/A.md", op: "new")
    private let second = WikiBridge.HeldItem(id: "h2", agent: "gemini", target: "pages/B.md", op: "append")

    func testRefreshLoadsAndDeferredDropsOutOfTheCount() async {
        let queue = WikiHeldQueue(sources: .fixed([first, second]))
        queue.refresh()
        await settle { queue.items.count == 2 }
        XCTAssertEqual(count(queue), 2)

        queue.deferItem("h1")
        XCTAssertEqual(queue.items.count, 2, "先放着不动队列本身")
        XCTAssertEqual(count(queue), 1)
    }

    func testApproveRemovesOnlyWhenItSucceeds() async {
        var held = [first, second]
        let sources = WikiHeldQueue.Sources(load: { held }, approve: { id in
            held.removeAll { $0.id == id }
            return id == "h1"
        })
        let queue = WikiHeldQueue(sources: sources, items: [first, second])
        queue.approve("h1")
        await settle { queue.approving.isEmpty && queue.items.count == 1 }
        XCTAssertEqual(queue.items.map(\.id), ["h2"])
    }

    func testNewWikiEventsTriggerAReload() async {
        var held: [WikiBridge.HeldItem] = []
        let queue = WikiHeldQueue(sources: .init(load: { held }, approve: { _ in false }))
        queue.start()
        await settle { true }
        XCTAssertTrue(queue.items.isEmpty)

        held = [first]
        NotificationCenter.default.post(name: .wikiEventsDidArrive, object: nil)
        await settle { queue.items.count == 1 }
        XCTAssertEqual(queue.items.map(\.id), ["h1"])
    }

    /// 侧边栏与首页都用这条算等你数
    private func count(_ queue: WikiHeldQueue) -> Int {
        NeedsYou.collect(chats: [], held: queue.items, deferred: queue.deferred, waiting: []).count
    }

    private func settle(until done: () -> Bool) async {
        for _ in 0..<50 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
            if done() { return }
        }
    }
}
