import XCTest
@testable import Waisland

/// 侧聊会话记忆与对话间隙收尾整理的回归。
@MainActor
final class SidechatMemoryTests: XCTestCase {

    /// 会话自己的桩;整理交给它给出的分身。分身回一句话就结束,或中途报错。
    private final class StubBridge: AgentBridge, @unchecked Sendable {
        var fails = false
        var ownTurns = 0
        func steer(inputItems: [AgentInputItem]) async throws {}
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            ownTurns += 1
            return AsyncStream { $0.finish() }
        }
        func wrapupFork(of thread: String, title: String) -> AgentBridge? { Fork(fails: fails) }

        struct Fork: AgentBridge {
            let fails: Bool
            func steer(inputItems: [AgentInputItem]) async throws {}
            func reply(to message: String) -> AsyncStream<AgentEvent> {
                AsyncStream { c in
                    c.yield(.turnStarted(threadID: "fork", turnID: "1"))
                    if fails { c.yield(.error("网关挂了")) } else { c.yield(.token("不再需要回复。")) }
                    c.yield(.done)
                    c.finish()
                }
            }
        }
    }

    private var root: URL!
    private var savedRoot: URL!

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
        savedRoot = SidechatMemoryStore.root
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sidechats-\(UUID().uuidString)")
        SidechatMemoryStore.root = root
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        SidechatMemoryStore.root = savedRoot
        super.tearDown()
    }

    private func sideChat(thread: String, in vm: IslandViewModel) -> ChatSession {
        let chat = ChatSession(agent: StubBridge(), permissionMode: .auto)
        chat.customTitle = "简历润色"
        chat.dormantThreadID = thread          // 桩没有真线程:借这个字段给会话一个线程 id
        chat.messages = [ChatMessage(role: .user, text: "帮我改简历"),
                         ChatMessage(role: .assistant, text: "改好了", feedbackIntent: "帮我改简历")]
        chat.lastActivityAt = Date(timeIntervalSinceNow: -3600)
        vm.chatSessions.append(chat)
        return chat
    }

    private func waitUntil(_ cond: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<150 where !cond() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(cond(), "等待超时", file: file, line: line)
    }

    /// 整理在后台分身里跑:侧聊自己不起轮、不忙、不多消息;同一拍里照常休眠;水位落盘。
    func testIdleSidechatIsWrappedUpInAFork() async {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-wrap", in: vm)
        XCTAssertTrue(vm.center.needsSidechatWrapup(side))
        vm.center.reapIdleSessions(olderThan: 0)
        XCTAssertFalse(side.isBusy)
        XCTAssertTrue(side.isDormant, "休眠不等整理")
        await waitUntil { SidechatMemoryStore.load(thread: "t-wrap")?.wrappedTurns == 1 }
        XCTAssertFalse(vm.center.needsSidechatWrapup(side))
        XCTAssertEqual(side.messages.count, 2)
        XCTAssertEqual((side.agent as? StubBridge)?.ownTurns, 0)
    }

    /// 空闲不满 5 分钟的侧聊不整理(不借用休眠超时去提前触发)。
    func testWrapupWaitsFiveMinutesWhenHibernationIsOff() {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-fresh", in: vm)
        side.lastActivityAt = Date(timeIntervalSinceNow: -120)
        vm.center.reapIdleSessions(olderThan: 0, hibernate: false)
        XCTAssertNil(vm.center.runningWrapup)
        XCTAssertTrue(vm.center.needsSidechatWrapup(side))
    }

    /// 没跑成不算整理过:水位不动,隔一段时间再试。
    func testFailedWrapupIsRetriedLater() async {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-fail", in: vm)
        (side.agent as? StubBridge)?.fails = true
        vm.center.reapIdleSessions(olderThan: 0, hibernate: false)
        await waitUntil { vm.center.runningWrapup == nil }
        XCTAssertTrue(vm.center.needsSidechatWrapup(side))
        XCTAssertNil(SidechatMemoryStore.load(thread: "t-fail"))
        vm.center.reapIdleSessions(olderThan: 0, hibernate: false)
        XCTAssertNil(vm.center.runningWrapup, "刚失败过,先不重试")
        side.wrapupRetryAt = Date(timeIntervalSinceNow: -1)
        vm.center.reapIdleSessions(olderThan: 0, hibernate: false)
        XCTAssertNotNil(vm.center.runningWrapup)
        await waitUntil { vm.center.runningWrapup == nil }
    }

    /// 分身起进程的工夫用户又起了一轮:fork 截在半轮上,这次作废,不算失败也不推水位。
    func testForkTakenMidTurnIsDropped() async {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-mid", in: vm)
        vm.center.reapIdleSessions(olderThan: 0, hibernate: false)
        side.messages.append(ChatMessage(role: .user, text: "再改一版"))
        await waitUntil { vm.center.runningWrapup == nil }
        XCTAssertTrue(vm.center.needsSidechatWrapup(side))
        XCTAssertNil(side.wrapupRetryAt)
        XCTAssertNil(SidechatMemoryStore.load(thread: "t-mid"))
    }

    /// 关掉一条还没整理的侧聊:会话马上撤下,后台照样整理完。
    func testClosingStillWrapsUp() async {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-close", in: vm)
        vm.center.closeSession(side)
        XCTAssertFalse(vm.chatSessions.contains { $0 === side })
        await waitUntil { SidechatMemoryStore.load(thread: "t-close")?.wrappedTurns == 1 }
    }

    /// 导入旧侧聊不回头整理:没有会话记忆就当作已整理到当前轮。
    func testAdoptedSidechatStartsWrapped() {
        let vm = IslandViewModel()
        let side = sideChat(thread: "t-old", in: vm)
        vm.center.adoptWrapupMark(side, thread: "t-old")
        XCTAssertFalse(vm.center.needsSidechatWrapup(side))
    }
}
