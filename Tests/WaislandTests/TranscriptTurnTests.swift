import XCTest
@testable import Waisland

@MainActor
final class TranscriptTurnTests: XCTestCase {
    /// 用户与紧随其后的助手消息必须映射到同一轮，两个入口打开相同内容。
    func testLookupPairsUserAndAssistant() {
        let user = ChatMessage(role: .user, text: "问题")
        let assistant = ChatMessage(role: .assistant, text: "回答")

        let lookup = TranscriptTurn.lookup(in: [user, assistant])

        XCTAssertEqual(lookup[user.id]?.id, user.id)
        XCTAssertEqual(lookup[assistant.id]?.id, user.id)
        XCTAssertEqual(lookup[user.id]?.userMessage?.id, user.id)
        XCTAssertEqual(lookup[user.id]?.assistantMessage?.id, assistant.id)
    }

    /// 压缩状态行不能切断真实轮次，也不能获得放大查看入口。
    func testLookupSkipsCompactionStatus() {
        let user = ChatMessage(role: .user, text: "问题")
        let status = ChatMessage(role: .assistant, text: "", compactionEvent: .started)
        let assistant = ChatMessage(role: .assistant, text: "回答")

        let lookup = TranscriptTurn.lookup(in: [user, status, assistant])

        XCTAssertNil(lookup[status.id])
        XCTAssertEqual(lookup[user.id]?.assistantMessage?.id, assistant.id)
        XCTAssertEqual(lookup[assistant.id]?.userMessage?.id, user.id)
    }

    /// 系统产生的孤立助手消息仍可单独查看，但不得错误绑定上一轮用户输入。
    func testLookupKeepsOrphanAssistantIndependent() {
        let firstUser = ChatMessage(role: .user, text: "问题")
        let firstAssistant = ChatMessage(role: .assistant, text: "回答")
        let systemAssistant = ChatMessage(role: .assistant, text: "系统提示")

        let lookup = TranscriptTurn.lookup(in: [firstUser, firstAssistant, systemAssistant])

        XCTAssertNil(lookup[systemAssistant.id]?.userMessage)
        XCTAssertEqual(lookup[systemAssistant.id]?.assistantMessage?.id, systemAssistant.id)
    }

    /// 尚未收到模型输出的用户消息也必须保留单轮入口，窗口随后可绑定同一消息引用。
    func testLookupKeepsPendingUserTurn() {
        let user = ChatMessage(role: .user, text: "等待回答")

        let lookup = TranscriptTurn.lookup(in: [user])

        XCTAssertEqual(lookup[user.id]?.userMessage?.id, user.id)
        XCTAssertNil(lookup[user.id]?.assistantMessage)
    }
}
