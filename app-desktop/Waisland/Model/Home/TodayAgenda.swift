import Foundation

/// 今天的一条日程或提醒(EventKit 读出,只留首页要的字段)。
struct AgendaEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case event, reminder
    }

    let id: String
    let kind: Kind
    let title: String
    /// 日程开始 / 提醒到期;只有日期的提醒为 nil
    let start: Date?
    let end: Date?
    let allDay: Bool
}

/// 首页「今天」的 EventKit 部分;没有完全访问权限的那一类标记为不可用,不弹授权框。
struct AgendaSnapshot: Equatable, Sendable {
    var entries: [AgendaEntry] = []
    var calendarUnavailable = false
    var remindersUnavailable = false
}

/// 今天的一项安排:定时任务(今天跑过的与下一次)、日程、提醒、自进化固结。
struct TodayItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case job, event, reminder, evolve
    }

    enum Mark: Equatable {
        case done, next, upcoming, past
    }

    let id: String
    let kind: Kind
    let title: String
    var note: String?
    /// nil = 只有日期(排在最后)
    let time: Date?
    /// 日程的结束时刻;已开始还没结束的日程靠它认出来
    var end: Date?
    var allDay = false
    var mark: Mark = .upcoming
    /// 定时任务这次没跑成:报错原文(时间线画成报错卡)
    var failure: String?
    var runID: UUID?
    /// 定时任务正在独立会话执行
    var running = false
    /// 没跑成、主会话忙,排着等重跑
    var queued = false
}

enum TodayAgenda {
    /// 自进化在 app 内每 6 小时固结一次。
    static let evolveInterval: TimeInterval = 6 * 3600

    /// 下一个会到点的定时任务:档位「关」什么都不跑;内置「主动检查」只在「高」档跑,其余看自己的开关。
    static func nextJob(_ jobs: [ScheduledJob], level: Proactivity, now: Date,
                        quiet: QuietHours? = nil, calendar: Calendar = .jobs) -> (job: ScheduledJob, due: Date)? {
        guard level != .off else { return nil }
        return jobs.compactMap { job -> (job: ScheduledJob, due: Date)? in
            let builtin = job.id == ScheduledJob.proactiveCheckID
            if builtin ? level != .high : !job.enabled { return nil }
            return nextFire(job, now: now, quiet: quiet, calendar: calendar).map { (job, $0) }
        }
        .min { ($0.due, $0.job.id) < ($1.due, $1.job.id) }
    }

    /// 与 `ScheduledJob.isDue` 同一套规则推下一次:已到点的记为现在。
    static func nextFire(_ job: ScheduledJob, now: Date, quiet: QuietHours? = nil,
                         calendar: Calendar = .jobs) -> Date? {
        JobScheduleEngine.nextFire(job, now: now, quiet: quiet, calendar: calendar)
    }

    /// 自进化下一次固结的大致时刻:按上次固结往后推整 6 小时,自动化没开时为 nil。
    static func evolveNext(lastRun: Date?, automation: Bool, now: Date) -> Date? {
        guard automation, let lastRun else { return nil }
        var next = lastRun.addingTimeInterval(evolveInterval)
        while next <= now { next.addTimeInterval(evolveInterval) }
        return next
    }

    /// `running`:正在跑的任务。
    static func build(jobs: [ScheduledJob], nextJob: (job: ScheduledJob, due: Date)?, agenda: [AgendaEntry],
                      evolveNext: Date?, now: Date, running: Set<String> = [],
                      calendar: Calendar = .current) -> [TodayItem] {
        var items: [TodayItem] = []
        for job in jobs {
            guard let ran = job.lastRunAt, calendar.isDate(ran, inSameDayAs: now) else { continue }
            var item = TodayItem(id: "job-run:\(job.id)", kind: .job, title: job.title, time: ran, mark: .done)
            item.runID = job.lastRun?.id
            if job.lastRun?.status == .running || (running.contains(job.id) && job.lastResult == nil) {
                item.note = "正在跑"
                item.running = true
            } else if let failure = job.failure {
                item.failure = failure
            } else {
                item.note = job.lastResult.flatMap { $0 == "静默" || $0.isEmpty ? nil : $0 } ?? "已完成"
            }
            items.append(item)
        }
        if let next = nextJob, calendar.isDate(next.due, inSameDayAs: now) {
            items.append(TodayItem(id: "job-next:\(next.job.id)", kind: .job, title: next.job.title,
                                   note: nil, time: next.due))
        }
        for entry in agenda {
            switch entry.kind {
            case .event:
                var item = TodayItem(id: "event:\(entry.id)", kind: .event, title: entry.title, note: "日历",
                                     time: entry.start, end: entry.end, allDay: entry.allDay)
                if !entry.allDay, let end = entry.end ?? entry.start, end <= now { item.mark = .past }
                items.append(item)
            case .reminder:
                items.append(TodayItem(id: "reminder:\(entry.id)", kind: .reminder, title: entry.title,
                                       note: "提醒事项", time: entry.start))
            }
        }
        if let evolveNext, calendar.isDate(evolveNext, inSameDayAs: now) {
            items.append(TodayItem(id: "evolve-next", kind: .evolve, title: "自进化固结", note: "约",
                                   time: evolveNext))
        }
        items.sort(by: order)
        var marked = false
        for i in items.indices where items[i].mark == .upcoming {
            guard let time = items[i].time, !items[i].allDay else { continue }
            if time <= now, items[i].kind != .job {
                items[i].mark = .past
            } else if !marked {
                items[i].mark = .next
                marked = true
            }
        }
        return items
    }

    /// 全天在前,其次按时刻,只有日期的殿后;同刻按标题。
    private static func order(_ a: TodayItem, _ b: TodayItem) -> Bool {
        func bucket(_ i: TodayItem) -> Int { i.allDay ? 0 : (i.time == nil ? 2 : 1) }
        if bucket(a) != bucket(b) { return bucket(a) < bucket(b) }
        if let x = a.time, let y = b.time, x != y { return x < y }
        return (a.title, a.id) < (b.title, b.id)
    }
}

// MARK: - 刚完成

/// 最近一次自进化固结(读 `status.json`)。
struct EvolveRun: Equatable {
    var at: Date
    var distilled = 0
}

/// 今天有了结果的一件事:工单结束的一轮、回复了还没看的侧聊、最近一次自进化。
struct DoneItem: Identifiable, Equatable, Codable {
    enum Target: Equatable, Codable {
        case ticket(String)
        case chat(UUID)
        case evolve
    }

    enum Outcome: Equatable, Codable {
        case ok, failed, stopped
    }

    let id: String
    let title: String
    let detail: String
    let time: Date
    var outcome: Outcome = .ok
    let target: Target
}

enum JustDone {
    struct ChatEntry {
        var id: UUID
        var title: String
        var preview: String?
        var at: Date
    }

    /// `learned` 是今天新记住的事实数,写进固结那一行。
    static func build(tickets: [Ticket], unread: [ChatEntry], evolve: EvolveRun?, learned: Int = 0,
                      now: Date, calendar: Calendar = .current, limit: Int = 8) -> [DoneItem] {
        var items: [DoneItem] = []
        for r in tickets {
            guard let ended = r.lastTurnEndedAt, calendar.isDate(ended, inSameDayAs: now),
                  let outcome = r.outcome else { continue }
            let item: DoneItem
            switch outcome {
            case .error:
                item = DoneItem(id: "ticket:\(r.id)", title: r.title, detail: "出错了", time: ended,
                                outcome: .failed, target: .ticket(r.id))
            case .aborted:
                item = DoneItem(id: "ticket:\(r.id)", title: r.title, detail: "已中止", time: ended,
                                outcome: .stopped, target: .ticket(r.id))
            case .completed:
                let report = r.conclusion
                let summary = (report?.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let stuck = report?.state == .blocked || report?.state == .failed
                item = DoneItem(id: "ticket:\(r.id)", title: r.title,
                                detail: summary.isEmpty ? (stuck ? "没做成" : "完成了") : NeedsYou.firstLine(summary),
                                time: ended, outcome: stuck ? .failed : .ok, target: .ticket(r.id))
            }
            items.append(item)
        }
        for chat in unread {
            let preview = chat.preview.map(NeedsYou.firstLine).flatMap { $0.isEmpty ? nil : $0 }
            items.append(DoneItem(id: "chat:\(chat.id)", title: chat.title, detail: preview ?? "回复了，还没看",
                                  time: chat.at, target: .chat(chat.id)))
        }
        if let evolve, now.timeIntervalSince(evolve.at) < 86_400, evolve.at <= now {
            var detail = "固结完成"
            if learned > 0 { detail += "，新记住 \(learned) 件关于你的事" }
            if evolve.distilled > 0 { detail += "，蒸馏 \(evolve.distilled) 个技能" }
            items.append(DoneItem(id: "evolve", title: "自进化", detail: detail, time: evolve.at, target: .evolve))
        }
        return Array(items.sorted { ($0.time, $0.id) > ($1.time, $1.id) }.prefix(limit))
    }
}
