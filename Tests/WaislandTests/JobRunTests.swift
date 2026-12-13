import XCTest
@testable import Waisland

/// 定时任务的运行:同一条不重复开跑、哪些结果交给主会话、手动跑与计划跑隔离。
@MainActor
final class JobRunTests: XCTestCase {

    private let job = ScheduledJob(id: "check", title: "主动检查", schedule: .interval(everyMinutes: 240), prompt: "看日程")

    func testSameJobIsNotStartedTwice() {
        let center = SessionCenter(botCluster: BotCluster(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("jobs-\(UUID().uuidString)")))
        let running = ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
        center.jobRuns[job.id] = running
        XCTAssertFalse(center.runJob(job), "这条任务正在跑,不另起一份")
        XCTAssertTrue(center.jobRuns[job.id] === running)
        XCTAssertEqual(center.runningJobIDs, [job.id])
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
