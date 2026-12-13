import XCTest
@testable import Waisland

/// 工单与 bot:登记表读写、阶段判定、重启恢复名单、旧登记表迁移、ticket_read 条目与汇报文案。
@MainActor
final class TicketTests: XCTestCase {

    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tickets-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func ticket(_ id: String = "t-abc123", title: String = "查代理", directory: String = "/tmp",
                        thread: String? = "th-1", woken: TimeInterval = 0) -> Ticket {
        var t = Ticket(id: id, title: title, task: "看 xray 日志", directory: directory, model: nil, effort: nil,
                       permission: PermissionMode.auto.rawValue, createdAt: epoch)
        t.thread = thread
        t.lastWokenAt = epoch.addingTimeInterval(woken)
        return t
    }

    private func report(_ state: ReportState, at offset: TimeInterval = 10, _ summary: String = "摘要") -> TicketReport {
        TicketReport(state: state, summary: summary, at: epoch.addingTimeInterval(offset))
    }

    func testStageSaysWhoTheTicketWaitsFor() {
        var t = ticket()
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: false, hasCard: false), .queued, "还没开始过一轮")
        t.lastTurnStartedAt = epoch
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: true, hasCard: false), .working)
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: true, hasCard: true), .needsAnswer)
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: false, hasCard: false), .idle)

        t.inputs = ["再查一下 443"]
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: false, hasCard: false), .queued)
        t.inputs = []

        t.reports = [report(.progress, at: 5), report(.blocked, at: 10), report(.progress, at: 12)]
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: false, hasCard: false), .needsBlocked, "进展不盖掉受阻")
        t.lastInputAt = epoch.addingTimeInterval(20)
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: true, hasCard: false), .working, "有新输入送达就离开 needs_you")

        t.reports.append(report(.failed, at: 30))
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: false, hasCard: false), .needsFailed)
        t.ended = TicketEnd(at: epoch, by: .main, outcome: .stopped)
        XCTAssertEqual(BotCluster.stage(of: t, turnRunning: true, hasCard: true), .ended)
        XCTAssertTrue(TicketStage.needsFailed.needsYou)
        XCTAssertTrue(TicketStage.needsAnswer.isTurnActive)
    }

    func testRegistryRoundTripsAndStageFollowsTheBotSession() {
        let dir = tempDir()
        let cluster = BotCluster(directory: dir)
        let chat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
        var t = ticket()
        t.lastTurnStartedAt = epoch
        t.lastTurnEndedAt = epoch.addingTimeInterval(5)
        cluster.insert(t, chat: chat)
        cluster.update("t-abc123") { $0.cursor = 4; $0.inputs = ["排队的一句"]; $0.reports = [self.report(.waiting)] }
        XCTAssertEqual(cluster.stage("t-abc123"), .queued)
        chat.isBusy = true
        XCTAssertEqual(cluster.stage("t-abc123"), .working)
        chat.pendingApproval = ApprovalRequest(command: "rm x", cwd: nil) { _ in }
        XCTAssertEqual(cluster.stage("t-abc123"), .needsAnswer)
        XCTAssertTrue(cluster.isTurnActive("t-abc123"))

        let reloaded = BotCluster(directory: dir)
        XCTAssertEqual(reloaded.ticket("t-abc123")?.cursor, 4)
        XCTAssertEqual(reloaded.ticket("t-abc123")?.inputs, ["排队的一句"], "没投递的输入跨重启保留")
        XCTAssertEqual(reloaded.ticket("t-abc123")?.conclusion?.state, .waiting)
        XCTAssertEqual(reloaded.threadIDs, ["th-1"])
        XCTAssertEqual(reloaded.stage("t-nope"), .ended)
        XCTAssertTrue(reloaded.takeInterrupted().isEmpty)
    }

    func testInterruptedTurnsAreQueuedForRecoveryUnlessAlreadyReportedDone() {
        let dir = tempDir()
        let cluster = BotCluster(directory: dir)
        let chat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
        var cut = ticket("t-cut")
        cut.lastTurnStartedAt = epoch.addingTimeInterval(100)
        cut.lastTurnEndedAt = epoch.addingTimeInterval(50)
        var done = ticket("t-done")
        done.lastTurnStartedAt = epoch.addingTimeInterval(100)
        done.reports = [report(.ready, at: 120)]
        var stopped = ticket("t-stopped")
        stopped.lastTurnStartedAt = epoch.addingTimeInterval(100)
        stopped.ended = TicketEnd(at: epoch.addingTimeInterval(110), by: .person, outcome: .stopped)
        for t in [cut, done, stopped] { cluster.insert(t, chat: chat) }

        let reloaded = BotCluster(directory: dir)
        XCTAssertEqual(reloaded.ticket("t-cut")?.outcome, .aborted)
        XCTAssertEqual(reloaded.ticket("t-done")?.ended, TicketEnd(at: epoch.addingTimeInterval(120), by: .bot,
                                                                   outcome: .completed), "打断前已汇报做完的就此结束")
        XCTAssertEqual(reloaded.takeInterrupted().map(\.id), ["t-cut"])
        XCTAssertTrue(reloaded.takeInterrupted().isEmpty, "恢复名单只用一次")
    }

    func testLegacyRegistryBecomesTickets() throws {
        let home = tempDir()
        let legacyDir = home.appendingPathComponent("workers")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacy = """
            [{"handle":"ww-1","title":"查代理","task":"看日志","cwd":"/tmp","permission":"auto","thread":"th-9",
              "createdAt":"2026-11-01T08:00:00Z","lastWokenAt":"2026-11-01T08:00:00Z",
              "lastTurnStartedAt":"2026-11-01T08:00:00Z","lastTurnEndedAt":"2026-11-01T08:05:00Z",
              "lastOutcome":"completed","lastConclusion":"链路正常。","cursor":3,"closed":true}]
            """
        try legacy.write(to: legacyDir.appendingPathComponent("workers.json"), atomically: true, encoding: .utf8)

        let cluster = BotCluster(directory: home.appendingPathComponent("tickets"), migratingLegacy: true)
        let t = try XCTUnwrap(cluster.ticket("ww-1"))
        XCTAssertEqual(t.directory, "/tmp")
        XCTAssertEqual(t.thread, "th-9")
        XCTAssertEqual(t.conclusion?.summary, "链路正常。")
        XCTAssertEqual(t.ended?.outcome, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("workers.json").path))
        XCTAssertEqual(BotCluster(directory: home.appendingPathComponent("tickets")).ticket("ww-1")?.cursor, 3)
    }

    func testEntriesListMessagesRepliesAndToolsInOrder() {
        var reply = ChatMessage(role: .assistant, text: "日志里没有报错。", feedbackIntent: "看 xray 日志")
        reply.steps = [
            AgentStep(id: "s1", title: "运行 tail…", detail: "tail -n 50 /var/log/xray", state: .done, failureNote: nil),
            AgentStep(id: "s2", title: "思考", detail: nil, state: .done, failureNote: nil, isThinking: true),
            AgentStep(id: "s3", title: "运行 grep…", detail: "grep error", state: .failed, failureNote: "退出码 1"),
        ]
        let messages = [ChatMessage(role: .user, text: "看 xray 日志"), reply]
        let entries = SessionCenter.ticketEntries(messages)
        XCTAssertEqual(entries.map(\.role), ["user", "tool", "tool", "assistant"])
        XCTAssertEqual(entries.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(entries[2].text, "退出码 1")
        XCTAssertTrue(entries[2].isError)
        XCTAssertEqual(SessionCenter.botTurnTools(messages, from: 0).map(\.name), ["运行 tail…", "运行 grep…"])
        XCTAssertEqual(SessionCenter.botTurnTools(messages, from: 2), [])
    }

    func testReportNoticeCarriesStateSummaryAndDirectFollowUp() {
        let t = ticket()
        let tools = [TicketToolSummary(name: "运行 tail…", summary: "", isError: false)]
        let ready = SessionCenter.ticketReportNotice(
            t, report: report(.ready, "链路正常,端口没被封。"), outcome: .completed, started: epoch,
            ended: epoch.addingTimeInterval(42), tools: tools, userText: "顺便看下 443", filed: true)
        XCTAssertTrue(ready.hasPrefix("<ticket_report ticket=\"t-abc123\" state=\"ready\">\n"), ready)
        XCTAssertTrue(ready.contains("「查代理」这一轮做完了(用时 42 秒,调用工具 1 次)"), ready)
        XCTAssertTrue(ready.contains("用户直接在工单里说的:「顺便看下 443」"), ready)
        XCTAssertTrue(ready.contains("链路正常,端口没被封。"), ready)
        XCTAssertTrue(ready.contains("工单已结束"), ready)
        XCTAssertTrue(ready.hasSuffix("</ticket_report>"), ready)

        let unfiled = SessionCenter.ticketReportNotice(
            t, report: report(.waiting, ""), outcome: .completed, started: epoch, ended: epoch, tools: [],
            userText: nil, filed: false)
        XCTAssertTrue(unfiled.contains("bot 没有写汇报"), unfiled)
        XCTAssertTrue(unfiled.contains("这一轮没有文字摘要。"), unfiled)

        let aborted = SessionCenter.ticketReportNotice(
            t, report: nil, outcome: .aborted, started: epoch, ended: epoch, tools: [], userText: nil, filed: false)
        XCTAssertTrue(aborted.contains("state=\"aborted\""), aborted)
        XCTAssertTrue(aborted.contains("这一轮被中止了"), aborted)
    }

    // MARK: - 一件事一张工单

    func testOpenHandsTheSameTaskInTheSameFolderToTheExistingTicket() {
        let dir = "/tmp/proj"
        var ended = ticket("t-new", title: "移植 workbuddy2api ", directory: dir, woken: 60)
        ended.ended = TicketEnd(at: epoch, by: .bot, outcome: .completed)
        let tickets = [
            ticket("t-old", title: "移植 workbuddy2api", directory: dir, woken: 0),
            ended,
            ticket("t-other-dir", title: "移植 workbuddy2api", directory: "/tmp/elsewhere", woken: 120),
            ticket("t-no-thread", title: "移植 workbuddy2api", directory: dir, thread: nil, woken: 180),
            ticket("t-other-task", title: "核对别名", directory: dir, woken: 240),
        ]
        let claimed = SessionCenter.claimableTicket(tickets, title: "移植 WorkBuddy2api", directory: "/tmp/proj/",
                                                    isTurnActive: { _ in false })
        XCTAssertEqual(claimed?.id, "t-new", "同目录同标题、有线程可接的里取最近唤醒的,已结束的也算")

        let busy = SessionCenter.claimableTicket(tickets, title: "移植 workbuddy2api", directory: dir,
                                                 isTurnActive: { $0 == "t-new" })
        XCTAssertEqual(busy?.id, "t-old", "在跑的不交,免得新任务插进别人的一轮")
        XCTAssertNil(SessionCenter.claimableTicket(tickets, title: "  ", directory: dir, isTurnActive: { _ in false }))
        XCTAssertNil(SessionCenter.claimableTicket(tickets, title: "部署新服务", directory: dir,
                                                   isTurnActive: { _ in false }), "标题不同就另开,不做模糊匹配")
    }

    func testEndedTicketResumesOnlyWithAThread() {
        XCTAssertNoThrow(try TicketTools.checkResume(ticket(), mode: "follow_up"))
        XCTAssertNoThrow(try TicketTools.checkResume(ticket(), mode: "steer"))
        XCTAssertThrowsError(try TicketTools.checkResume(ticket(thread: nil), mode: "follow_up")) {
            XCTAssertEqual(($0 as? TicketTools.Failure)?.code, "cannot_resume")
        }
        XCTAssertThrowsError(try TicketTools.checkResume(ticket(), mode: "progress")) {
            XCTAssertEqual(($0 as? TicketTools.Failure)?.code, "bad_args")
        }
    }

    func testBotReportEndsTheTicketAtTurnEndAndAMessageReopensIt() {
        let center = SessionCenter(botCluster: BotCluster(directory: tempDir()))
        let cluster = center.botCluster
        let chat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
        chat.ticketID = "t-abc123"
        cluster.insert(ticket(), chat: chat)

        center.botTurnWillStart(chat, userBubble: "看 xray 日志", islandNotice: false)
        XCTAssertNotNil(center.recordBotReport(chat, state: .progress, summary: "看了一半"))
        XCTAssertNotNil(center.recordBotReport(chat, state: .ready, summary: "链路正常。"))
        XCTAssertNil(cluster.ticket("t-abc123")?.ended, "汇报 ready 后要等这一轮收尾才结束")
        center.botTurnDidEnd(chat, reply: "做完了", outcome: .completed)
        XCTAssertEqual(cluster.ticket("t-abc123")?.ended?.outcome, .completed)
        XCTAssertEqual(cluster.ticket("t-abc123")?.ended?.by, .bot)
        XCTAssertEqual(cluster.ticket("t-abc123")?.reports.map(\.state), [.progress, .ready], "写过汇报就不再代记")
        XCTAssertEqual(cluster.stage("t-abc123"), .ended)

        center.botTurnWillStart(chat, userBubble: "顺便看下 443", islandNotice: false)
        XCTAssertNil(cluster.ticket("t-abc123")?.ended, "有人再说话,工单重新打开")
        center.botTurnDidEnd(chat, reply: "443 也通。", outcome: .completed)
        XCTAssertEqual(cluster.ticket("t-abc123")?.conclusion, cluster.ticket("t-abc123")?.reports.last)
        XCTAssertEqual(cluster.ticket("t-abc123")?.conclusion?.state, .waiting, "没写汇报的一轮代记成等后续")
        XCTAssertEqual(cluster.ticket("t-abc123")?.conclusion?.summary, "443 也通。")
        XCTAssertNil(cluster.ticket("t-abc123")?.ended)

        XCTAssertTrue(center.handBackFromBot(chat, request: "把周报也写了", reason: "不是这张工单的事"))
        XCTAssertFalse(center.handBackFromBot(chat, request: "把周报也写了", reason: "同一条"), "同一条只交还一次")
    }
}
