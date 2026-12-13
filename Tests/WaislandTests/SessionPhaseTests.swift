import XCTest
@testable import Waisland

/// 会话生命周期:阶段归约的优先级,以及一轮的开与收(完成、中止共用同一个收轮转移)。
@MainActor
final class SessionPhaseTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    /// 开着流不结束的桥:用来停在「一轮正在跑」。
    private struct HangingBridge: AgentBridge {
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            AsyncStream { _ in }
        }
    }

    private func makeChat() -> ChatSession {
        ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
    }

    /// 字段同时成立时取靠前的阶段;状态点、工单状态、侧聊状态对同一个阶段给出同一个答案。
    func testPhasePrecedenceAndItsProjections() {
        let chat = makeChat()
        XCTAssertEqual(chat.phase, .idle)
        chat.isDormant = true
        XCTAssertEqual(chat.phase, .dormant)
        XCTAssertTrue(chat.isIdle, "休眠也算空闲:可以直接起新一轮")
        chat.isBusy = true
        XCTAssertEqual(chat.phase, .running, "进程在跑就不是休眠")
        XCTAssertEqual(chat.dotState, .running)
        XCTAssertEqual(SessionCenter.sidechatState(chat), "回答中")
        chat.isReconfiguring = true
        XCTAssertEqual(chat.phase, .reconfiguring)
        XCTAssertEqual(chat.dotState, .running)
        XCTAssertEqual(SessionCenter.sidechatState(chat), "空闲")
        chat.pendingApproval = ApprovalRequest(command: "rm x", cwd: nil) { _ in }
        XCTAssertEqual(chat.phase, .awaitingUser)
        XCTAssertEqual(chat.dotState, .waiting)
        XCTAssertEqual(SessionCenter.sidechatState(chat), "等用户确认")
        XCTAssertFalse(chat.isIdle)
    }

    /// 未读只在歇着的阶段显示,不盖过在跑与等用户。
    func testUnreadOnlyShowsWhileResting() {
        let chat = makeChat()
        chat.unread = true
        XCTAssertEqual(chat.dotState, .unreadDone)
        chat.isBusy = true
        XCTAssertEqual(chat.dotState, .running)
    }

    /// 收轮一次性交还本轮登记的通知轮标记与回调,第二次拿到空值。
    func testEndTurnHandsTheTurnHooksBackOnce() {
        let chat = makeChat()
        var calls = 0
        let generation = chat.beginTurn(notice: true) { _, _ in calls += 1 }
        XCTAssertEqual(chat.phase, .running)
        XCTAssertTrue(chat.noticeTurn)

        let ended = chat.endTurn()
        ended.completion?(ChatSession.TurnText(), nil)
        XCTAssertTrue(ended.wasNotice)
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertFalse(chat.noticeTurn)

        let again = chat.endTurn()
        XCTAssertFalse(again.wasNotice)
        XCTAssertNil(again.completion)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(chat.beginTurn(), generation &+ 1)
    }

    /// 被停掉的通知轮在停下那一刻收尾:回调当场执行一次,下一轮是普通轮。
    func testStoppedQuietTurnSettlesItsHooksImmediately() {
        let vm = IslandViewModel()
        let chat = vm.activeChat
        chat.agent = HangingBridge()
        var replies: [String] = []
        vm.center.runAgentTurn(on: chat, userBubble: "定时任务", agentInput: [.text("job")],
                               islandNotice: true) { text, _ in replies.append(text.body) }
        XCTAssertTrue(chat.noticeTurn)
        XCTAssertEqual(chat.phase, .running)

        vm.center.cancel(chat)
        XCTAssertEqual(replies, [""])
        XCTAssertEqual(chat.phase, .idle)

        vm.center.runAgentTurn(on: chat, userBubble: "你好", agentInput: [.text("你好")])
        XCTAssertFalse(chat.noticeTurn, "停掉的通知轮不把标记带进用户的下一轮")
        vm.center.cancel(chat)
        XCTAssertEqual(replies, [""], "回调只属于登记它的那一轮")
    }

    /// 停止只回绝属于这一轮的卡;别的会话寄放的卡不代答,补到槽里继续等。
    func testStopDismissesOwnCardsAndKeepsHostedOnes() {
        let vm = IslandViewModel()
        let chat = vm.activeChat
        chat.agent = HangingBridge()
        vm.center.runAgentTurn(on: chat, userBubble: "跑", agentInput: [.text("跑")])
        var ownAnswer: Bool?
        var hostedAnswer: Bool?
        XCTAssertTrue(chat.present(ApprovalRequest(command: "rm a", cwd: nil) { ownAnswer = $0 }))
        let hosted = ApprovalRequest(command: "rm b", cwd: nil, owner: .session(UUID())) { hostedAnswer = $0 }
        XCTAssertFalse(chat.present(hosted), "槽里已有卡时排队")

        vm.center.cancel(chat)
        XCTAssertEqual(ownAnswer, false)
        XCTAssertNil(hostedAnswer)
        XCTAssertEqual(chat.pendingApproval?.id, hosted.id)
        XCTAssertTrue(chat.queuedApprovals.isEmpty)
    }

    /// 被停止留下的排队消息不自动发,用户再起一轮后恢复照常排空。
    func testQueueParkedByStopWaitsForTheUser() {
        let vm = IslandViewModel()
        let chat = vm.activeChat
        chat.agent = HangingBridge()
        vm.center.runAgentTurn(on: chat, userBubble: "跑", agentInput: [.text("跑")])
        chat.queuedInputs.append(QueuedInput(text: "等会儿再说", attachments: []))

        vm.center.cancel(chat)
        XCTAssertTrue(chat.queueParked)
        XCTAssertFalse(vm.center.dispatchQueuedInput(chat))
        XCTAssertFalse(chat.canHibernate, "排队条只在内存里,有它在就不休眠")

        vm.center.runAgentTurn(on: chat, userBubble: "继续", agentInput: [.text("继续")])
        XCTAssertFalse(chat.queueParked)
        vm.center.cancel(chat)
    }

    /// 休眠的会话起新一轮时先接回来,不出现「标着休眠却在跑」。
    func testStartingATurnWakesADormantSession() {
        let vm = IslandViewModel()
        let chat = makeChat()
        chat.agent = HangingBridge()
        vm.chatSessions.append(chat)
        chat.isDormant = true

        vm.center.runAgentTurn(on: chat, userBubble: "继续", agentInput: [.text("继续")])
        XCTAssertFalse(chat.isDormant)
        XCTAssertEqual(chat.phase, .running)
        vm.center.cancel(chat)
    }
}
