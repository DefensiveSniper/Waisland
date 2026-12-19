import XCTest
@testable import Waisland

/// 定时任务的运行:同一条不重复开跑、哪些结果交给主会话、手动跑与计划跑隔离。
@MainActor
final class JobRunTests: XCTestCase {

    private let job = ScheduledJob(id: "check", title: "主动检查", schedule: .interval(everyMinutes: 240), prompt: "看日程")

    func testCreationCapturesCallingSessionAndExplicitChoiceCanBeCleared() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let oldProviders = UserDefaults.standard.data(forKey: ModelProviderStore.storeKey)
        let oldBypass = KeychainStore.bypass
        KeychainStore.bypass = true
        JobStore.fileURLOverride = root.appendingPathComponent("jobs.json")
        defer {
            JobStore.fileURLOverride = nil
            UserDefaults.standard.set(oldProviders, forKey: ModelProviderStore.storeKey)
            KeychainStore.bypass = oldBypass
            try? FileManager.default.removeItem(at: root)
        }
        let a = ModelProvider(name: "A", baseURL: "https://a.example/v1", wireApi: "responses",
                              models: ["first"], enabled: ["first"])
        let b = ModelProvider(name: "B", baseURL: "https://b.example/v1", wireApi: "auto",
                              models: ["second"], enabled: ["second"])
        ModelProviderStore.save([a, b])
        let center = SessionCenter(botCluster: BotCluster(directory: root.appendingPathComponent("bots")))
        let vm = IslandViewModel(center: center)
        let dispatcher = DesktopToolDispatcher()
        dispatcher.island = vm
        let main = center.mainChat
        main.posture = ModelPosture(model: "first", effort: "low", wireApi: "responses", providerID: a.id)
        main.agent = AppServerBridge(config: center.sessionConfig(for: main))
        let side = try XCTUnwrap(center.makeSession(for: nil, posture: ModelPosture(
            model: "second", effort: "high", wireApi: "anthropic", providerID: b.id)))
        for caller in [main, side] {
            let reply = await dispatcher.callTool("jobs_add", [:],
                                                  callerKey: caller.id.uuidString, expectedRole: caller.role)
            XCTAssertTrue(reply.ok, reply.message)
            XCTAssertFalse(reply.message.contains("apiKey"))
            let models = try JSONDecoder().decode([String: JobModel].self, from: Data(reply.message.utf8))
            var saved = job
            saved.id = caller.id.uuidString
            saved.createdModel = models["created"]
            XCTAssertNil(models["selected"])
            let change = await dispatcher.callTool("jobs_update", ["model": "first"],
                                                   callerKey: caller.id.uuidString, expectedRole: caller.role)
            saved.selectedModel = try JSONDecoder().decode([String: JobModel].self,
                                                           from: Data(change.message.utf8))["selected"]
            XCTAssertEqual(saved.selectedModel?.wireApi, caller.posture.wireApi)
            XCTAssertEqual(saved.createdModel?.posture, caller.posture)
            XCTAssertEqual(saved.createdModel?.baseURL, caller === main ? a.baseURL : b.baseURL)
            XCTAssertTrue(JobStore.upsert(saved))
        }
        XCTAssertTrue(JobStore.update(id: side.id.uuidString) { $0.selectedModel?.wireApi = "chat" })
        let originalMain = main.posture
        let original = side.posture
        side.posture = main.posture
        main.posture = ModelPosture(model: "changed", effort: "", wireApi: "chat")
        var fromMain = try XCTUnwrap(JobStore.load().first { $0.id == main.id.uuidString })
        fromMain.selectedModel = nil
        XCTAssertEqual(center.makeJobChat(fromMain)?.posture, originalMain)
        for trigger in [JobTrigger.manual, .scheduled] {
            var saved = try XCTUnwrap(JobStore.load().first { $0.id == side.id.uuidString })
            saved.markStarted(trigger, now: Date())
            let chat = try XCTUnwrap(center.makeJobChat(saved))
            XCTAssertEqual(chat.posture.model, "first")
            XCTAssertEqual(chat.posture.wireApi, "chat")
            XCTAssertEqual((chat.agent as? AppServerBridge)?.configSnapshot().wireApi, "chat")
            XCTAssertEqual((chat.agent as? AppServerBridge)?.configSnapshot().baseURL, a.baseURL)
            saved.selectedModel = nil
            let restored = try XCTUnwrap(center.makeJobChat(saved))
            XCTAssertEqual(restored.posture, original)
            let bridge = try XCTUnwrap(restored.agent as? AppServerBridge)
            let config = bridge.configSnapshot()
            let thread = bridge.threadParameters(config, mode: .auto)
            XCTAssertEqual(thread["model"] as? String, "second")
            let overrides = try XCTUnwrap(thread["config"] as? [String: Any])
            let prefix = "model_providers.\(AppServerBridge.threadProviderID)"
            XCTAssertEqual(overrides[prefix + ".base_url"] as? String, b.baseURL)
            XCTAssertEqual(overrides[prefix + ".wire_api"] as? String, "anthropic")
            let turn = bridge.turnParameters(threadID: "job", inputItems: [], cfg: config, signal: nil)
            XCTAssertEqual(turn.parameters["effort"] as? String, "high")
        }
        XCTAssertEqual(center.makeJobChat(job)?.posture, main.posture)
        ModelProviderStore.save([b])
        let missing = try XCTUnwrap(JobStore.load().first)
        XCTAssertFalse(center.runJob(missing, trigger: .scheduled))
        XCTAssertEqual(JobStore.load().first?.lastRun?.status, .failed)
        let retry = await dispatcher.callTool("jobs_run", ["id": missing.id],
                                              callerKey: main.id.uuidString, expectedRole: .main)
        XCTAssertFalse(retry.ok)
        XCTAssertTrue(retry.message.contains("网关"))
        XCTAssertTrue(center.runningJobIDs.isEmpty)
    }

    func testDeferredStopAndLateCallbackDoNotAffectSameSecondRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        JobStore.fileURLOverride = root.appendingPathComponent("jobs.json")
        defer { JobStore.fileURLOverride = nil; try? FileManager.default.removeItem(at: root) }
        let center = SessionCenter(botCluster: BotCluster(directory: root.appendingPathComponent("bots")))
        let now = Date(timeIntervalSince1970: 123456)
        var persisted = job
        persisted.markStarted(.manual, now: now)
        XCTAssertTrue(JobStore.upsert(persisted))
        let first = ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
        let firstID = try XCTUnwrap(persisted.lastRun?.id)
        first.jobRun = JobRun(job: persisted, id: firstID)
        center.jobRuns[job.id] = first
        first.backgroundCommands.insert("command")
        center.jobTurnEnded(persisted, chat: first, told: [], error: nil)
        XCTAssertNotNil(first.jobRun?.timeout)
        XCTAssertEqual(center.backgroundCommandTotal, 1)
        XCTAssertFalse(JobStore.remove(id: job.id))
        center.stopJob(first)
        XCTAssertNil(first.jobRun?.timeout)
        XCTAssertEqual(center.backgroundCommandTotal, 0)
        XCTAssertEqual(JobStore.load().first?.lastRun?.status, .stopped)
        persisted.markStarted(.manual, now: now)
        XCTAssertTrue(JobStore.upsert(persisted))
        let nextID = try XCTUnwrap(persisted.lastRun?.id)
        let key = LiveRun.jobKey(jobID: job.id, startedAt: now, runID: nextID)
        XCTAssertNotEqual(key, LiveRun.jobKey(jobID: job.id, startedAt: now, runID: firstID))
        XCTAssertEqual(RunTracker.jobParts(key)?.0, job.id)
        center.jobTurnEnded(job, chat: first, told: ["迟到"], error: nil)
        XCTAssertEqual(JobStore.load().first?.lastRun?.status, .running)
        JobStore.recoverInterruptedRuns()
        let restored = try XCTUnwrap(JobStore.load().first)
        XCTAssertEqual(restored.lastRun?.status, .interrupted)
        XCTAssertEqual(restored.lastRun?.id, nextID)
        XCTAssertNotNil(restored.failure)
    }

    func testSameJobIsNotStartedTwice() {
        let center = SessionCenter(botCluster: BotCluster(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("jobs-\(UUID().uuidString)")))
        let running = ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
        center.jobRuns[job.id] = running
        XCTAssertFalse(center.runJob(job), "这条任务正在跑,不另起一份")
        XCTAssertTrue(center.jobRuns[job.id] === running)
        XCTAssertEqual(center.runningJobIDs, [job.id])
    }

    func testSubmittedResultSettlesOnceAndUsesReportSettingAtCompletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        JobStore.fileURLOverride = root.appendingPathComponent("jobs.json")
        defer { JobStore.fileURLOverride = nil; try? FileManager.default.removeItem(at: root) }
        let center = SessionCenter(botCluster: BotCluster(directory: root.appendingPathComponent("bots")))
        // 暂停消费通知，直接核对发给主会话的内容和次数。
        center.schedulingPaused = true
        for report in [false, true] {
            var started = job
            started.report = !report
            started.markStarted(.scheduled, now: Date())
            XCTAssertTrue(JobStore.upsert(started))
            let chat = ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
            chat.jobRun = JobRun(job: started, id: try XCTUnwrap(started.lastRun?.id))
            center.jobRuns[started.id] = chat
            XCTAssertTrue(JobStore.update(id: started.id) { $0.report = report })
            chat.backgroundCommands.insert("command")
            chat.pendingKernelTurns.append(AsyncStream { $0.finish() })
            let text = String(repeating: "报", count: 188)
            center.jobTurnEnded(started, chat: chat, told: [text], error: nil)
            center.jobTurnEnded(started, chat: chat, told: [text], error: nil)
            let saved = try XCTUnwrap(JobStore.load().first)
            XCTAssertNil(chat.jobRun?.timeout)
            XCTAssertTrue(chat.pendingKernelTurns.isEmpty)
            XCTAssertEqual(saved.lastRun?.status, .done)
            XCTAssertEqual(saved.lastResult, String(text.prefix(120)))
            XCTAssertTrue(center.runningJobIDs.isEmpty)
            XCTAssertEqual(center.pendingMainNotices.count, report ? 1 : 0)
            if report { XCTAssertTrue(center.pendingMainNotices.first?.contains(text) == true) }
        }
    }

    func testOnlyToldResultsReachTheMainSession() {
        let done = SessionCenter.jobReportNotice(job, told: "  明天 9 点的组会还没定会议室。\n")
        XCTAssertTrue(done?.hasPrefix("<job_report job=\"check\" outcome=\"done\">\n") == true, done ?? "")
        XCTAssertTrue(done?.contains("定时任务「主动检查」刚在自己的会话里跑完") == true, done ?? "")
        XCTAssertTrue(done?.contains("明天 9 点的组会还没定会议室。") == true, done ?? "")
        XCTAssertTrue(done?.hasSuffix("</job_report>") == true, done ?? "")

        XCTAssertNil(SessionCenter.jobReportNotice(job, told: "  "), "没调 tell_user 的运行不打扰主会话")
    }

    /// 只测记账这一步:真调 `runJob` 会起内核进程、在 ~/.wai/sessions 里留下会话。
    func testManualAndScheduledRunsKeepSeparateTimestamps() {
        let yesterday = Date(timeIntervalSinceNow: -86_400), now = Date()
        var daily = ScheduledJob(id: "daily", title: "早报", schedule: .daily(times: ["10:00"]), prompt: "p",
                                 lastScheduledRunAt: yesterday, lastRunAt: yesterday, lastResult: "上次的")
        daily.markStarted(.manual, now: now)
        XCTAssertEqual(daily.lastScheduledRunAt, yesterday, "手动跑不动计划基线")
        XCTAssertEqual(daily.lastRunAt, now)
        XCTAssertNil(daily.lastResult)
        daily.markStarted(.scheduled, now: now)
        XCTAssertEqual(daily.lastScheduledRunAt, now)
        XCTAssertTrue(daily.enabled)

        var once = ScheduledJob(id: "once", title: "机票", schedule: .once(at: "2026-12-05T14:30"), prompt: "p",
                                scheduleUpdatedAt: yesterday)
        once.markStarted(.manual, now: now)
        XCTAssertTrue(once.enabled)
        XCTAssertNil(once.completedAt)
        once.markStarted(.scheduled, now: now)
        XCTAssertFalse(once.enabled)
        XCTAssertEqual(once.completedAt, now)
    }
}
