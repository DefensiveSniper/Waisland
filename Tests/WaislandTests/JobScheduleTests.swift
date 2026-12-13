import XCTest
@testable import Waisland

@MainActor
final class JobScheduleTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day,
                                           hour: hour, minute: minute, second: second))!
    }

    private func withTempJobStore(_ body: (URL) throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jobstore-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("jobs.json")
        JobStore.fileURLOverride = url
        defer {
            JobStore.fileURLOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        try body(url)
    }

    // MARK: - Bug #1: 新建/修改不立即误触发

    func testNewIntervalJobDoesNotFireImmediately() {
        let createdAt = makeDate(2026, 11, 30, 11, 0)
        let job = ScheduledJob(id: "i1", title: "轮询", schedule: .interval(everyMinutes: 60),
                               prompt: "check", scheduleUpdatedAt: createdAt)
        XCTAssertFalse(job.isDue(now: createdAt, calendar: calendar))
        XCTAssertFalse(job.isDue(now: makeDate(2026, 11, 30, 11, 59), calendar: calendar))
        XCTAssertTrue(job.isDue(now: makeDate(2026, 11, 30, 12, 0), calendar: calendar))

        let unanchored = ScheduledJob(id: "i2", title: "无基线", schedule: .interval(everyMinutes: 30), prompt: "check")
        XCTAssertFalse(unanchored.isDue(now: createdAt, calendar: calendar))
    }

    func testNewDailyJobAfterTodaySlotWaitsUntilTomorrowAndCatchesUpWhenMissedAfterAnchor() {
        // 下午 14:00 新建一个每天 09:00 的任务：今天不立刻补跑
        let createdAfternoon = makeDate(2026, 11, 30, 14, 0)
        let jobAfternoon = ScheduledJob(id: "d1", title: "早报", schedule: .daily(times: ["09:00"]),
                                        prompt: "brief", scheduleUpdatedAt: createdAfternoon)
        XCTAssertFalse(jobAfternoon.isDue(now: makeDate(2026, 11, 30, 14, 5), calendar: calendar))
        XCTAssertEqual(JobScheduleEngine.nextFire(jobAfternoon, now: makeDate(2026, 11, 30, 14, 5), calendar: calendar),
                       makeDate(2026, 12, 1, 9, 0))

        // 早上 08:00 建好（或昨天跑过），合盖错过了 09:00，11:00 开盖自动补跑一次
        let createdMorning = makeDate(2026, 11, 30, 8, 0)
        var jobMorning = ScheduledJob(id: "d2", title: "早报", schedule: .daily(times: ["09:00"]),
                                      prompt: "brief", scheduleUpdatedAt: createdMorning)
        XCTAssertTrue(jobMorning.isDue(now: makeDate(2026, 11, 30, 11, 0), calendar: calendar))

        // 补跑完记录 lastScheduledRunAt 后，同一天不会二次触发
        jobMorning.lastScheduledRunAt = makeDate(2026, 11, 30, 11, 0)
        XCTAssertFalse(jobMorning.isDue(now: makeDate(2026, 11, 30, 11, 5), calendar: calendar))
        XCTAssertTrue(jobMorning.isDue(now: makeDate(2026, 12, 1, 9, 0), calendar: calendar))
    }

    // MARK: - 7 种调度模式与约束

    func testWeeklyScheduleAndWorkdays() {
        // 2026-11-30 是周一
        let anchor = makeDate(2026, 11, 27, 18, 5) // 上周五 18:05
        let job = ScheduledJob(
            id: "w1", title: "工作日",
            schedule: .weekly(weekdays: [1, 2, 3, 4, 5], times: ["09:00", "18:00"]),
            prompt: "p", lastScheduledRunAt: anchor
        )
        // 周五 18:00 没跑成，周六开机不补
        var missed = job
        missed.lastScheduledRunAt = makeDate(2026, 11, 27, 9, 0)
        XCTAssertTrue(missed.isDue(now: makeDate(2026, 11, 27, 23, 0), calendar: calendar))
        XCTAssertFalse(missed.isDue(now: makeDate(2026, 11, 28, 10, 0), calendar: calendar))
        // 周六、周日不触发
        XCTAssertFalse(job.isDue(now: makeDate(2026, 11, 28, 10, 0), calendar: calendar))
        XCTAssertFalse(job.isDue(now: makeDate(2026, 11, 29, 10, 0), calendar: calendar))
        // 周一 08:59 不触发，09:00 触发
        XCTAssertFalse(job.isDue(now: makeDate(2026, 11, 30, 8, 59), calendar: calendar))
        XCTAssertTrue(job.isDue(now: makeDate(2026, 11, 30, 9, 0), calendar: calendar))
        XCTAssertEqual(job.scheduleLabel, "工作日 09:00、18:00")
    }

    func testMonthlyScheduleIncludingLastDayLeapAndNonLeap() {
        let job = ScheduledJob(
            id: "m1", title: "月报",
            schedule: .monthly(days: [1, -1], times: ["18:00"]),
            prompt: "p", scheduleUpdatedAt: makeDate(2027, 2, 27, 12, 0)
        )
        // 2027 年平年 2 月只有 28 天
        XCTAssertTrue(job.isDue(now: makeDate(2027, 2, 28, 18, 0), calendar: calendar))
        // 2028 年闰年 2 月有 29 天：28 号不触发，29 号触发
        let leapJob = ScheduledJob(
            id: "m2", title: "闰年月报",
            schedule: .monthly(days: [-1], times: ["18:00"]),
            prompt: "p", scheduleUpdatedAt: makeDate(2028, 2, 1, 0, 0)
        )
        XCTAssertFalse(leapJob.isDue(now: makeDate(2028, 2, 28, 18, 0), calendar: calendar))
        XCTAssertTrue(leapJob.isDue(now: makeDate(2028, 2, 29, 18, 0), calendar: calendar))
        XCTAssertEqual(job.scheduleLabel, "每月 1 日、最后一天 18:00")
    }

    func testOnceCatchesUpSameDayOnlyAndCanBeRestarted() {
        var job = ScheduledJob(
            id: "o1", title: "机票",
            schedule: .once(at: "2026-12-05T14:30"),
            prompt: "check", scheduleUpdatedAt: makeDate(2026, 11, 30, 10, 0)
        )
        XCTAssertFalse(job.isDue(now: makeDate(2026, 12, 5, 14, 29), calendar: calendar))
        XCTAssertTrue(job.isDue(now: makeDate(2026, 12, 5, 23, 59), calendar: calendar), "当天错过的补一次")
        XCTAssertFalse(JobScheduleEngine.expired(job, now: makeDate(2026, 12, 5, 23, 59), calendar: calendar))
        XCTAssertFalse(job.isDue(now: makeDate(2026, 12, 6, 8, 0), calendar: calendar), "隔天不补")
        XCTAssertTrue(JobScheduleEngine.expired(job, now: makeDate(2026, 12, 6, 8, 0), calendar: calendar))
        XCTAssertEqual(job.scheduleLabel, "12/05 14:30 单次")

        // 跑完停用：光开不行，给新时刻就恢复
        let later = makeDate(2026, 12, 6, 9, 0)
        job.completedAt = makeDate(2026, 12, 5, 16, 0)
        job.lastScheduledRunAt = job.completedAt
        job.enabled = false
        XCTAssertFalse(job.isDue(now: later, ignoringEnabled: true, calendar: calendar))
        XCTAssertNil(JobScheduleEngine.nextFire(job, now: later, calendar: calendar))
        XCTAssertEqual(job.spentLabel, "已执行")
        XCTAssertFalse(job.setEnabled(true, now: later))
        XCTAssertFalse(job.enabled)

        var again = job
        again.reschedule(.once(at: "2026-12-07T14:30"), constraints: again.constraints, now: later)
        XCTAssertTrue(again.enabled)
        XCTAssertNil(again.spentLabel)
        XCTAssertTrue(again.isDue(now: makeDate(2026, 12, 7, 14, 30), calendar: calendar))

        var daily = job
        daily.reschedule(.daily(times: ["09:00"]), constraints: daily.constraints, now: later)
        XCTAssertTrue(daily.enabled)
        XCTAssertNil(daily.completedAt)
        XCTAssertTrue(daily.isDue(now: makeDate(2026, 12, 7, 9, 0), calendar: calendar))
    }

    /// 逐分钟走一遍，记下每次触发的时刻。
    private func fires(_ job: ScheduledJob, from start: Date, to end: Date, quiet: QuietHours? = nil,
                       off: ClosedRange<Date>? = nil) -> [Date] {
        var job = job, now = start, out: [Date] = []
        while now <= end {
            if off?.contains(now) != true, job.isDue(now: now, quiet: quiet, calendar: calendar) {
                out.append(now)
                job.lastScheduledRunAt = now
            }
            now += 60
        }
        return out
    }

    func testMissedSlotsAreCaughtUpOnTheSameDayOnly() {
        let daily = ScheduledJob(id: "d", title: "签到", schedule: .daily(times: ["10:00"]), prompt: "p",
                                 lastScheduledRunAt: makeDate(2026, 12, 2, 10, 0))
        XCTAssertEqual(fires(daily, from: makeDate(2026, 12, 3, 0, 0), to: makeDate(2026, 12, 4, 23, 0),
                             off: makeDate(2026, 12, 3, 0, 0)...makeDate(2026, 12, 4, 7, 59)),
                       [makeDate(2026, 12, 4, 10, 0)], "关机一整天，第二天只跑当天的")
        XCTAssertEqual(fires(daily, from: makeDate(2026, 12, 3, 0, 0), to: makeDate(2026, 12, 3, 23, 0),
                             off: makeDate(2026, 12, 3, 9, 0)...makeDate(2026, 12, 3, 14, 59)),
                       [makeDate(2026, 12, 3, 15, 0)], "当天开机补一次")
        let monthly = ScheduledJob(id: "m", title: "月报", schedule: .monthly(days: [1], times: ["09:00"]), prompt: "p",
                                   scheduleUpdatedAt: makeDate(2026, 11, 20, 9, 0))
        XCTAssertFalse(monthly.isDue(now: makeDate(2026, 12, 20, 11, 0), calendar: calendar))
    }

    func testQuietHoursDeferInsteadOfSwallowing() {
        let quiet = QuietHours(start: 23 * 60, end: 8 * 60)
        var late = ScheduledJob(id: "l", title: "夜里", schedule: .daily(times: ["23:30"]), prompt: "p",
                                lastScheduledRunAt: makeDate(2026, 12, 2, 8, 0))
        XCTAssertEqual(fires(late, from: makeDate(2026, 12, 2, 12, 0), to: makeDate(2026, 12, 4, 12, 0), quiet: quiet),
                       [makeDate(2026, 12, 3, 8, 0), makeDate(2026, 12, 4, 8, 0)])
        XCTAssertEqual(JobScheduleEngine.nextFire(late, now: makeDate(2026, 12, 2, 12, 0), quiet: quiet, calendar: calendar),
                       makeDate(2026, 12, 3, 8, 0))
        late.constraints.excludeDates = ["2026-12-03"]
        XCTAssertEqual(fires(late, from: makeDate(2026, 12, 2, 12, 0), to: makeDate(2026, 12, 3, 23, 0), quiet: quiet),
                       [], "推迟到的那天不执行，就不跑")
        late.constraints = JobConstraints(ignoreQuietHours: true)
        XCTAssertEqual(fires(late, from: makeDate(2026, 12, 2, 12, 0), to: makeDate(2026, 12, 2, 23, 59), quiet: quiet),
                       [makeDate(2026, 12, 2, 23, 30)])
        let once = ScheduledJob(id: "o", title: "单次", schedule: .once(at: "2026-12-02T23:30"), prompt: "p",
                                scheduleUpdatedAt: makeDate(2026, 12, 1, 9, 0))
        XCTAssertFalse(JobScheduleEngine.expired(once, now: makeDate(2026, 12, 3, 7, 0), quiet: quiet, calendar: calendar))
        XCTAssertTrue(once.isDue(now: makeDate(2026, 12, 3, 8, 0), quiet: quiet, calendar: calendar))
        // 间隔任务在静默里不跑，一结束就跑
        let every = ScheduledJob(id: "e", title: "盯", schedule: .interval(everyMinutes: 60), prompt: "p",
                                 lastScheduledRunAt: makeDate(2026, 12, 2, 22, 30))
        XCTAssertEqual(fires(every, from: makeDate(2026, 12, 2, 22, 31), to: makeDate(2026, 12, 3, 8, 30), quiet: quiet),
                       [makeDate(2026, 12, 3, 8, 0)])
    }

    /// 与内核 `island_common_tests` 共用的用例：两侧的校验与推算必须一致。
    func testSharedCasesWithTheKernel() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("wai/core/src/tools/handlers/island_specs/jobs_cases.json")
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        func job(_ c: [String: Any]) throws -> ScheduledJob {
            var raw: [String: Any] = ["id": "c", "title": "c", "prompt": "p"]
            raw["schedule"] = c["schedule"]
            raw["constraints"] = c["constraints"]
            return try JSONDecoder().decode(ScheduledJob.self, from: JSONSerialization.data(withJSONObject: raw))
        }
        func local(_ text: String) throws -> Date { try XCTUnwrap(JobSchedule.parseLocalDateTime(text)) }

        for c in try XCTUnwrap(cases["valid"] as? [[String: Any]]) {
            XCTAssertEqual((try? job(c)) != nil, c["ok"] as? Bool, c["name"] as? String ?? "")
        }
        for c in try XCTUnwrap(cases["label"] as? [[String: Any]]) {
            XCTAssertEqual(try job(c).scheduleLabel, c["label"] as? String)
        }
        for c in try XCTUnwrap(cases["next"] as? [[String: Any]]) {
            let name = c["name"] as? String ?? ""
            var job = try job(c)
            let after = try local(XCTUnwrap(c["after"] as? String))
            job.scheduleUpdatedAt = after
            let next = JobScheduleEngine.nextFire(job, now: after)
            XCTAssertEqual(next, try (c["next"] as? String).map(local), name)
            XCTAssertEqual(JobScheduleEngine.hasFuture(job.schedule, constraints: job.constraints, now: after),
                           c["next"] is String || job.schedule.isManual, name)
        }
    }

    func testExpiredExclusionsNoLongerCount() {
        let now = makeDate(2026, 12, 10, 9, 0)
        let constraints = JobConstraints(excludeDates: ["2026-12-01", "2026-12-08..2026-12-10", "2026-12-25"])
        XCTAssertEqual(constraints.pruned(now: now, calendar: calendar).excludeDates, ["2026-12-08..2026-12-10", "2026-12-25"])
        XCTAssertEqual(constraints.effectiveCount(for: .daily(times: ["09:00"]), now: now, calendar: calendar), 2)
        XCTAssertEqual(constraints.effectiveCount(for: .manual, now: now, calendar: calendar), 0)
    }

    func testConstraintsExcludeDatesRangeWeekdaysActiveHoursAndValidity() {
        let constraints = JobConstraints(
            excludeDates: ["2026-12-01", "2026-12-03..2026-12-05"],
            excludeWeekdays: [6, 7],
            activeHours: JobActiveHours(start: "09:00", end: "18:00"),
            startDate: "2026-11-30",
            endDate: "2026-12-10",
            ignoreQuietHours: true
        )
        let dailyJob = ScheduledJob(
            id: "c1", title: "早报",
            schedule: .daily(times: ["09:00"]),
            constraints: constraints,
            prompt: "p",
            scheduleUpdatedAt: makeDate(2026, 11, 30, 8, 0)
        )
        // 12/01 被单日排除，既不触发也不在排除当天补跑
        XCTAssertFalse(dailyJob.isDue(now: makeDate(2026, 12, 1, 9, 0), calendar: calendar))
        // 12/04 在区间排除内
        XCTAssertFalse(dailyJob.isDue(now: makeDate(2026, 12, 4, 9, 0), calendar: calendar))
        // 12/02 正常
        XCTAssertTrue(dailyJob.isDue(now: makeDate(2026, 12, 2, 9, 0), calendar: calendar))
        // 12/11 超出 endDate
        XCTAssertFalse(dailyJob.isDue(now: makeDate(2026, 12, 11, 9, 0), calendar: calendar))

        // 间隔任务 + 活跃时段 + 排除周末
        let intervalJob = ScheduledJob(
            id: "c2", title: "盯价格",
            schedule: .interval(everyMinutes: 60),
            constraints: constraints,
            prompt: "p",
            lastScheduledRunAt: makeDate(2026, 11, 30, 17, 0)
        )
        // 18:00 不在 [09:00, 18:00)
        XCTAssertFalse(intervalJob.isDue(now: makeDate(2026, 11, 30, 18, 0), calendar: calendar))
        // 12/01 被排除，跳过到 12/02 09:00
        XCTAssertEqual(JobScheduleEngine.nextFire(intervalJob, now: makeDate(2026, 11, 30, 18, 0), calendar: calendar),
                       makeDate(2026, 12, 2, 9, 0))
    }

    // MARK: - Bug #4: 手动跑不吃掉当天计划

    func testManualRunDoesNotConsumeScheduledRun() {
        let yesterday = makeDate(2026, 11, 29, 10, 0)
        var job = ScheduledJob(
            id: "m1", title: "早报",
            schedule: .daily(times: ["10:00"]),
            prompt: "p",
            lastScheduledRunAt: yesterday,
            lastRunAt: yesterday
        )
        // 早上 08:00 手动点了一次「立刻跑」：只改 lastRunAt
        job.lastRunAt = makeDate(2026, 11, 30, 8, 0)

        XCTAssertEqual(JobScheduleEngine.nextFire(job, now: makeDate(2026, 11, 30, 8, 5), calendar: calendar),
                       makeDate(2026, 11, 30, 10, 0))
        XCTAssertTrue(job.isDue(now: makeDate(2026, 11, 30, 10, 0), calendar: calendar))
    }

    // MARK: - Bug #2: jobs.json 容错读写与不丢失

    func testResilientLoadPreservesUnparseableEntriesAndRefusesCorruptedOverwrite() throws {
        try withTempJobStore { url in
            // 1) 数组里混入 1 条合法 + 1 条未来版本未知调度，ensureProactiveCheck 和 update 不丢弃未知条目
            let mixed = """
            [
              {
                "enabled": true,
                "id": "valid-1",
                "prompt": "hi",
                "schedule": { "kind": "daily", "times": ["09:00"] },
                "scheduleUpdatedAt": "2026-11-30T00:00:00Z",
                "title": "早报"
              },
              {
                "enabled": true,
                "id": "future-v2",
                "prompt": "future",
                "schedule": { "kind": "lunar_yearly", "day": 1 },
                "title": "未来格式"
              }
            ]
            """
            try mixed.write(to: url, atomically: true, encoding: .utf8)

            JobStore.ensureProactiveCheck(now: makeDate(2026, 11, 30, 10, 0))
            let loaded = JobStore.load()
            XCTAssertEqual(loaded.map(\.id), ["proactive-check", "valid-1"])
            XCTAssertNotNil(JobStore.lastLoadWarning)
            XCTAssertNil(JobStore.lastLoadError)

            let diskText = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(diskText.contains("\"future-v2\""), "未知条目必须原样保留")
            XCTAssertTrue(diskText.contains("\"lunar_yearly\""))

            // 2) 顶层 JSON 损坏：ensureProactiveCheck / upsert / update 绝不覆盖写空
            let broken = "[ { broken json"
            try broken.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertTrue(JobStore.load().isEmpty)
            XCTAssertNotNil(JobStore.lastLoadError)

            JobStore.ensureProactiveCheck()
            XCTAssertFalse(JobStore.upsert(ScheduledJob(id: "x", title: "x", schedule: .manual, prompt: "x")))
            XCTAssertFalse(JobStore.update(id: "valid-1") { $0.title = "y" })
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), broken, "文件损坏时严禁写回覆盖")
        }
    }
}
