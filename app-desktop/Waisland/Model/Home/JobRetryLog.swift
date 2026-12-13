import Foundation

/// 首页上点过「重试」的一次没跑成:时间线在原位留一行灰色记录。
struct JobRetry: Codable, Equatable {
    let jobID: String
    let title: String
    /// 没跑成的那次运行的时刻(记录就画在这个时刻)
    let failedAt: Date

    /// 时间线上那一行的 id;也是报错卡的键,同一任务每次运行各不相同
    var entryID: String { Self.entryID(jobID: jobID, failedAt: failedAt) }

    static func entryID(jobID: String, failedAt: Date) -> String {
        "retried:\(jobID)@\(Int(failedAt.timeIntervalSince1970))"
    }
}

/// 点过重试的记录,存在 UserDefaults,保留期与时间线存档一样。
/// 任务只记最近一次运行,失败那次一重跑就被覆盖;这里另记一份,首页才留得住那次没跑成。
enum JobRetryLog {
    static let didChange = Notification.Name("JobRetryLog.didChange")

    static func load(defaults: UserDefaults = .standard) -> [JobRetry] {
        guard let data = defaults.data(forKey: SettingsKeys.homeJobRetries) else { return [] }
        return (try? JSONDecoder().decode([JobRetry].self, from: data)) ?? []
    }

    /// 记一条;同一次运行重复记只留一条,顺手清掉超出保留期的
    static func add(_ retry: JobRetry, now: Date = Date(), calendar: Calendar = .current,
                    defaults: UserDefaults = .standard) {
        let start = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .day, value: -HomeTimelineArchive.keepDays, to: start) ?? start
        var all = load(defaults: defaults).filter { $0.entryID != retry.entryID && $0.failedAt >= oldest }
        all.append(retry)
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: SettingsKeys.homeJobRetries)
        if defaults === UserDefaults.standard {
            if Thread.isMainThread {
                NotificationCenter.default.post(name: didChange, object: nil)
            } else {
                DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
            }
        }
    }
}
