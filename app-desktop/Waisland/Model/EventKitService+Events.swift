import EventKit
import Foundation

/// 日历日程的查、增、改、删。日程 id 用 calendarItemIdentifier;重复日程各次共用同一 id,
/// 用 occurrence(那一次的 start)区分。
extension EventKitService {

    func listEvents(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireEvents()
            let start = try a.date("start") ?? Calendar.current.startOfDay(for: Date())
            let end = try a.rangeEnd("end") ?? Calendar.current.date(byAdding: .day, value: 7, to: start)!
            guard end > start else { throw ToolError("end 必须晚于 start") }
            // EventKit 对超过 4 年的区间会静默截断
            guard end.timeIntervalSince(start) <= 4 * 366 * 86400 else { throw ToolError("查询区间最多 4 年") }
            let limit = min(max(try a.int("limit") ?? 100, 1), 500)
            let query = a.string("query")?.lowercased()

            store.refreshSourcesIfNecessary()
            let pred = store.predicateForEvents(withStart: start, end: end, calendars: try calendars(a.string("calendar"), .event))
            var events = store.events(matching: pred).sorted { $0.compareStartDate(with: $1) == .orderedAscending }
            if let query {
                events = events.filter { e in
                    [e.title, e.location, e.notes].contains { ($0 ?? "").lowercased().contains(query) }
                }
            }
            struct Payload: Encodable {
                let timezone: String
                let start: String
                let end: String
                let count: Int
                var truncated: Bool?
                let events: [EventDTO]
            }
            return EventKitCodec.json(Payload(
                timezone: TimeZone.current.identifier, start: EventKitCodec.iso(start), end: EventKitCodec.iso(end),
                count: events.count, truncated: events.count > limit ? true : nil,
                events: events.prefix(limit).map(Self.dto)))
        }
    }

    func addEvent(_ a: ToolArgs) async -> Outcome {
        await run {
            let calRef = a.string("calendar")
            try await requireEvents(writeOnly: calRef == nil)
            guard let title = a.string("title") else { throw ToolError("缺少 title") }
            guard let start = try a.date("start") else { throw ToolError("缺少 start（如 2026-06-10T15:00，全天日程写 2026-06-10）") }
            let allDay = a.bool("all_day") ?? (a.isDateOnly("start") && (a.string("end") == nil || a.isDateOnly("end")))

            let e = EKEvent(eventStore: store)
            e.title = title
            e.calendar = try calRef.map { try resolveCalendar($0, .event, writable: true) } ?? store.defaultCalendarForNewEvents
            guard e.calendar != nil else { throw ToolError("没有可写入的日历") }
            try setTimes(e, start: start, end: try a.date("end"), allDay: allDay)
            e.location = a.string("location")
            e.notes = a.string("notes")
            e.url = a.string("url").flatMap(URL.init(string:))
            if let mins = try a.ints("alarms") { e.alarms = mins.map { EKAlarm(relativeOffset: -Double($0) * 60) } }
            if let r = try a.object("recurrence"), let rule = try EventKitCodec.recurrenceRule(r) { e.recurrenceRules = [rule] }

            try store.save(e, span: .thisEvent, commit: true)
            return "已添加日程「\(title)」：\(Self.when(e))，日历「\(e.calendar.title)」。\n" + EventKitCodec.json(Self.dto(e))
        }
    }

    func updateEvent(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireEvents()
            let (e, span) = try findEvent(a)

            if let t = a.string("title") { e.title = t }
            if let ref = a.string("calendar") { e.calendar = try resolveCalendar(ref, .event, writable: true) }
            let newStart = try a.date("start")
            let newEnd = try a.date("end")
            let allDay = a.bool("all_day") ?? (newStart != nil ? a.isDateOnly("start") && (newEnd == nil || a.isDateOnly("end")) : e.isAllDay)
            if newStart != nil || newEnd != nil || allDay != e.isAllDay {
                let start = newStart ?? e.startDate!
                // 只改开始时间时保持原时长
                let end = newEnd ?? (newStart != nil && allDay == e.isAllDay ? start.addingTimeInterval(e.endDate.timeIntervalSince(e.startDate)) : nil)
                try setTimes(e, start: start, end: end, allDay: allDay)
            }
            if let v = a.update("location") { e.location = v }
            if let v = a.update("notes") { e.notes = v }
            if let v = a.update("url") { e.url = v.flatMap(URL.init(string:)) }
            if let mins = try a.ints("alarms") { e.alarms = mins.map { EKAlarm(relativeOffset: -Double($0) * 60) } }
            if let r = try a.object("recurrence") {
                e.recurrenceRules = try EventKitCodec.recurrenceRule(r).map { [$0] } ?? []
            }

            try store.save(e, span: span, commit: true)
            return "已更新日程「\(e.title ?? "")」：\(Self.when(e))。\n" + EventKitCodec.json(Self.dto(e))
        }
    }

    func deleteEvent(_ a: ToolArgs) async -> Outcome {
        await run {
            try await requireEvents()
            let (e, span) = try findEvent(a)
            let desc = "「\(e.title ?? "")」(\(Self.when(e)))"
            try store.remove(e, span: span, commit: true)
            return span == .futureEvents ? "已删除重复日程\(desc)及之后的各次。" : "已删除日程\(desc)。"
        }
    }

    // MARK: - 内部

    /// 解析 event_id + occurrence + span。重复日程不给 occurrence 时必须明确 span=all,避免误改第一次。
    private func findEvent(_ a: ToolArgs) throws -> (EKEvent, EKSpan) {
        guard let id = a.string("event_id") else { throw ToolError("缺少 event_id（先用 list_events 查到）") }
        let spanArg = a.string("span")?.lowercased() ?? "this"
        guard ["this", "future", "all"].contains(spanArg) else { throw ToolError("span 只能是 this / future / all") }

        if let occ = try a.date("occurrence"), spanArg != "all" {
            let pred = store.predicateForEvents(withStart: occ.addingTimeInterval(-86400), end: occ.addingTimeInterval(86400), calendars: nil)
            let hit = store.events(matching: pred)
                .filter { $0.calendarItemIdentifier == id || $0.eventIdentifier == id }
                .min { abs($0.startDate.timeIntervalSince(occ)) < abs($1.startDate.timeIntervalSince(occ)) }
            guard let hit, abs(hit.startDate.timeIntervalSince(occ)) < 60 else {
                throw ToolError("在 \(EventKitCodec.iso(occ)) 找不到这条日程的那一次，请用 list_events 返回的 start 作为 occurrence")
            }
            return (hit, spanArg == "future" ? .futureEvents : .thisEvent)
        }

        guard let e = (store.calendarItem(withIdentifier: id) as? EKEvent) ?? store.event(withIdentifier: id) else {
            throw ToolError("找不到日程 \(id)（可能已被删除，请重新 list_events）")
        }
        guard e.hasRecurrenceRules || e.isDetached else {
            return (e, .thisEvent)
        }
        switch spanArg {
        case "all":
            // event(withIdentifier:) 返回重复日程的第一次,配 futureEvents 即整个系列
            return (store.event(withIdentifier: e.eventIdentifier) ?? e, .futureEvents)
        default:
            throw ToolError("这是重复日程：只改其中一次请传 occurrence（list_events 返回的该次 start），改这次及以后传 occurrence + span=\"future\"，改整个系列传 span=\"all\"")
        }
    }

    private func setTimes(_ e: EKEvent, start: Date, end: Date?, allDay: Bool) throws {
        let cal = Calendar.current
        if allDay {
            let s = cal.startOfDay(for: start)
            let lastDay = cal.startOfDay(for: end ?? s)
            guard lastDay >= s else { throw ToolError("end 不能早于 start") }
            e.isAllDay = true
            e.startDate = s
            e.endDate = lastDay
        } else {
            let fin = end ?? start.addingTimeInterval(3600)
            guard fin > start else { throw ToolError("end 必须晚于 start") }
            e.isAllDay = false
            e.startDate = start
            e.endDate = fin
        }
    }

    static func when(_ e: EKEvent) -> String {
        if e.isAllDay {
            let s = EventKitCodec.human(e.startDate, dateOnly: true)
            let last = EventKitCodec.human(e.endDate.addingTimeInterval(-1), dateOnly: true)
            return s == last ? "\(s) 全天" : "\(s)–\(last) 全天"
        }
        let endFmt = Calendar.current.isDate(e.startDate, inSameDayAs: e.endDate)
            ? EventKitCodec.iso(e.endDate).suffix(5).description : EventKitCodec.human(e.endDate)
        return "\(EventKitCodec.human(e.startDate))–\(endFmt)"
    }

    static func dto(_ e: EKEvent) -> EventDTO {
        let fmt: (Date) -> String = e.isAllDay ? EventKitCodec.day : EventKitCodec.iso
        var d = EventDTO(
            id: e.calendarItemIdentifier, title: e.title ?? "",
            start: fmt(e.startDate),
            // 全天日程的 endDate 落在末日 23:59:59 或次日 0 点,减一秒统一成「含末日」
            end: fmt(e.isAllDay ? e.endDate.addingTimeInterval(-1) : e.endDate),
            allDay: e.isAllDay, calendar: e.calendar?.title ?? "", calendarId: e.calendar?.calendarIdentifier ?? "")
        d.location = EventKitCodec.clip(e.location, 200)
        d.notes = EventKitCodec.clip(e.notes)
        d.url = e.url?.absoluteString
        d.recurrence = e.recurrenceRules?.first.map(EventKitCodec.recurrenceDTO)
        d.alarms = EventKitCodec.alarmDTOs(e.alarms)
        d.organizer = e.organizer?.name
        if let att = e.attendees, !att.isEmpty {
            d.attendees = att.prefix(30).map { p in
                AttendeeDTO(name: p.name, email: p.url.absoluteString.hasPrefix("mailto:") ? String(p.url.absoluteString.dropFirst(7)) : nil,
                            status: participantStatus(p.participantStatus))
            }
        }
        switch e.status {
        case .canceled: d.status = "canceled"
        case .tentative: d.status = "tentative"
        default: break
        }
        return d
    }

    private static func participantStatus(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .pending: return "pending"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in_process"
        default: return "unknown"
        }
    }
}
