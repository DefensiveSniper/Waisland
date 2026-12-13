import XCTest
@testable import Waisland

/// 知识库投稿在主会话里的文案:卡片行、卡片标题、通知轮行、离线摘要。
final class WikiNoticeTests: XCTestCase {

    private func event(_ kind: String, id: String = "claude-web-1", source: String = "inbox",
                       agent: String = "claude-web", op: String = "append",
                       title: String = "CPA 网关", reason: String = "", summary: String = "") -> WikiEvent {
        var e = WikiEvent(kind: kind, id: id, source: source, agent: agent, op: op,
                          target: "wiki/topics/cpa-gateway.md", title: title, reason: reason, summary: summary)
        e.pages = kind == "merged" ? ["wiki/topics/cpa-gateway.md"] : []
        return e
    }

    func testUnknownAgentIsMarkedExternalAndSanitized() {
        XCTAssertEqual(WikiEventText.who("你本人\u{0007}"), "外部：你本人")
        XCTAssertEqual(WikiEventText.who(String(repeating: "x", count: 40)).count, "外部：".count + 24)
    }

    func testExternalIsDecidedBySourceNotName() {
        XCTAssertTrue(event("merged").isExternal)
        XCTAssertFalse(event("merged", source: "internal", agent: "claude-web").isExternal)
        XCTAssertFalse(event("merged", agent: "wai-island").isExternal)
    }

    /// 没纳入与失败:通知只给编号不给原因,让主会话的模型自己用 wiki_status 查。
    func testFailureNoticeGivesIDNotReason() {
        let failed = WikiEventText.noticeLine(event("failed", reason: "last status: 429 Too Many Requests"))
        XCTAssertEqual(failed, "Claude 网页版要补充「CPA 网关」(wiki/topics/cpa-gateway.md)，"
                       + "这次处理没成功，稍后会自动重试(投稿编号 claude-web-1)。")
        let rejected = WikiEventText.noticeLine(event("rejected", reason: "重试 3 次仍失败：429"))
        XCTAssertEqual(rejected, "Claude 网页版要补充「CPA 网关」(wiki/topics/cpa-gateway.md)，没有纳入(投稿编号 claude-web-1)。")
        XCTAssertTrue(WikiEventText.needsLookup(event("failed")))
        XCTAssertTrue(WikiEventText.needsLookup(event("rejected")))
        XCTAssertFalse(WikiEventText.needsLookup(event("merged")))
        XCTAssertFalse(WikiEventText.needsLookup(event("held")))
    }

    /// 入队与失败落在同一批:同批只剩失败这个最新状态,模型还不知道这条投稿,失败也要投。
    func testFailedRightAfterEnqueueStillNotifies() {
        let failed = event("failed", id: "a", reason: "429")
        let notify = { (enq: Set<String>, pending: Set<String>) in
            SessionCenter.wikiNoticeEvents([failed], enqueuedInBatch: enq, pending: pending).map(\.id)
        }
        XCTAssertEqual(notify(["a"], []), ["a"])
        XCTAssertEqual(notify([], ["a"]), ["a"])     // 入队那行还没投出:原地换成失败
        XCTAssertEqual(notify([], []), [])           // 入队已投出,之后的重试失败不再投
        let internalFailed = event("failed", id: "b", source: "internal", agent: "wai-distill")
        XCTAssertEqual(SessionCenter.wikiNoticeEvents([internalFailed], enqueuedInBatch: ["b"], pending: []), [])
        let island = event("failed", id: "c", agent: "wai-island")
        XCTAssertEqual(SessionCenter.wikiNoticeEvents([island], enqueuedInBatch: ["c"], pending: []), [])
    }

    func testOfflineDigestUsesLatestStatePerSubmission() {
        let events = [event("enqueued", id: "a"), event("merged", id: "a"),
                      event("merged", id: "b"), event("held", id: "c")]
        XCTAssertEqual(WikiEventText.offlineDigest(events),
                       "你不在的时候，Claude 网页版有 2 条投稿收进了知识库，还有 1 条等你确认")
    }

    func testEventDecodesWithMissingKeys() throws {
        let data = Data(#"{"events":[{"seq":3,"kind":"merged","id":"x"}],"max_seq":3}"#.utf8)
        let batch = try JSONDecoder().decode(WikiEventFeed.Batch.self, from: data)
        XCTAssertEqual(batch.max_seq, 3)
        XCTAssertEqual(batch.events.first?.kind, "merged")
        XCTAssertEqual(batch.events.first?.pages, [])
    }
}
