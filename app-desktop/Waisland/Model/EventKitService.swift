import EventKit
import Foundation

/// 日历与提醒事项的唯一入口:EventKit 跑在带用途描述键的 GUI 进程里,TCC 授权才归因到 Waisland。
/// actor 串行化对 EKEventStore 的访问(模型会并行调多个工具)。
actor EventKitService {
    static let shared = EventKitService()
    let store = EKEventStore()

    struct Outcome {
        let ok: Bool
        let message: String
        static func fail(_ m: String) -> Outcome { Outcome(ok: false, message: m) }
        static func done(_ m: String) -> Outcome { Outcome(ok: true, message: m) }
    }

    /// 统一把 ToolError 折成失败结果。
    func run(_ body: () async throws -> String) async -> Outcome {
        do { return .done(try await body()) }
        catch let e as ToolError { return .fail(e.message) }
        catch { return .fail(error.localizedDescription) }
    }

    // MARK: - 授权
    // 设置 ▸ 权限 面板的「去授权」也复用这两个入口,让系统授权框由 app 自己弹出。

    func requestReminders() async -> Bool {
        await withCheckedContinuation { cont in
            store.requestFullAccessToReminders { granted, _ in cont.resume(returning: granted) }
        }
    }

    func requestEvents() async -> Bool {
        await withCheckedContinuation { cont in
            store.requestFullAccessToEvents { granted, _ in cont.resume(returning: granted) }
        }
    }

    func requireReminders() async throws {
        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess { return }
        guard await requestReminders() else {
            throw ToolError("未获授权访问「提醒事项」。请在 系统设置 ▸ 隐私与安全性 ▸ 提醒事项 中允许 WAI。")
        }
    }

    /// writeOnly:只建新日程时「仅添加」档也够用;读、改、删、指定日历都需要完全访问。
    func requireEvents(writeOnly: Bool = false) async throws {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess || (writeOnly && status == .writeOnly) { return }
        if await requestEvents() { return }
        if EKEventStore.authorizationStatus(for: .event) == .writeOnly {
            if writeOnly { return }
            throw ToolError("「日历」目前只授权了「仅添加」，读取或修改日程需要在 系统设置 ▸ 隐私与安全性 ▸ 日历 中把 WAI 改成「完全访问」。")
        }
        throw ToolError("未获授权访问「日历」。请在 系统设置 ▸ 隐私与安全性 ▸ 日历 中允许 WAI(完全访问)。")
    }

    // MARK: - 日历 / 提醒列表

    func listCalendars() async -> Outcome {
        await run {
            struct Payload: Encodable {
                var calendars: [CalendarDTO]?
                var calendarsError: String?
                var reminderLists: [CalendarDTO]?
                var reminderListsError: String?
            }
            var p = Payload()
            do {
                try await requireEvents()
                p.calendars = calendarDTOs(.event, default: store.defaultCalendarForNewEvents)
            } catch let e as ToolError { p.calendarsError = e.message }
            do {
                try await requireReminders()
                p.reminderLists = calendarDTOs(.reminder, default: store.defaultCalendarForNewReminders())
            } catch let e as ToolError { p.reminderListsError = e.message }
            return EventKitCodec.json(p)
        }
    }

    private func calendarDTOs(_ type: EKEntityType, default def: EKCalendar?) -> [CalendarDTO] {
        store.calendars(for: type).map { c in
            CalendarDTO(id: c.calendarIdentifier, title: c.title, source: c.source?.title ?? "",
                        writable: c.allowsContentModifications,
                        isDefault: c.calendarIdentifier == def?.calendarIdentifier ? true : nil)
        }
    }

    /// 按 id 或名称找日历/提醒列表;重名时优先可写的,仍有歧义就报出各自 id。
    func resolveCalendar(_ ref: String, _ type: EKEntityType, writable: Bool) throws -> EKCalendar {
        let all = store.calendars(for: type)
        let noun = type == .event ? "日历" : "提醒事项列表"
        if let byId = all.first(where: { $0.calendarIdentifier == ref }) {
            return try checkWritable(byId, noun, writable)
        }
        var hits = all.filter { $0.title == ref }
        if hits.isEmpty { hits = all.filter { $0.title.caseInsensitiveCompare(ref) == .orderedSame } }
        if hits.count > 1 {
            let w = hits.filter(\.allowsContentModifications)
            if w.count == 1 { hits = w }
        }
        guard let c = hits.first else {
            let names = all.map(\.title).joined(separator: "、")
            throw ToolError("没有名为「\(ref)」的\(noun)。可用的有：\(names.isEmpty ? "(无)" : names)")
        }
        guard hits.count == 1 else {
            let ids = hits.map { "\($0.title)(\($0.source?.title ?? "")): \($0.calendarIdentifier)" }.joined(separator: "；")
            throw ToolError("有多个名为「\(ref)」的\(noun)，请改用 id：\(ids)")
        }
        return try checkWritable(c, noun, writable)
    }

    private func checkWritable(_ c: EKCalendar, _ noun: String, _ writable: Bool) throws -> EKCalendar {
        guard !writable || c.allowsContentModifications else {
            throw ToolError("\(noun)「\(c.title)」是只读的(订阅或系统生成)，不能写入")
        }
        return c
    }

    func calendars(_ ref: String?, _ type: EKEntityType) throws -> [EKCalendar]? {
        guard let ref else { return nil }
        return [try resolveCalendar(ref, type, writable: false)]
    }
}
