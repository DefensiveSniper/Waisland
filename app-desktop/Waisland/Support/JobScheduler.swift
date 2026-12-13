import Foundation

/// 主动性档位(设置 ▸ 任务):off 什么都不跑;low 只跑用户自建任务;high 连内置「主动检查」一起跑。
enum Proactivity: String {
    case off, low, high
    static var current: Proactivity {
        Proactivity(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.proactivity) ?? "low") ?? .low
    }
}

/// 定时任务调度:AppDelegate 的分钟表每 tick 调一次。到点的任务各自开会话跑,不等主会话;
/// 同一条任务正在跑时不另起。静默时段里的推迟到结束,「关」档一律不触发。调度器只在岛进程里,内核没有定时器。
enum JobScheduler {
    @MainActor
    static func tick(_ vm: IslandViewModel, now: Date = Date()) {
        let level = Proactivity.current
        guard level != .off else { return }
        let quiet = quietHours
        for job in JobStore.load() {
            // 内置「主动检查」只看档位:高 = 跑,其余 = 不跑;它自己的开关不参与。
            let builtin = job.id == ScheduledJob.proactiveCheckID
            if builtin, level != .high { continue }
            // 外部直接写进来、还没有基线的周期任务:先打上基线,从这一刻起算
            if job.scheduleAnchor == nil, job.enabled || builtin, job.schedule.isRecurring {
                JobStore.update(id: job.id) {
                    if $0.scheduleAnchor == nil { $0.scheduleUpdatedAt = now }
                }
                continue
            }
            // 当天没跑成的单次任务不再补,关掉留在列表里
            if job.enabled, JobScheduleEngine.expired(job, now: now, quiet: quiet) {
                JobStore.update(id: job.id) { if $0.schedule == job.schedule { $0.enabled = false } }
                continue
            }
            guard job.isDue(now: now, quiet: quiet, ignoringEnabled: builtin) else { continue }
            vm.runJob(job, trigger: .scheduled)
        }
    }

    /// 设置里的静默时段;没开或起止相同为 nil。
    static var quietHours: QuietHours? {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.quietHoursEnabled),
              let (sh, sm) = JobSchedule.parseClock(d.string(forKey: SettingsKeys.quietHoursStart) ?? ""),
              let (eh, em) = JobSchedule.parseClock(d.string(forKey: SettingsKeys.quietHoursEnd) ?? ""),
              sh * 60 + sm != eh * 60 + em
        else { return nil }
        return QuietHours(start: sh * 60 + sm, end: eh * 60 + em)
    }

    static func isQuietHours(now: Date = Date()) -> Bool { quietHours?.contains(now) ?? false }
}
