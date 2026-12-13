import XCTest
@testable import Waisland

/// 多会话并行骨架的行为测试（docs/multi-session-plan.md P1）：
/// 切换不打断在飞 turn、后台流写进自己的 transcript、未读标记、并发上限与空闲回收。
@MainActor
final class MultiSessionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // 静音测试环境：不播音效、不发系统通知。（xctest 进程有独立 defaults 域，
        // 不污染 app 设置；通知另有 safeCenter 兜底，双保险。）
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        // makeSession 会建 AppServerBridge(.devDefault())：跳过钥匙串，
        // 避免未签名测试进程触发系统授权框卡死（Secrets.swift 已知坑）。
        KeychainStore.bypass = true
        // 上限/空闲阈值均走 defaults(可调);清掉残值让测试恒用兜底默认(3 个 / 15 分钟)。
        UserDefaults.standard.removeObject(forKey: SettingsKeys.maxParallelSessions)
        UserDefaults.standard.removeObject(forKey: SettingsKeys.idleSuspendMinutes)
        clearReadMarks()
    }

    override func tearDown() {
        clearReadMarks()
        UserDefaults.standard.removeObject(forKey: SettingsKeys.sessionStripEnabled)
        // 模型姿态测试会写模板键；清掉免得污染同进程里的其它用例。
        for key in [SettingsKeys.model, SettingsKeys.effort, SettingsKeys.wireApi, SettingsKeys.baseURL] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    private func clearReadMarks() {
        UserDefaults.standard.removeObject(forKey: "sessionReadMarks")
        UserDefaults.standard.removeObject(forKey: "sessionReadMarksBaseline")
    }

    /// 慢速流桥：每个 token 间隔 sleep，给「切走时仍在飞」制造时间窗口。
    private struct SlowStreamBridge: AgentBridge {
        let tokens: [String]
        let intervalNanos: UInt64
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            AsyncStream { continuation in
                let task = Task {
                    for t in tokens {
                        if Task.isCancelled { break }
                        try? await Task.sleep(nanoseconds: intervalNanos)
                        continuation.yield(.token(t))
                    }
                    continuation.yield(.done)
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    /// 核心不变式：新建会话切走后，旧会话的在飞 turn 照跑、流写进旧会话的 transcript，
    /// 完成后转未读；切回时消息完整、未读清零；前台新会话全程不受影响。
    func testSwitchToNewConversationDoesNotInterruptInFlightTurn() async throws {
        let vm = IslandViewModel()
        vm.agent = SlowStreamBridge(tokens: ["你", "好", "世", "界"], intervalNanos: 30_000_000)
        let first = vm.activeChat
        vm.input = "问个问题"
        vm.submit()
        XCTAssertTrue(first.isBusy)

        vm.newConversation()                        // 切到新会话，旧会话转入后台
        XCTAssertFalse(vm.activeChat === first, "新建应切到新会话")
        XCTAssertTrue(first.isBusy, "旧会话的在飞 turn 不得被打断")
        XCTAssertEqual(vm.chatSessions.count, 2)
        XCTAssertTrue(vm.messages.isEmpty, "新会话应是空白 transcript")

        for _ in 0..<300 where first.isBusy {       // 等旧会话自然跑完（约 120ms + 冲刷）
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(first.isBusy)
        XCTAssertEqual(first.messages.count, 2)     // 用户气泡 + 助手回复
        XCTAssertEqual(first.messages.last?.text, "你好世界", "后台流必须完整写进旧会话")
        XCTAssertTrue(first.unread, "后台完成应标未读")
        XCTAssertTrue(vm.messages.isEmpty, "后台完成不得串写前台会话")

        vm.switchTo(first)
        XCTAssertFalse(first.unread, "切回即已读")
        XCTAssertEqual(vm.messages.count, 2, "切回后 transcript 完整")
    }

    /// 上限只数活跃侧聊(主会话不占额度):满员再新建时,最久未动的空闲侧聊转休眠——chip 留在条上,
    /// 会话总数照涨、活跃侧聊数封顶;侧聊全忙时新建被拒绝。主会话永远不会被回收。
    func testSessionCapEvictsIdleAndRefusesWhenAllBusy() {
        let vm = IslandViewModel()
        let main = vm.activeChat
        XCTAssertEqual(main.role, .main)
        // 填满到上限:每次先给当前会话落一条消息(空白侧聊会被 newConversation 原地复用)。
        while vm.center.liveSideSessions.count < SessionCenter.maxParallelSessions {
            vm.messages = [ChatMessage(role: .user, text: "占位")]
            vm.newConversation()
        }
        let sides = vm.center.liveSideSessions
        XCTAssertEqual(sides.count, SessionCenter.maxParallelSessions)

        // 全空闲:再新建 → 最久未动的空闲侧聊转休眠,活跃侧聊数不涨,休眠的 chip 不丢。
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        XCTAssertEqual(vm.center.liveSideSessions.count, SessionCenter.maxParallelSessions)
        XCTAssertTrue(sides[0].isDormant, "最久未动的空闲侧聊应转休眠")
        XCTAssertTrue(vm.chatSessions.contains { $0 === sides[0] }, "休眠的侧聊 chip 留在会话条上")
        XCTAssertTrue(vm.chatSessions.contains { $0 === main } && !main.isDormant, "主会话永不回收")

        // 侧聊全忙:新建被拒绝(会话数与前台都不变,前台落一条上限提示)。
        for chat in vm.center.liveSideSessions { chat.isBusy = true }
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        let activeBefore = vm.activeChat
        let countBefore = vm.chatSessions.count
        vm.newConversation()
        XCTAssertEqual(vm.chatSessions.count, countBefore)
        XCTAssertTrue(vm.activeChat === activeBefore, "全忙时不得切换/替换会话")
        XCTAssertTrue(vm.messages.last?.text.contains("上限") == true, "应提示已达上限")
    }

    /// 关闭前台侧聊:回到主会话;主会话不可关闭(关它是空操作)。
    func testCloseSessionFallsBackToRemaining() {
        let vm = IslandViewModel()
        let main = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let side = vm.activeChat
        XCTAssertEqual(side.role, .side)
        XCTAssertEqual(vm.chatSessions.count, 2)

        vm.center.closeSession(side)                       // 关前台侧聊 → 回到主会话
        XCTAssertTrue(vm.activeChat === main)
        XCTAssertEqual(vm.chatSessions.count, 1)

        vm.center.closeSession(main)                       // 主会话不可关闭
        XCTAssertEqual(vm.chatSessions.count, 1)
        XCTAssertTrue(vm.activeChat === main)
        XCTAssertEqual(vm.messages.count, 1, "主会话 transcript 原样保留")
    }

    /// 未读水位：baseline 之前的历史一律已读；新活动未读；markViewed 后转已读。
    func testReadMarksWatermark() {
        let past = Date(timeIntervalSinceNow: -100)
        let future = Date(timeIntervalSinceNow: 100)
        XCTAssertFalse(SessionReadMarks.isUnread(id: "t1", lastActivity: past),
                       "首次启用前的存量会话应视为已读（baseline）")
        XCTAssertTrue(SessionReadMarks.isUnread(id: "t1", lastActivity: future),
                      "baseline 之后的新活动应未读")
        SessionReadMarks.markViewed("t1", at: Date(timeIntervalSinceNow: 200))
        XCTAssertFalse(SessionReadMarks.isUnread(id: "t1", lastActivity: future),
                       "查看后水位前移，转为已读")
        XCTAssertTrue(SessionReadMarks.isUnread(id: "t2", lastActivity: future),
                      "别的会话不受影响")
    }

    /// 空闲休眠:后台侧聊闲置超时 → 子进程终止、转休眠,**chip 留在会话条上**、transcript 原样保留、
    /// 线程 id 记在会话对象上(点 chip 即 resume)。豁免:有未发草稿的不动(草稿只在内存);主会话永不回收。
    func testIdleBackgroundSessionIsReaped() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-reap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("server.sh")
        try TestAppServer.write(at: server)

        let vm = IslandViewModel()
        let main = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let side = vm.activeChat
        vm.agent = AppServerBridge(config: TestAppServer.config(binaryURL: server, root: root))
        vm.input = "第一轮"
        vm.submit()
        for _ in 0..<500 where side.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(side.isBusy)
        let tid = side.threadID
        XCTAssertNotNil(tid, "跑过一轮后应有线程 id(休眠后据此 resume)")

        vm.switchTo(main)                          // 侧聊转入后台(空闲)
        UserDefaults.standard.set(true, forKey: SettingsKeys.sessionStripEnabled)
        XCTAssertTrue(vm.showsSessionStrip, "两个会话 → 会话条在")

        side.wrappedUserTurns = vm.center.userTurnCount(side)   // 只测休眠;休眠前的收尾整理见 SidechatMemoryTests
        side.draftInput = "还没发出去的草稿"
        vm.center.reapIdleSessions(olderThan: 0)          // 注入 0 超时,立即到点
        XCTAssertFalse(side.isDormant, "有未发草稿的侧聊不休眠")

        side.draftInput = ""
        vm.center.reapIdleSessions(olderThan: 0)
        XCTAssertTrue(side.isDormant, "空闲到点 → 侧聊转休眠")
        XCTAssertEqual(side.dormantThreadID, tid, "线程 id 留在会话对象上,点 chip 即 resume")
        XCTAssertTrue(vm.chatSessions.contains { $0 === side }, "休眠的 chip 留在会话条上")
        XCTAssertTrue(vm.showsSessionStrip, "会话条仍在")
        XCTAssertFalse(side.messages.isEmpty, "休眠不丢 transcript")
        XCTAssertFalse(main.isDormant, "主会话永不回收")
        vm.center.shutdownAllSessions()
    }

    /// 从没用过的空会话被切走即静默关闭——否则「新会话」chip 在会话条上堆积
    /// （`/resume` 历史会话时留下的空壳就是这么来的）。
    func testUnusedSessionClosesWhenSwitchingAway() {
        let vm = IslandViewModel()
        let used = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let blank = vm.activeChat
        XCTAssertEqual(vm.chatSessions.count, 2)

        vm.switchTo(used)
        XCTAssertFalse(vm.chatSessions.contains { $0 === blank }, "没用过的空会话切走即关")
        XCTAssertEqual(vm.chatSessions.count, 1)
        XCTAssertTrue(vm.activeChat === used)
    }

    /// 豁免：空会话里有未发草稿时不关（草稿只在内存，关掉就找不回来）。
    func testUnusedSessionWithDraftSurvivesSwitch() {
        let vm = IslandViewModel()
        let used = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let blank = vm.activeChat
        vm.input = "还没发出去的草稿"

        vm.switchTo(used)
        XCTAssertTrue(vm.chatSessions.contains { $0 === blank }, "有草稿的空会话必须留着")
        vm.switchTo(blank)
        XCTAssertEqual(vm.input, "还没发出去的草稿")
    }

    /// 模型姿态（模型 / 强度 / 协议）是会话作用域：在侧聊切换不串到主会话、也不改设置页模板，
    /// 三个下拉的显示跟着前台会话走；新侧聊照主会话起步。
    func testModelPostureIsPerSession() async throws {
        UserDefaults.standard.set("gpt-5.5", forKey: SettingsKeys.model)
        UserDefaults.standard.set("medium", forKey: SettingsKeys.effort)
        UserDefaults.standard.set("responses", forKey: SettingsKeys.wireApi)

        let vm = IslandViewModel()
        let first = vm.activeChat
        XCTAssertEqual(first.posture.model, "gpt-5.5", "新会话从设置页模板起步")
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let second = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]

        vm.selectModel("claude-opus-4-8")
        XCTAssertEqual(second.posture.model, "claude-opus-4-8")
        XCTAssertEqual(second.posture.wireApi, "anthropic", "协议随模型自动选")
        XCTAssertEqual(second.posture.effort, "medium", "所有模型同一套档位,换模型保留本会话选的档")
        XCTAssertEqual(first.posture.model, "gpt-5.5", "别的会话不受影响")
        XCTAssertEqual(first.posture.wireApi, "responses")
        XCTAssertEqual(first.posture.effort, "medium")

        for _ in 0..<100 where second.isReconfiguring { try await Task.sleep(nanoseconds: 5_000_000) }
        vm.selectEffort("low")
        XCTAssertEqual(second.posture.effort, "low")
        XCTAssertEqual(first.posture.effort, "medium", "强度同样不串会话")

        vm.switchTo(first)
        XCTAssertEqual(vm.posture.model, "gpt-5.5", "下拉显示跟着前台会话走")
        XCTAssertEqual(vm.posture.effort, "medium")

        XCTAssertEqual(UserDefaults.standard.string(forKey: SettingsKeys.model), "gpt-5.5", "侧聊切模型不改设置页模板")

        vm.newConversation()
        XCTAssertEqual(vm.posture.model, "gpt-5.5", "新侧聊照主会话起步")
        XCTAssertEqual(vm.posture.effort, "medium")
        vm.center.shutdownAllSessions()
    }

    /// 权限档同样是会话作用域：侧聊改档不串到主会话、也不改设置里的模板；新侧聊照主会话起步。
    func testPermissionIsPerSession() {
        UserDefaults.standard.set(PermissionMode.auto.rawValue, forKey: SettingsKeys.permission)
        let vm = IslandViewModel()
        let main = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.newConversation()
        let side = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]

        vm.setPermission(.ask)
        XCTAssertEqual(side.permissionMode, .ask)
        XCTAssertEqual(main.permissionMode, .auto, "别的会话不受影响")
        XCTAssertEqual(UserDefaults.standard.string(forKey: SettingsKeys.permission), "auto", "侧聊改档不改模板")

        vm.newConversation()
        XCTAssertEqual(vm.permissionMode, .auto, "新侧聊照主会话起步")
        vm.center.shutdownAllSessions()
    }

    /// composer 草稿随会话切换保存/恢复。
    func testDraftSwapsWithSessionSwitch() {
        let vm = IslandViewModel()
        let first = vm.activeChat
        vm.messages = [ChatMessage(role: .user, text: "占位")]
        vm.input = "旧会话的草稿"
        vm.newConversation()                        // 新建清空输入
        XCTAssertEqual(vm.input, "")
        vm.input = "新会话的草稿"
        vm.switchTo(first)
        XCTAssertEqual(vm.input, "旧会话的草稿")
        vm.switchTo(vm.chatSessions.first(where: { $0 !== first })!)
        XCTAssertEqual(vm.input, "新会话的草稿")
    }
}
