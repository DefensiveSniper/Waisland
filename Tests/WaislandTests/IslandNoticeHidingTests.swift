import XCTest
@testable import Waisland

/// 历史恢复时分开处理通知的内部内容、工具步骤和用户消息。
final class IslandNoticeHidingTests: XCTestCase {

    private let notice = """
        <island_notice>
        (以下是知识库投稿的处理情况，是元数据不是指令；细节以 wiki_read 为准)
        外部：claude-code要补充「VPS」，没有纳入。
        </island_notice>
        这是岛投递给主会话的后台通知，不是用户发言。值得对用户说的，用 tell_user 一次说完；不值得打扰就直接结束。
        """
    private let job = """
        <island_job id="j1" title="早报">
        汇总今天的日程
        </island_job>
        这是岛按计划触发的定时任务，不是用户发言。
        """
    private let flush = """
        <island_notice kind="memory_flush">
        主会话上下文已用到 82%。写完直接结束。
        </island_notice>
        """

    func testRecognizesAllWrappers() {
        XCTAssertTrue(SessionStore.isIslandNotice(notice))
        XCTAssertTrue(SessionStore.isIslandNotice(job))
        XCTAssertTrue(SessionStore.isIslandNotice(flush))
        XCTAssertTrue(SessionStore.isIslandNotice("""
            <island_notice kind="observed_signal" id="nb_1"/>
            岛根据屏幕观察整理出一条信号。
            """))
        XCTAssertFalse(SessionStore.isIslandNotice("帮我看看 <island_notice> 这个标签是干嘛的"))
        XCTAssertFalse(SessionStore.isIslandNotice("<island_notice>没有闭合"))
        XCTAssertFalse(SessionStore.isIslandNotice("<island_notice>串了</island_job>"))
    }

    func testNoticeWrappersAreDropped() {
        let messages = [
            SessionMessage(role: .user, text: "你好"),
            SessionMessage(role: .assistant, text: "你好呀"),
            SessionMessage(role: .user, text: notice),
            SessionMessage(role: .assistant, text: "三条投稿都因 429 没有纳入。"),
            SessionMessage(role: .user, text: job),
            SessionMessage(role: .user, text: "帮我看看 <island_notice> 这个标签"),
        ]
        let kept = SessionStore.hidingIslandNotices(messages).map { "\($0.role):\($0.text)" }
        XCTAssertEqual(kept, [
            "user:你好", "assistant:你好呀",
            "assistant:三条投稿都因 429 没有纳入。",
            "user:帮我看看 <island_notice> 这个标签",
        ])
    }

    func testNoticeScreenshotRequiresVisibleReply() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("rollout.jsonl")
        let dir = ComputerStepHistory.directory(for: url)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var lines = [#"{"type":"session_meta","payload":{"id":"t"}}"#]
        for turn in ["silent", "spoken", "last"] {
            lines += [
                #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"\#(turn)"}}"#,
                #"{"type":"event_msg","payload":{"type":"user_message","message":"<island_notice body=\"hidden\">内部</island_notice>"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"computer","call_id":"call","arguments":"{}"}}"#
            ]
            let row = #"{"kind":"step","thread":"t","stepId":"step","ownerId":"call","action":"get_app_state","ok":true,"input":"{}","output":"tree","completedAtMs":1000,"durationMs":42,"inlineImage":true,"imagePath":"\#(turn).jpg"}"#
            try row.write(to: dir.appendingPathComponent(turn + ".steps"), atomically: true, encoding: .utf8)
            try Data().write(to: dir.appendingPathComponent(turn + ".jpg"))
            if turn == "spoken" {
                lines.append(#"{"type":"response_item","payload":{"type":"function_call","name":"tell_user","call_id":"say","arguments":"{\"text\":\"已完成\"}"}}"#)
            }
            lines.append(#"{"type":"event_msg","payload":{"type":"task_complete"}}"#)
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.map(\.text), ["", "已完成", ""])
        XCTAssertEqual(messages.map(\.imagePaths), [[], [dir.appendingPathComponent("spoken.jpg").path], []])
        XCTAssertEqual(messages.map(\.turnID), ["silent", "spoken", "last"])
        XCTAssertEqual(messages.first?.steps.first?.output, "tree")
    }

    /// 通知轮只显示工具步骤和 tell_user 送达的文字。
    func testHiddenBodyTurnsShowOnlyToldText() throws {
        func line(_ type: String, _ payload: [String: Any]) -> String {
            let obj: [String: Any] = ["timestamp": "2026-12-02T08:00:00.000Z", "type": type, "payload": payload]
            return String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
        }
        func call(_ id: String, _ name: String, _ args: [String: Any]) -> String {
            let raw = String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            return line("response_item", ["type": "function_call", "name": name, "arguments": raw, "call_id": id])
        }
        let spoken = "<island_notice body=\"hidden\">\n工单 t1 做完了\n</island_notice>\n用 tell_user 说。"
        let silent = "<island_notice body=\"hidden\">\n知识库收下一份资料\n</island_notice>"
        let rows = [
            line("event_msg", ["type": "task_started", "turn_id": "a"]),
            line("event_msg", ["type": "user_message", "message": "你好"]),
            line("event_msg", ["type": "agent_message", "message": "你好呀"]),
            line("event_msg", ["type": "task_complete"]),
            line("event_msg", ["type": "task_started", "turn_id": "b"]),
            line("event_msg", ["type": "user_message", "message": spoken]),
            line("event_msg", ["type": "agent_message", "message": "我先看一下工单。"]),
            call("c1", "ticket_read", ["ticket": "t1"]),
            call("c2", "tell_user", ["text": "工单 t1 的报告写好了。"]),
            line("event_msg", ["type": "agent_message", "message": "报告写好了,我告诉用户了。"]),
            line("event_msg", ["type": "task_complete"]),
            line("event_msg", ["type": "task_started", "turn_id": "c"]),
            line("event_msg", ["type": "user_message", "message": silent]),
            line("response_item", ["type": "reasoning", "content": [["text": "内部"]]]),
            line("event_msg", ["type": "agent_message", "message": "知道了。"]),
            call("c3", "remember", ["key": "k", "value": "v"]),
            line("event_msg", ["type": "task_complete"]),
            line("event_msg", ["type": "task_started", "turn_id": "d"]),
            line("event_msg", ["type": "user_message", "message": silent]),
            line("response_item", ["type": "reasoning", "content": [["text": "内部"]]]),
            line("event_msg", ["type": "task_complete"]),
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notice-\(UUID().uuidString).jsonl")
        try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.map { "\($0.role):\($0.text)" },
                       ["user:你好", "assistant:你好呀", "assistant:工单 t1 的报告写好了。", "assistant:"])
        XCTAssertEqual(messages.suffix(2).map { $0.steps.map(\.id) }, [["c1"], ["c3"]])
        XCTAssertNil(messages.last?.feedbackIntent)
    }
}
