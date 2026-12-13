import EventKit
import Foundation

/// 提醒事项的查、增、改、完成、删。提醒 id 用 calendarItemIdentifier。
extension EventKitService {

    func listReminders(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireReminders()
            let status = a.string("status")?.lowercased() ?? "incomplete"
            guard ["incomplete", "completed", "all"].contains(status) else {
                throw ToolError("status 只能是 incomplete / completed / all")
            }
            let lists = try calendars(a.string("list"), .reminder)
            let dueAfter = try a.date("due_after")
            let dueBefore = try a.rangeEnd("due_before")
            let completedAfter = try a.date("completed_after")
            let limit = min(max(try a.int("limit") ?? 100, 1), 500)
            let query = a.string("query")?.lowercased()

            let pred: NSPredicate
            switch status {
            case "incomplete":
                pred = store.predicateForIncompleteReminders(withDueDateStarting: dueAfter, ending: dueBefore, calendars: lists)
            case "completed":
                pred = store.predicateForCompletedReminders(withCompletionDateStarting: completedAfter, ending: nil, calendars: lists)
            default:
                pred = store.predicateForReminders(in: lists)
            }
            var items = await fetch(pred)
            let needsDueFilter = status != "incomplete" && (dueAfter != nil || dueBefore != nil)
            items = items.filter { r in
                if needsDueFilter {
                    guard let due = Self.dueDate(r) else { return false }
                    if let dueAfter, due < dueAfter { return false }
                    if let dueBefore, due >= dueBefore { return false }
                }
                if status == "all", let completedAfter, r.isCompleted, (r.completionDate ?? .distantPast) < completedAfter { return false }
                if let query, ![r.title, r.notes].contains(where: { ($0 ?? "").lowercased().contains(query) }) { return false }
                return true
            }
            items.sort(by: Self.order)

            struct Payload: Encodable {
                let count: Int
                var truncated: Bool?
                let reminders: [ReminderDTO]
            }
            return EventKitCodec.json(Payload(count: items.count, truncated: items.count > limit ? true : nil,
                                              reminders: items.prefix(limit).map(Self.dto)))
        }
    }

    func addReminder(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireReminders()
            guard let title = a.string("title") else { throw ToolError("缺少 title") }
            let r = EKReminder(eventStore: store)
            r.title = title
            if let ref = a.string("list") {
                r.calendar = try resolveCalendar(ref, .reminder, writable: true)
            } else {
                r.calendar = store.defaultCalendarForNewReminders()
                    ?? store.calendars(for: .reminder).first(where: \.allowsContentModifications)
            }
            guard r.calendar != nil else { throw ToolError("没有可写入的提醒事项列表") }
            r.notes = a.string("notes")
            r.url = a.string("url").flatMap(URL.init(string:))
            if let p = a.string("priority") { r.priority = try EventKitCodec.priority(from: p) }

            let due = try a.date("due")
            let dateOnly = a.isDateOnly("due")
            if let due { r.dueDateComponents = EventKitCodec.components(due, dateOnly: dateOnly) }
            // 带具体时间的 due 默认准点提醒;alarms 显式给出时以它为准([] 即不提醒)
            if let mins = try a.ints("alarms") {
                r.alarms = try Self.alarms(mins, due: due, dateOnly: dateOnly)
            } else if let due, !dateOnly {
                r.addAlarm(EKAlarm(absoluteDate: due))
            }
            if let obj = try a.object("recurrence"), let rule = try EventKitCodec.recurrenceRule(obj) {
                guard due != nil else { throw ToolError("重复提醒需要 due") }
                r.recurrenceRules = [rule]
            }

            try store.save(r, commit: true)
            let when = due.map { "，到期 \(EventKitCodec.human($0, dateOnly: dateOnly))" } ?? ""
            return "已添加提醒「\(title)」\(when)，列表「\(r.calendar.title)」。\n" + EventKitCodec.json(Self.dto(r))
        }
    }

    func updateReminder(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireReminders()
            guard let id = a.string("reminder_id") else { throw ToolError("缺少 reminder_id（先用 list_reminders 查到）") }
            guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw ToolError("找不到提醒 \(id)（可能已被删除，请重新 list_reminders）")
            }
            if let t = a.string("title") { r.title = t }
            if let ref = a.string("list") { r.calendar = try resolveCalendar(ref, .reminder, writable: true) }
            if let v = a.update("notes") { r.notes = v }
            if let v = a.update("url") { r.url = v.flatMap(URL.init(string:)) }
            if let p = a.string("priority") { r.priority = try EventKitCodec.priority(from: p) }

            let oldDue = Self.dueDate(r)
            var due = oldDue
            var dateOnly = r.dueDateComponents.map { $0.hour == nil } ?? false
            if let v = a.update("due") {
                if v == nil {
                    due = nil
                    r.dueDateComponents = nil
                } else {
                    due = try a.date("due")
                    dateOnly = a.isDateOnly("due")
                    r.dueDateComponents = due.map { EventKitCodec.components($0, dateOnly: dateOnly) }
                }
            }
            if let mins = try a.ints("alarms") {
                r.alarms = try Self.alarms(mins, due: due, dateOnly: dateOnly)
            } else if due != oldDue, let oldDue {
                // 跟着到期时间走的那个默认提醒同步挪过去,其余提醒不动
                r.alarms = r.alarms?.compactMap { al in
                    guard let at = al.absoluteDate, abs(at.timeIntervalSince(oldDue)) < 60 else { return al }
                    guard let due, !dateOnly else { return nil }
                    return EKAlarm(absoluteDate: due)
                }
            }
            if let obj = try a.object("recurrence") {
                let rule = try EventKitCodec.recurrenceRule(obj)
                if rule != nil, due == nil { throw ToolError("重复提醒需要 due") }
                r.recurrenceRules = rule.map { [$0] } ?? []
            }
            if let done = a.bool("completed") {
                r.isCompleted = done
                r.completionDate = done ? Date() : nil
            }

            try store.save(r, commit: true)
            let note = a.bool("completed") == true ? Self.rolledOver(r) : ""
            return "已更新提醒「\(r.title ?? "")」\(note)。\n" + EventKitCodec.json(Self.dto(r))
        }
    }

    func completeReminders(_ a: ToolArgs) async -> Outcome {
        await batch(a, delete: false)
    }

    func deleteReminders(_ a: ToolArgs) async -> Outcome {
        await batch(a, delete: true)
    }

    // MARK: - 内部

    /// 按 ids 精确处理;没给 ids 时按标题精确匹配未完成的提醒(before 只留到期在其之前的)。
    private func batch(_ a: ToolArgs, delete: Bool) async -> Outcome {
        await run {
            try await requireReminders()
            let verb = delete ? "删除" : "完成"
            var targets: [EKReminder] = []
            var missing: [String] = []
            if let ids = try a.strings("ids"), !ids.isEmpty {
                for id in ids {
                    if let r = store.calendarItem(withIdentifier: id) as? EKReminder { targets.append(r) } else { missing.append(id) }
                }
                if !delete { targets = targets.filter { !$0.isCompleted } }
            } else if let title = a.string("title") {
                let before = try a.rangeEnd("before")
                let inclusive = !a.isDateOnly("before")
                targets = await fetch(store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil))
                    .filter { r in
                        guard (r.title ?? "") == title else { return false }
                        guard let before else { return true }
                        guard let due = Self.dueDate(r) else { return false }
                        return inclusive ? due <= before : due < before
                    }
            } else {
                throw ToolError("需要 ids（list_reminders 返回的 id），或 title 精确匹配")
            }
            let miss = missing.isEmpty ? "" : "；找不到的 id：\(missing.joined(separator: "、"))"
            guard !targets.isEmpty else { return "没有需要\(verb)的提醒\(miss)。" }
            for r in targets {
                if delete {
                    try store.remove(r, commit: false)
                } else {
                    r.isCompleted = true
                    r.completionDate = Date()
                    try store.save(r, commit: false)
                }
            }
            try store.commit()
            let names = targets.map { "「\($0.title ?? "")」" + (delete ? "" : Self.rolledOver($0)) }.joined(separator: "、")
            return "已\(verb) \(targets.count) 条提醒：\(names)\(miss)。"
        }
    }

    func fetch(_ pred: NSPredicate) async -> [EKReminder] {
        await withCheckedContinuation { cont in
            store.fetchReminders(matching: pred) { cont.resume(returning: $0 ?? []) }
        }
    }

    private static func alarms(_ mins: [Int], due: Date?, dateOnly: Bool) throws -> [EKAlarm] {
        guard !mins.isEmpty else { return [] }
        guard let due, !dateOnly else { throw ToolError("alarms 是相对 due 的提前分钟数，需要带具体时间的 due") }
        return mins.map { EKAlarm(absoluteDate: due.addingTimeInterval(-Double($0) * 60)) }
    }

    /// 重复提醒被标完成时,EventKit 另存一条已完成的副本,原 id 顺延到下一次。
    private static func rolledOver(_ r: EKReminder) -> String {
        guard r.hasRecurrenceRules, !r.isCompleted else { return "" }
        let next = r.dueDateComponents.flatMap(EventKitCodec.string(from:)) ?? "下一次"
        return "（重复提醒：本次已记为完成，原 id 顺延到 \(next)）"
    }

    static func dueDate(_ r: EKReminder) -> Date? {
        r.dueDateComponents.flatMap(EventKitCodec.date(from:))
    }

    /// 未完成在前按到期升序(无到期排后),已完成按完成时间倒序。
    private static func order(_ x: EKReminder, _ y: EKReminder) -> Bool {
        if x.isCompleted != y.isCompleted { return !x.isCompleted }
        if x.isCompleted { return (x.completionDate ?? .distantPast) > (y.completionDate ?? .distantPast) }
        switch (dueDate(x), dueDate(y)) {
        case let (a?, b?): return a < b
        case (_?, nil): return true
        case (nil, _?): return false
        default: return (x.creationDate ?? .distantPast) < (y.creationDate ?? .distantPast)
        }
    }

    static func dto(_ r: EKReminder) -> ReminderDTO {
        var d = ReminderDTO(id: r.calendarItemIdentifier, title: r.title ?? "",
                            list: r.calendar?.title ?? "", listId: r.calendar?.calendarIdentifier ?? "",
                            completed: r.isCompleted)
        d.due = r.dueDateComponents.flatMap(EventKitCodec.string(from:))
        d.completedAt = r.isCompleted ? r.completionDate.map(EventKitCodec.iso) : nil
        d.priority = EventKitCodec.priorityName(r.priority)
        d.notes = EventKitCodec.clip(r.notes)
        d.url = r.url?.absoluteString
        d.recurrence = r.recurrenceRules?.first.map(EventKitCodec.recurrenceDTO)
        d.alarms = EventKitCodec.alarmDTOs(r.alarms)
        return d
    }
}
