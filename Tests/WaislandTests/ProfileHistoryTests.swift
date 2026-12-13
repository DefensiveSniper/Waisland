import XCTest
@testable import Waisland

/// 共享记忆增量同步的回归:按事实 id 合并净变化、排除本会话自己的写入、控量,以及历史文件的增量读取。
final class ProfileHistoryTests: XCTestCase {

    private func ev(_ seq: Int, _ op: String, id: String = "pf_a", key: String = "语言偏好",
                    value: String, prev: String? = nil, thread: String? = "t-side", lane: String = "side",
                    source: String = "remember", title: String? = "会话管理",
                    category: String = "preference") -> ProfileEvent {
        var o: [String: Any] = ["seq": seq, "op": op, "id": id, "category": category, "key": key,
                                "value": value, "source": source, "lane": lane,
                                "ts": "2026-10-26T15:4\(seq % 10):07+08:00"]
        if let prev { o["prev"] = ["key": key, "value": prev] }
        if let thread { o["thread"] = thread }
        if let title { o["title"] = title }
        return ProfileEvent(json: o)!
    }

    func testAddThenDeleteCancels() {
        let out = ProfileHistory.coalesce([ev(1, "add", value: "中文"), ev(2, "delete", value: "中文")],
                                          excludingThread: "t-main")
        XCTAssertTrue(out.isEmpty)
    }

    func testUpdateChainShowsSnapshotValueToLatest() {
        let out = ProfileHistory.coalesce([ev(3, "update", value: "B", prev: "A"),
                                           ev(4, "update", value: "C", prev: "B")],
                                          excludingThread: "t-main")
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].kind, .changed)
        XCTAssertEqual(out[0].oldValue, "A")
        XCTAssertEqual(out[0].value, "C")
    }

    func testChangedBackToOriginalCancels() {
        let out = ProfileHistory.coalesce([ev(3, "update", value: "B", prev: "A"),
                                           ev(4, "update", value: "A", prev: "B")],
                                          excludingThread: nil)
        XCTAssertTrue(out.isEmpty)
    }

    func testOwnLatestWriteIsSkipped() {
        let events = [ev(5, "update", value: "B", prev: "A", thread: "t-other"),
                      ev(6, "update", value: "C", prev: "B", thread: "t-main", lane: "main")]
        XCTAssertTrue(ProfileHistory.coalesce(events, excludingThread: "t-main").isEmpty)
        XCTAssertEqual(ProfileHistory.coalesce(events, excludingThread: "t-other").first?.value, "C")
    }

    func testDeleteShowsTheRemovedValue() {
        let out = ProfileHistory.coalesce([ev(7, "delete", value: "Edge", source: "panel", category: "tool")],
                                          excludingThread: nil)
        XCTAssertEqual(out.first?.kind, .removed)
        let text = ProfileHistory.syncText(out, round: 1) ?? ""
        XCTAssertTrue(text.contains("- [常用] 语言偏好:Edge(用户在设置里删除,10-26 15:47)"), text)
    }

    func testSyncTextNamesTheOriginAndRound() {
        let out = ProfileHistory.coalesce([ev(1, "add", key: "侧聊归档", value: "不要侧聊归档功能",
                                              category: "decision")], excludingThread: "t-main")
        let text = ProfileHistory.syncText(out, round: 3) ?? ""
        XCTAssertTrue(text.contains("同步 #3"), text)
        XCTAssertTrue(text.contains("+ [决定] 侧聊归档:不要侧聊归档功能(侧聊「会话管理」写入,10-26 15:41)"), text)
    }

    /// 同步正文要远低于内核 1000 token 的截断线:最多 12 行,值截到 80 字,多出的写一句。
    func testSyncTextIsCapped() {
        let long = String(repeating: "长", count: 200)
        let events = (1...15).map { ev($0, "add", id: "pf_\($0)", key: "k\($0)", value: long) }
        let text = ProfileHistory.syncText(ProfileHistory.coalesce(events, excludingThread: nil), round: 1) ?? ""
        XCTAssertEqual(text.components(separatedBy: "\n").filter { $0.hasPrefix("+ ") }.count, 12)
        XCTAssertTrue(text.contains("另有 3 条变化没列出"), text)
        XCTAssertFalse(text.contains(String(repeating: "长", count: 81)))
    }

    func testSnapshotSeqIsReadFromCookbook() {
        XCTAssertEqual(ProfileHistory.snapshotSeq(inCookbook: "<!-- profile_seq: 42 -->\n## 关于你"), 42)
        XCTAssertNil(ProfileHistory.snapshotSeq(inCookbook: "## 关于你"))
    }

    /// 文件只追加:第二次读只解析新增的行;写到一半的行留给下次。
    func testIncrementalRead() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hist-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = { (seq: Int) in #"{"seq": \#(seq), "op": "add", "id": "pf_\#(seq)", "key": "k", "value": "v"}"# }
        try (line(1) + "\n" + line(2) + "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ProfileHistory.all(url: url).map(\.seq), [1, 2])
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: Data((line(3) + "\n" + #"{"seq": 4, "op""#).utf8))
        try h.close()
        XCTAssertEqual(ProfileHistory.all(url: url).map(\.seq), [1, 2, 3])
        XCTAssertEqual(ProfileHistory.events(after: 2, url: url).map(\.seq), [3])
    }

    func testHistoryTextListsTheChain() {
        let text = ProfileHistory.historyText([ev(1, "add", value: "A"),
                                               ev(2, "update", value: "B", prev: "A", thread: "t-main", lane: "main")],
                                              query: "语言偏好")
        XCTAssertTrue(text.contains("共 2 次"), text)
        XCTAssertTrue(text.contains("修改:A → B(主会话写入)"), text)
    }

    /// 线程恢复时认上下文里的序号:开发者消息和压缩记录算,基础指令和工具输出里读到的不算。
    func testInjectedSeqOnlyTrustsDeveloperContext() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let meta = #"{"timestamp":"t","type":"session_meta","payload":{"base_instructions":{"text":"<!-- profile_seq: 3 -->"}}}"#
        let developer = #"{"timestamp":"t","type":"response_item","payload":{"type":"message","role":"developer","content":[{"text":"BEGINS\n<!-- profile_seq: 7 -->"}]}}"#
        let tool = #"{"timestamp":"t","type":"response_item","payload":{"type":"function_call_output","output":"<!-- profile_seq: 99 -->"}}"#
        try [meta, tool].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(MemorySummary.injectedSeq(inRollout: url.path), "旧线程只有基础指令里的序号,要补注入")
        try [meta, developer, tool].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(MemorySummary.injectedSeq(inRollout: url.path), 7)
        let compacted = #"{"timestamp":"t","type":"compacted","payload":{"replacement_history":[{"type":"message","role":"user","content":[{"text":"<!-- profile_seq: 999 -->"}]},{"type":"message","role":"developer","content":[{"text":"<!-- profile_seq: 9 -->"}]}]}}"#
        try [meta, developer, tool, compacted].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(MemorySummary.injectedSeq(inRollout: url.path), 9, "压缩记录里只认开发者消息")
        let bare = #"{"timestamp":"t","type":"compacted","payload":{"message":"摘要","replacement_history":[]}}"#
        try [meta, developer, bare].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(MemorySummary.injectedSeq(inRollout: url.path), "压缩前的序号已经不在上下文里")
        try [meta, developer, bare, developer].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(MemorySummary.injectedSeq(inRollout: url.path), 7, "压缩后重新注入的算")
    }
}
