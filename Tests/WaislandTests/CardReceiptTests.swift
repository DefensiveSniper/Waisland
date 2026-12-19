import XCTest
@testable import Waisland

/// 回执两条来路(实时答卡、rollout 重建)必须得出同一份内容,且重建后排在同一段之前。
final class CardReceiptTests: XCTestCase {
    func testDraftValidatesAllQuestionsAndKeepsCustomTextAcrossSelectionChanges() {
        let choice = UserInputQuestion(id: "a", header: "", question: "范围", isSecret: false,
                                       options: [UserInputOption(label: "全部", description: "")])
        let free = UserInputQuestion(id: "b", header: "", question: "补充", isSecret: true, options: [])
        let questions = [choice, free]
        var draft = UserInputDraft()
        draft.selections[choice.id] = UserInputDraft.customOption
        draft.texts[choice.id] = " \n "
        XCTAssertFalse(draft.answered(choice))
        draft.texts[choice.id] = " 仅当前页 "
        XCTAssertNil(draft.answers(for: questions))
        draft.texts[free.id] = "  示例\n"
        draft.selections[choice.id] = "全部"
        XCTAssertEqual(draft.answers(for: questions), ["a": ["全部"], "b": ["示例"]])
        draft.selections[choice.id] = UserInputDraft.customOption
        XCTAssertEqual(draft.answers(for: questions), ["a": ["仅当前页"], "b": ["示例"]])
    }

    func testRolloutRebuildMatchesLiveReceipt() throws {
        let args: [String: Any] = ["questions": [[
            "id": "order", "header": "页序与视觉", "question": "确认生成吗？",
            "options": [["label": "确认生成（推荐）", "description": "按预览 A 完成。"],
                        ["label": "修改视觉", "description": "换预览 B。"]],
        ], [
            "id": "color", "header": "主色", "question": "主色用哪个？",
            "options": [["label": "沿用年度色", "description": ""]],
        ]]]
        let output = #"{"answers":{"order":{"answers":["确认生成（推荐）"]},"color":{"answers":["用 #1F6FEB"]}}}"#
        let argsJSON = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!

        // 实时链:同样的题与答
        let live = UserInputRequest(questions: [
            UserInputQuestion(id: "order", header: "页序与视觉", question: "确认生成吗？", isSecret: false, options: [
                UserInputOption(label: "确认生成（推荐）", description: "按预览 A 完成。"),
                UserInputOption(label: "修改视觉", description: "换预览 B。"),
            ]),
            UserInputQuestion(id: "color", header: "主色", question: "主色用哪个？", isSecret: false, options: [
                UserInputOption(label: "沿用年度色", description: ""),
            ]),
        ]) { _ in }
        let liveReceipt = try XCTUnwrap(CardReceipt.question(
            live, answers: ["order": ["确认生成（推荐）"], "color": ["用 #1F6FEB"]], segment: 1, at: nil))

        // rollout 链:先说一段、再问、答完再说一段 → 回执排在第二段之前
        func line(_ object: [String: Any]) throws -> String {
            String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        }
        let rollout = try [
            line(["type": "event_msg", "payload": ["type": "user_message", "message": "做成四页 HTML"]]),
            line(["type": "event_msg", "payload": ["type": "agent_message", "message": "需要你定一下。"]]),
            line(["type": "response_item", "payload": ["type": "function_call", "name": "request_user_input",
                                                       "call_id": "c1", "arguments": argsJSON]]),
            line(["type": "response_item", "payload": ["type": "function_call_output", "call_id": "c1",
                                                       "output": output]]),
            line(["type": "event_msg", "payload": ["type": "agent_message", "message": "好，按预览 A 生成。"]]),
        ].joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString).jsonl")
        try rollout.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let reply = try XCTUnwrap(SessionStore.transcript(of: url).last)
        XCTAssertEqual(reply.sealedSegments, ["需要你定一下。", "好，按预览 A 生成。"])
        let rebuilt = try XCTUnwrap(reply.receipts.first)
        XCTAssertEqual(rebuilt.segment, liveReceipt.segment)
        XCTAssertEqual(rebuilt.body, liveReceipt.body)
        guard case .question(let answers) = rebuilt.body else { return XCTFail("应是询问回执") }
        XCTAssertFalse(answers[0].isCustom)
        XCTAssertEqual(answers[0].detail, "按预览 A 完成。")
        XCTAssertTrue(answers[1].isCustom)
    }

    /// 真走一遍作答入口:回执落到这一轮正在写的回复上、钉在已写完的段数;
    /// 别的会话转来的卡,记到跑那一轮的会话,不记到正看着的会话。
    @MainActor
    func testAnsweringCardsLeavesReceiptsOnTheTurnsReply() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let main = center.mainChat
        let reply = ChatMessage(role: .assistant, text: "推送前先确认一下。", isStreaming: true,
                                sealedSegments: ["推送前先确认一下。"], segmentStepMarks: [0])
        main.transcript.append(ChatMessage(role: .user, text: "推上去"))
        main.transcript.append(reply)
        main.transcript.beginStreamingReply(id: reply.id)

        var decisions: [Bool] = []
        main.present(ApprovalRequest(command: "git push origin main", cwd: "/tmp") { decisions.append($0) })
        surface.resolveApproval(approve: true)
        XCTAssertEqual(decisions, [true])
        let receipt = try XCTUnwrap(reply.receipts.first)
        XCTAssertEqual(reply.receipts.count, 1)
        XCTAssertEqual(receipt.segment, 1)
        guard case .approval(_, _, let command, _, _, let approved) = receipt.body else { return XCTFail("应是审批回执") }
        XCTAssertEqual(command, "git push origin main")
        XCTAssertTrue(approved)

        let side = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        center.chatSessions.append(side)
        let sideReply = ChatMessage(role: .assistant, text: "", isStreaming: true)
        side.transcript.append(sideReply)
        side.transcript.beginStreamingReply(id: sideReply.id)
        main.present(UserInputRequest(questions: [
            UserInputQuestion(id: "q", header: "方向", question: "先做检索还是评测？", isSecret: false, options: []),
        ], owner: .session(side.id)) { _ in })
        surface.resolveUserInput(["q": ["先检索"]])
        XCTAssertEqual(sideReply.receipts.count, 1)
        XCTAssertEqual(sideReply.receipts.first?.segment, 0)
        XCTAssertEqual(reply.receipts.count, 1, "转来的卡不该记到主会话")
    }

    /// 卡被收走时的空答不是用户的决定,不出回执;敏感题只留圆点。
    func testEmptyAnswerNoReceiptAndSecretMasked() {
        let request = UserInputRequest(questions: [
            UserInputQuestion(id: "pwd", header: "口令", question: "输入口令", isSecret: true, options: []),
        ]) { _ in }
        XCTAssertNil(CardReceipt.question(request, answers: [:], segment: 0, at: nil))
        let receipt = CardReceipt.question(request, answers: ["pwd": ["hunter2"]], segment: 0, at: nil)
        guard case .question(let answers)? = receipt?.body else { return XCTFail("应是询问回执") }
        XCTAssertEqual(answers.first?.answer, CardReceipt.secretMask)
    }
}
