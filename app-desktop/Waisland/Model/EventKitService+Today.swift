import EventKit
import Foundation

extension EventKitService {
    /// 首页「今天」:只在已有完全访问权限时读今天的日程与到期提醒,从不弹授权框。
    func todayAgenda(now: Date = Date(), calendar: Calendar = .current) async -> AgendaSnapshot {
        var snapshot = AgendaSnapshot()
        let start = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return snapshot }

        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            store.refreshSourcesIfNecessary()
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            snapshot.entries += store.events(matching: predicate).map { event in
                AgendaEntry(id: "\(event.calendarItemIdentifier)@\(Int(event.startDate.timeIntervalSince1970))",
                            kind: .event, title: event.title ?? "", start: event.startDate,
                            end: event.endDate, allDay: event.isAllDay)
            }
        } else {
            snapshot.calendarUnavailable = true
        }

        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess {
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: start, ending: end,
                                                                  calendars: nil)
            snapshot.entries += await fetch(predicate).map { reminder in
                let timed = reminder.dueDateComponents?.hour != nil
                return AgendaEntry(id: reminder.calendarItemIdentifier, kind: .reminder, title: reminder.title ?? "",
                                   start: timed ? Self.dueDate(reminder) : nil, end: nil, allDay: false)
            }
        } else {
            snapshot.remindersUnavailable = true
        }
        return snapshot
    }

    /// 观察信号研判的材料:未来 14 天的日程与全部未完成提醒,只在已有完全访问权限时读,从不弹授权框。
    /// 没有权限的那一项不给键,研判提示里写成「不可用」。
    func signalContext(now: Date = Date()) async -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var context: [String: Any] = [:]
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess,
           let end = Calendar.current.date(byAdding: .day, value: 14, to: now) {
            store.refreshSourcesIfNecessary()
            let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
            context["calendar"] = store.events(matching: predicate).prefix(200).map { event in
                ["title": event.title ?? "", "start": iso.string(from: event.startDate),
                 "end": iso.string(from: event.endDate)]
            }
        }
        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess {
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil,
                                                                  calendars: nil)
            context["reminders"] = await fetch(predicate).prefix(200).map { reminder -> [String: String] in
                var row = ["title": reminder.title ?? ""]
                if let due = Self.dueDate(reminder) { row["due"] = iso.string(from: due) }
                return row
            }
        }
        return context
    }
}
