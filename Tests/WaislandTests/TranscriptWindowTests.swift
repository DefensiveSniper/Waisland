import XCTest
@testable import Waisland

/// 会话区渲染窗口：默认最近一页、起点对齐轮次、往前翻页、回底部复位。
@MainActor
final class TranscriptWindowTests: XCTestCase {
    private func turns(_ count: Int) -> [ChatMessage] {
        (0..<count).flatMap { index in
            [ChatMessage(role: .user, text: "问\(index)"), ChatMessage(role: .assistant, text: "答\(index)")]
        }
    }

    func testShortTranscriptShowsEverything() {
        let store = TranscriptStore()
        store.replace(with: turns(5))
        XCTAssertEqual(store.window.messages.count, 10)
        XCTAssertFalse(store.window.hasEarlier)
    }

    func testDefaultWindowIsLatestPageStartingAtUserMessage() {
        let store = TranscriptStore()
        let all = turns(30)
        store.replace(with: all)
        let window = store.window
        XCTAssertEqual(window.messages.count, TranscriptStore.windowPageSize)
        XCTAssertEqual(window.messages.first?.id, all[40].id)
        XCTAssertEqual(window.messages.first?.role, .user)
        XCTAssertTrue(window.hasEarlier)
    }

    /// 数够一页时若落在回复上，退一条带上它的提问，不把一问一答劈开。
    func testWindowNeverSplitsATurn() {
        let store = TranscriptStore()
        let all = [ChatMessage(role: .assistant, text: "开场")] + turns(10)
        store.replace(with: all)
        let window = store.window
        XCTAssertEqual(window.messages.first?.role, .user)
        XCTAssertEqual(window.messages.count, 20)
        XCTAssertTrue(window.hasEarlier)
    }

    /// 孤立助手消息（通知）自成一轮，可以作为窗口起点；压缩分割线不计条数。
    func testOrphanAssistantStartsTurnAndCompactionNotCounted() {
        let store = TranscriptStore()
        var all: [ChatMessage] = (0..<25).map { ChatMessage(role: .assistant, text: "通知\($0)") }
        all.insert(ChatMessage(role: .assistant, text: "", compactionEvent: .completed), at: 20)
        store.replace(with: all)
        let window = store.window
        XCTAssertEqual(window.messages.filter { $0.compactionEvent == nil }.count, 20)
        XCTAssertEqual(window.messages.first?.text, "通知5")
    }

    /// 先显示的最近几轮不满一页时,补上更早的记录不让窗口往上长(屏幕不跳);满一页时窗口照旧从末尾数。
    func testPrependKeepsShortWindowAndFullPageUnchanged() {
        let short = TranscriptStore()
        let recent = turns(4)
        short.replace(with: recent)
        short.prepend(turns(20))
        XCTAssertEqual(short.window.messages.map(\.id), recent.map(\.id))
        XCTAssertTrue(short.window.hasEarlier)

        let full = TranscriptStore()
        let page = turns(15)
        full.replace(with: page)
        let before = full.window.messages.map(\.id)
        full.prepend(turns(20))
        XCTAssertEqual(full.window.messages.map(\.id), before)
        XCTAssertNil(full.windowAnchorID)
    }

    func testRevealEarlierAddsAPageAndAnchorsAgainstAppends() {
        let store = TranscriptStore()
        let all = turns(25)
        store.replace(with: all)
        store.revealEarlierHistory()
        XCTAssertEqual(store.window.messages.first?.id, all[10].id)
        XCTAssertTrue(store.window.hasEarlier)

        store.append(contentsOf: turns(3))
        XCTAssertEqual(store.window.messages.first?.id, all[10].id)

        store.revealEarlierHistory()
        XCTAssertEqual(store.window.messages.first?.id, all[0].id)
        XCTAssertFalse(store.window.hasEarlier)
    }

    func testReplaceAndRemoveAllResetWindow() {
        let store = TranscriptStore()
        store.replace(with: turns(30))
        store.revealEarlierHistory()
        XCTAssertNotNil(store.windowAnchorID)
        store.replace(with: turns(30))
        XCTAssertNil(store.windowAnchorID)

        store.revealEarlierHistory()
        store.removeAll()
        XCTAssertNil(store.windowAnchorID)
    }

    func testReturningToBottomResetsWindowAfterDelay() async throws {
        let store = TranscriptStore()
        store.windowResetDelay = .milliseconds(50)
        store.replace(with: turns(30))
        store.revealEarlierHistory()

        store.noteViewport(atBottom: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(store.windowAnchorID)
        XCTAssertEqual(store.window.messages.count, TranscriptStore.windowPageSize)
    }

    func testLeavingBottomCancelsReset() async throws {
        let store = TranscriptStore()
        store.windowResetDelay = .milliseconds(80)
        store.replace(with: turns(30))
        store.revealEarlierHistory()

        store.noteViewport(atBottom: true)
        store.noteViewport(atBottom: false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(store.windowAnchorID)
    }
}
