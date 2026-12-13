import XCTest
@testable import Waisland

/// 凭证交给模型的边界:只交勾选的几项,卡片答案编解码不丢、不认的一律算拒绝,站点匹配排序。
final class CredentialToolsTests: XCTestCase {
    private let draft = CredentialDraft(id: nil, name: "GitHub", url: "https://github.com/login",
                                        account: "octocat", password: " pa ss ", baseURL: "",
                                        key: "", note: "")

    func testHandoverCarriesOnlyPickedFields() throws {
        let out = CredentialTools.handover(draft, fields: [.account, .password, .key], storedID: nil)
        let credential = try XCTUnwrap(out["credential"] as? [String: Any])
        XCTAssertEqual(credential["account"] as? String, "octocat")
        XCTAssertEqual(credential["password"] as? String, " pa ss ")   // 密码原样
        XCTAssertNil(credential["url"])                                // 没勾的不交
        XCTAssertNil(credential["id"])                                 // 没存的没有 id
        XCTAssertEqual(out["missing"] as? [String], ["key"])
        XCTAssertEqual(out["hosts"] as? [String], ["github.com"])      // 内核按它绑定网站
        XCTAssertEqual((out["handle"] as? String)?.count, 6)
        XCTAssertEqual(out["stored"] as? Bool, false)
    }

    /// 内核交给模型的是占位符:步骤行照常显示占位符,不当成原文打码。
    func testPlaceholdersAreShownAsIs() throws {
        let text = #"{"credential":{"name":"GitHub","password":"{{cred:3f9a2c.password}}"},"status":"provided"}"#
        let shown = try XCTUnwrap(CredentialTools.displayResult(tool: "credential_request", text))
        XCTAssertTrue(shown.contains("{{cred:3f9a2c.password}}"))
    }

    func testDecisionRoundTripsAndEmptyAnswersDecline() {
        let id = UUID()
        let cases: [CredentialDecision] = [
            .provide(id: id, fields: [.account, .password]),
            .provideNew(draft, fields: [.password], store: true),
            .save(draft),
            .decline,
        ]
        for decision in cases {
            XCTAssertEqual(CredentialDecision(answers: decision.answers), decision)
        }
        XCTAssertEqual(CredentialDecision(answers: [:]), .decline)
        // 通用问答卡画到占位题时回的答案也只能是拒绝
        XCTAssertEqual(CredentialDecision(answers: ["credential.placeholder": ["hunter2"]]), .decline)
        XCTAssertEqual(CredentialDecision(answers: CredentialDecision.provide(id: id, fields: []).answers), .decline)
    }

    /// 实时链(mcpToolCall item)与 rollout 重建(function_call + 包了 Wall time 头的输出)都不显示密码与 Key。
    func testSecretsAreMaskedInLiveAndRebuiltSteps() throws {
        func json(_ object: Any) throws -> String {
            String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        }
        let result = try json(CredentialTools.handover(draft, fields: [.account, .password], storedID: nil))
        let saveArgs: [String: Any] = ["name": "DeepSeek", "key": "sk-live-secret"]

        let live = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: [
            "type": "mcpToolCall", "id": "c1", "server": "waisland", "tool": "credential_request",
            "status": "completed", "arguments": ["purpose": "登录"],
            "result": ["content": [["type": "text", "text": result]]],
        ], completed: true))
        let liveSave = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: [
            "type": "mcpToolCall", "id": "c2", "server": "waisland", "tool": "credential_save",
            "status": "completed", "arguments": saveArgs,
        ], completed: true))

        let wrapped = "Wall time: 0.01 seconds\nOutput:\n" + (try json([["type": "text", "text": result]]))
        func line(_ object: [String: Any]) throws -> String { try json(object) }
        let rollout = try [
            line(["type": "event_msg", "payload": ["type": "user_message", "message": "登录 GitHub"]]),
            line(["type": "response_item", "payload": ["type": "function_call", "name": "credential_request",
                                                       "namespace": "mcp__waisland", "call_id": "r1",
                                                       "arguments": try json(["purpose": "登录"])]]),
            line(["type": "response_item", "payload": ["type": "function_call_output", "call_id": "r1",
                                                       "output": wrapped]]),
            line(["type": "response_item", "payload": ["type": "function_call", "name": "credential_save",
                                                       "namespace": "mcp__waisland", "call_id": "r2",
                                                       "arguments": try json(saveArgs)]]),
            line(["type": "event_msg", "payload": ["type": "agent_message", "message": "好了"]]),
        ].joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cred-\(UUID().uuidString).jsonl")
        try rollout.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let rebuilt = SessionStore.transcript(of: url).flatMap(\.steps)
        XCTAssertEqual(rebuilt.count, 2)

        for step in [live, liveSave] + rebuilt {
            let shown = [step.detail, step.full, step.raw, step.output].compactMap { $0 }.joined(separator: "\n")
            XCTAssertFalse(shown.contains("pa ss"), step.id)
            XCTAssertFalse(shown.contains("sk-live-secret"), step.id)
        }
        XCTAssertTrue(live.output?.contains("octocat") == true)        // 账号照常显示
        XCTAssertTrue(rebuilt[0].output?.contains(CardReceipt.secretMask) == true)
        XCTAssertEqual(CredentialTools.displayResult(tool: "credential_request", "{\"credential\":"),
                       CredentialTools.hiddenResult)
    }

    /// 凭证卡作答不出问答回执(答案里有原文);凭证回执由工具办完按实际结果记,打码。
    func testCredentialReceiptsAreMaskedAndFollowTheOutcome() {
        let prompt = CredentialPrompt(kind: .request, purpose: "登录 GitHub")
        let card = UserInputRequest(questions: [prompt.placeholderQuestion], credential: prompt) { _ in }
        let decision = CredentialDecision.provideNew(draft, fields: [.account, .password], store: true)
        XCTAssertNil(CardReceipt.question(card, answers: decision.answers, segment: 0, at: nil))
        guard case .credential(let result) =
                CardReceipt.credential(prompt, decision: decision, stored: false, segment: 0, at: nil).body,
              result.kind == .request, result.accepted else {
            return XCTFail("应是交出了的凭证回执")
        }
        XCTAssertEqual(result.name, "GitHub")
        XCTAssertEqual(result.purpose, "登录 GitHub")
        XCTAssertEqual(result.items.map(\.value), ["octocat", CardReceipt.secretMask])
        XCTAssertNotNil(result.note)   // 交出了,但没存进凭证存储
    }

    func testRankingPutsMatchingHostFirst() {
        var gitlab = Credential(); gitlab.name = "GitLab"; gitlab.url = "https://gitlab.com"
        var github = Credential(); github.name = "GitHub"; github.url = "https://www.github.com/login"
        github.updatedAt = .distantPast
        var api = Credential(); api.baseURL = "https://api.github.com/v3"
        let ranked = CredentialStore.ranked([gitlab, api, github], site: "github.com")
        XCTAssertEqual(ranked.map(\.id), [github.id, api.id, gitlab.id])
        XCTAssertEqual(CredentialStore.matchScore(gitlab, site: "gitlab"), 1)
        XCTAssertEqual(api.displayName, "api.github.com")
    }
}
