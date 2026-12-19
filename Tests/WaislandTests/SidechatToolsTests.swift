import XCTest
@testable import Waisland

/// `list_sidechats` / `read_sidechat` 的回归:主会话按线程 id 读侧聊原文,窗口、翻页提示与字数上限要稳定。
@MainActor
final class SidechatToolsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    private func lines(_ n: Int, text: (Int) -> String = { "第\($0)条" }) -> [SidechatLine] {
        (0..<n).map { SidechatLine(fromUser: $0 % 2 == 0, text: text($0)) }
    }

    private func render(_ lines: [SidechatLine], start: Int? = nil, limit: Int = 30) -> String {
        SessionCenter.renderSidechat(title: "简历", threadID: "t-1", state: "空闲",
                                       lastActivity: Date(timeIntervalSince1970: 0),
                                       lines: lines, start: start, limit: limit)
    }

    func testDefaultWindowIsTheMostRecentStretch() {
        let out = render(lines(50), limit: 10)
        XCTAssertTrue(out.contains("共 50 条消息,下面是第 40–49 条。"), out)
        XCTAssertTrue(out.contains("更早的用 start=30 读。"), out)
        XCTAssertFalse(out.contains("后面的用"), out)
        XCTAssertTrue(out.contains("[#49 WAI]\n第49条"))
        XCTAssertFalse(out.contains("[#39 "))
    }

    func testStartReadsForwardAndPointsToTheRest() {
        let out = render(lines(50), start: 5, limit: 10)
        XCTAssertTrue(out.contains("下面是第 5–14 条。"), out)
        XCTAssertTrue(out.contains("更早的用 start=0 读。"), out)
        XCTAssertTrue(out.contains("后面的用 start=15 读。"), out)
        XCTAssertTrue(out.contains("[#5 WAI]"))
    }

    func testLongMessageIsCutWithItsOriginalLength() {
        let long = String(repeating: "长", count: SessionCenter.sidechatMessageCap + 50)
        let out = render([SidechatLine(fromUser: true, text: long)])
        XCTAssertTrue(out.contains("…(本条截断,原文共 \(long.count) 字)"), out)
    }

    /// 总字数到顶就停,但至少给一条;停下的位置要能接着翻。
    func testBudgetStopsTheWindowEarly() {
        let big = String(repeating: "字", count: 5_000)
        let out = render(lines(20) { _ in big }, limit: 20)
        let shown = out.components(separatedBy: "[#").count - 1
        XCTAssertEqual(shown, 3)   // 每条截到 3000 字(约 3040 含头尾),预算 12000 → 三条
        XCTAssertTrue(out.contains("下面是第 17–19 条。更早的用 start=0 读。"), out)
    }

    /// 内存里的系统提示(没有对应用户轮的助手消息)不算对话,附件以文件名带出。
    func testSystemNotesAreDroppedAndAttachmentsNamed() {
        let msgs = [
            ChatMessage(role: .user, text: "看看这份", filePaths: ["/tmp/a/简历.pdf"]),
            ChatMessage(role: .assistant, text: "⚠️ 系统提示"),
            ChatMessage(role: .assistant, text: "看完了", feedbackIntent: "看看这份"),
        ]
        let out = SessionCenter.sidechatLines(msgs)
        XCTAssertEqual(out.map(\.text), ["看看这份\n(附件:简历.pdf)", "看完了"])
        XCTAssertEqual(out.map(\.fromUser), [true, false])
    }

    /// 岛上的侧聊按线程 id 和标题都能读到;主会话自己读不到。
    func testReadsAnOpenSidechatByIDOrTitleButNotMain() async {
        let vm = IslandViewModel()
        let side = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        side.customTitle = "简历润色"
        side.dormantThreadID = "t-side"
        side.isDormant = true
        side.messages = [ChatMessage(role: .user, text: "帮我改简历"),
                         ChatMessage(role: .assistant, text: "改好了", feedbackIntent: "帮我改简历")]
        vm.chatSessions.append(side)

        let byID = await vm.sidechatTranscript(id: "t-side", start: nil, limit: 30)
        XCTAssertNil(byID.error)
        XCTAssertTrue(byID.text?.contains("侧聊「简历润色」(id t-side,休眠,") ?? false, byID.text ?? "")
        XCTAssertTrue(byID.text?.contains("[#1 WAI]\n改好了") ?? false)

        let byTitle = await vm.sidechatTranscript(id: "简历润色", start: nil, limit: 30)
        XCTAssertEqual(byTitle.text, byID.text)

        let list = await vm.sidechatList(includeClosed: false, limit: 10)
        XCTAssertTrue(list.contains("\"id\" : \"t-side\""), list)
        XCTAssertTrue(list.contains("\"state\" : \"休眠\""), list)

        side.memoryEnabled = false
        let hidden = await vm.sidechatList(includeClosed: false, limit: 10)
        XCTAssertFalse(hidden.contains("t-side"))
        for key in ["t-side", "简历润色"] {
            let result = await vm.sidechatTranscript(id: key, start: nil, limit: 30)
            XCTAssertNil(result.text)
        }
        let invalid = await vm.center.sessionReference(id: "../invalid")
        XCTAssertFalse(invalid.ok)

        UserDefaults.standard.set("t-main", forKey: SettingsKeys.mainThreadID)
        defer { UserDefaults.standard.removeObject(forKey: SettingsKeys.mainThreadID) }
        let main = await vm.sidechatTranscript(id: "t-main", start: nil, limit: 30)
        XCTAssertNil(main.text)
        XCTAssertEqual(main.error, "这是主会话本身,不是侧聊。")
    }

    /// 子智能体线程的 rollout 带 source.subagent,不能被当成用户开的侧聊列出来。
    func testSubagentRolloutsAreFlagged() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wai-sub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let child = #"{"type":"session_meta","payload":{"id":"c1","originator":"wai-island","timestamp":"2026-10-26T10:00:00.000Z","source":{"subagent":{"thread_spawn":{"parent_thread_id":"p1"}}}}}"#
        let side = #"{"type":"session_meta","payload":{"id":"s1","originator":"wai-island","timestamp":"2026-10-26T09:00:00.000Z","source":"vscode"}}"#
        try child.write(to: dir.appendingPathComponent("rollout-c.jsonl"), atomically: true, encoding: .utf8)
        try side.write(to: dir.appendingPathComponent("rollout-s.jsonl"), atomically: true, encoding: .utf8)
        let byID = Dictionary(uniqueKeysWithValues: SessionStore.listMeta(roots: [dir], threadTitles: [:]).map { ($0.id, $0) })
        XCTAssertEqual(byID["c1"]?.isSubagent, true)
        XCTAssertEqual(byID["s1"]?.isSubagent, false)
    }
}
