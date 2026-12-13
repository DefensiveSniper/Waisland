import Combine
import XCTest
@testable import Waisland

@MainActor
final class TranscriptStoreTests: XCTestCase {
    /// 原地修改最后一条流式消息必须发布新值，且 feedback intent 在正文变化后保持不变。
    func testUpdateMessagePublishesAndPreservesIntent() {
        let store = TranscriptStore()
        let reply = ChatMessage(role: .assistant, text: "", feedbackIntent: "问题")
        var publishedArrays = 0
        var publishedTexts: [String] = []
        let arrayCancellable = store.$messages.dropFirst().sink { _ in
            publishedArrays += 1
        }
        let textCancellable = reply.$text.dropFirst().sink { publishedTexts.append($0) }

        store.append(reply)
        store.beginStreamingReply(id: reply.id)
        XCTAssertTrue(store.updateMessage(id: reply.id) {
            $0.text += "回答"
            return true
        })

        XCTAssertEqual(store.messages.last?.text, "回答")
        XCTAssertEqual(store.messages.last?.feedbackIntent, "问题")
        XCTAssertEqual(store.streamingReplyID, reply.id)
        XCTAssertEqual(publishedArrays, 1)
        XCTAssertEqual(publishedTexts, ["回答"])
        withExtendedLifetime((arrayCancellable, textCancellable)) {}
    }

    /// turn 中插入系统消息后，流式对象仍由明确 reply ID 指向，不能被队尾角色覆盖。
    func testSystemMessageDoesNotReplaceStreamingReplyIdentity() {
        let store = TranscriptStore()
        let reply = ChatMessage(role: .assistant, text: "", feedbackIntent: "问题")
        store.append(reply)
        store.beginStreamingReply(id: reply.id)

        store.append(ChatMessage(role: .assistant, text: "系统提示"))

        XCTAssertEqual(store.streamingReplyID, reply.id)
        store.finishStreamingReply(id: UUID())
        XCTAssertEqual(store.streamingReplyID, reply.id)
        store.finishStreamingReply(id: reply.id)
        XCTAssertNil(store.streamingReplyID)
    }

    /// 自动压缩状态必须插在本轮助手回复前，并能在原记录上更新为终态。
    func testCompactionStatusInsertsBeforeReplyAndUpdatesInPlace() {
        let store = TranscriptStore()
        let user = ChatMessage(role: .user, text: "问题")
        let reply = ChatMessage(role: .assistant, text: "")
        let status = ChatMessage(role: .assistant, text: "", compactionEvent: .started)
        store.append(contentsOf: [user, reply])
        store.beginStreamingReply(id: reply.id)

        store.insert(status, before: reply.id)
        XCTAssertEqual(store.messages.map(\.id), [user.id, status.id, reply.id])
        XCTAssertEqual(store.streamingReplyID, reply.id)

        XCTAssertTrue(store.updateMessage(id: status.id) {
            $0.compactionEvent = .completed
            return true
        })
        XCTAssertEqual(store.messages[1].compactionEvent, .completed)
        XCTAssertEqual(store.messages.count, 3)
    }

    /// TranscriptStore 的变化不得向巨型 IslandViewModel 转发 objectWillChange，
    /// 否则输入区、工具栏和长会话仍会被绑回同一个更新域。
    func testTranscriptChangesDoNotInvalidateWholeViewModel() {
        let viewModel = IslandViewModel()
        var wholeViewModelUpdates = 0
        let cancellable = viewModel.objectWillChange.sink { wholeViewModelUpdates += 1 }

        viewModel.transcript.append(ChatMessage(role: .assistant, text: "结果"))

        XCTAssertEqual(wholeViewModelUpdates, 0)
        XCTAssertEqual(viewModel.messages.count, 1)
        withExtendedLifetime(cancellable) {}
    }
}
