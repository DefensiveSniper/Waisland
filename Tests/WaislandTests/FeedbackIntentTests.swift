import XCTest
@testable import Waisland

@MainActor
final class FeedbackIntentTests: XCTestCase {
    /// nil 与空字符串语义不同：系统消息不反馈，附件-only 用户轮次仍是有效 intent。
    func testChatMessageDistinguishesSystemAndAttachmentOnlyIntent() {
        let system = ChatMessage(role: .assistant, text: "系统提示")
        let attachmentOnly = ChatMessage(role: .assistant, text: "结果", feedbackIntent: "")

        XCTAssertNil(system.feedbackIntent)
        XCTAssertEqual(attachmentOnly.feedbackIntent, "")
    }

    /// 历史解析绑定最近用户原文，并按实时流式规则保留连续 assistant 片段的段落边界。
    func testSessionTranscriptPrebindsFeedbackIntent() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-feedback-intent-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let lines = [
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第一个问题"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第一段"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第二段"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第二个问题"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第二个回答"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let messages = SessionStore.transcript(of: url)

        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[1].text, "第一段\n\n第二段")
        XCTAssertEqual(messages[1].feedbackIntent, "第一个问题")
        XCTAssertEqual(messages[3].feedbackIntent, "第二个问题")
    }

    /// 历史解析把每条回复绑定到所属线程与轮次，反馈据此精确归属到内核轮次。
    func testSessionTranscriptBindsThreadAndTurn() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-feedback-turn-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let lines = [
            #"{"type":"session_meta","payload":{"id":"thread-1","originator":"wai-island"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第一个问题"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第一个回答"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-2"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第二个问题"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第二个回答"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let messages = SessionStore.transcript(of: url)

        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[1].threadID, "thread-1")
        XCTAssertEqual(messages[1].turnID, "turn-1")
        XCTAssertEqual(messages[3].turnID, "turn-2")
    }

    /// 时间:用户消息取自己那行的时刻;回复从本轮 task_started 起、到 task_complete / turn_aborted 止。
    /// 一个字没出就被停下的轮次,补出来的步骤消息也要拿到自己那一轮的起止(不是下一轮的)。
    func testSessionTranscriptRestoresMessageTimes() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-message-times-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let lines = [
            #"{"timestamp":"2026-11-14T10:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
            #"{"timestamp":"2026-11-14T10:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"第一个问题"}}"#,
            #"{"timestamp":"2026-11-14T10:00:30.000Z","type":"event_msg","payload":{"type":"agent_message","message":"第一个回答"}}"#,
            #"{"timestamp":"2026-11-14T10:01:00.000Z","type":"event_msg","payload":{"type":"task_complete"}}"#,
            #"{"timestamp":"2026-11-14T10:30:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#,
            #"{"timestamp":"2026-11-14T10:30:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"跑一下"}}"#,
            #"{"timestamp":"2026-11-14T10:30:05.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"ls\"}"}}"#,
            #"{"timestamp":"2026-11-14T10:30:20.000Z","type":"event_msg","payload":{"type":"turn_aborted"}}"#,
            #"{"timestamp":"2026-11-14T11:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t3"}}"#,
            #"{"timestamp":"2026-11-14T11:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"第三个问题"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let messages = SessionStore.transcript(of: url)
        let iso = ISO8601DateFormatter()
        func t(_ s: String) -> Date { iso.date(from: "2026-11-14T\(s)Z")! }

        XCTAssertEqual(messages.map(\.role), [.user, .assistant, .user, .assistant, .user])
        XCTAssertEqual(messages[0].createdAt, t("10:00:01"))
        XCTAssertEqual(messages[1].createdAt, t("10:00:00"))
        XCTAssertEqual(messages[1].finishedAt, t("10:01:00"))
        XCTAssertEqual(messages[3].createdAt, t("10:30:00"))
        XCTAssertEqual(messages[3].finishedAt, t("10:30:20"))
        XCTAssertEqual(messages[4].createdAt, t("11:00:01"))
        XCTAssertNil(messages[4].finishedAt)
    }

    /// 图片事件先建立空助手气泡时，后续首段正文不能被加上多余的前导空行。
    func testSessionTranscriptDoesNotPrefixFirstTextAfterImage() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-image-before-text-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let lines = [
            #"{"type":"event_msg","payload":{"type":"user_message","message":"生成图片"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"send_image","arguments":"{\"path\":\"/tmp/result.png\"}"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"图片已生成"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let messages = SessionStore.transcript(of: url)

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[1].text, "图片已生成")
        XCTAssertEqual(messages[1].imagePaths, ["/tmp/result.png"])
    }

    /// assistant 出现在任何用户消息之前时没有反馈归属，不能伪造一个空 intent。
    func testOrphanAssistantHasNoFeedbackIntent() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-orphan-assistant-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = #"{"type":"event_msg","payload":{"type":"agent_message","message":"孤立消息"}}"#
        try line.write(to: url, atomically: true, encoding: .utf8)

        let messages = SessionStore.transcript(of: url)

        XCTAssertEqual(messages.count, 1)
        XCTAssertNil(messages[0].feedbackIntent)
    }
}
