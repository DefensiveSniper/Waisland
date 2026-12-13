import XCTest
@testable import Waisland

/// 模型的思考进处理过程折叠树的「思考」一行:实时链与 resume 链同一个构造函数、同一份词形。
final class ThinkingStepTests: XCTestCase {
    /// 原始思考优先;行内是首行(去掉 Markdown 加粗),全文留给悬停与详情窗。
    func testThinkingStepPrefersRawContent() throws {
        let step = try XCTUnwrap(AppServerBridge.thinkingStep(
            id: "r1", content: ["\n先看目录", "结构\n再决定改哪里\n"], summary: ["**Planning**"]))
        XCTAssertEqual(step.title, "思考")
        XCTAssertEqual(step.detail, "先看目录结构")
        XCTAssertEqual(step.raw, "先看目录结构\n再决定改哪里")
        XCTAssertEqual(step.full, step.raw)
        XCTAssertEqual(step.state, .done)
        XCTAssertTrue(step.isThinking)
        XCTAssertEqual(StepViewerView.inputText(for: step), "先看目录结构\n再决定改哪里")
    }

    /// 没有原始思考时用推理摘要;一个字都没有(只带签名)不成行。
    func testThinkingStepFallsBackToSummaryAndSkipsEmpty() throws {
        let step = try XCTUnwrap(AppServerBridge.thinkingStep(
            id: "r2", content: [], summary: ["**Planning the edit**\nLook at the file first."]))
        XCTAssertEqual(step.detail, "Planning the edit")
        XCTAssertNil(AppServerBridge.thinkingStep(id: "r3", content: ["  \n"], summary: []))
    }

    /// 实时链:reasoning item 只在完成时成行。
    func testLiveReasoningItemBecomesStepOnlyWhenCompleted() {
        let item: [String: Any] = ["type": "reasoning", "id": "r4", "content": ["想一想"], "summary": []]
        XCTAssertNil(AppServerBridge.stepSnapshot(forItem: item, completed: false))
        XCTAssertEqual(AppServerBridge.stepSnapshot(forItem: item, completed: true)?.detail, "想一想")
    }

    /// resume 链:rollout 里的 reasoning 条目重建成同样的一行,排在它之后的工具步骤之前;
    /// 只带签名的条目不成行。
    func testTranscriptRebuildsThinkingFromRollout() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-rollout-thinking-\(UUID().uuidString).jsonl")
        try [
            #"{"type":"event_msg","payload":{"type":"user_message","message":"列目录"}}"#,
            #"{"type":"response_item","payload":{"type":"reasoning","id":"rs1","summary":[],"content":[{"type":"reasoning_text","text":"先 ls 看看"}],"encrypted_content":"wai-chat-inline-think"}}"#,
            #"{"type":"response_item","payload":{"type":"reasoning","id":"rs2","summary":[],"content":[],"encrypted_content":"wai-chat-extra-content:{}"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"ls\"}","call_id":"c1"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"有 a.txt"}}"#,
        ].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let reply = try XCTUnwrap(SessionStore.transcript(of: url).last)
        XCTAssertEqual(reply.steps.map(\.title), ["思考", "运行 ls…"])
        XCTAssertEqual(reply.steps.first, AppServerBridge.thinkingStep(id: "rs1", content: ["先 ls 看看"], summary: []))
    }
}
