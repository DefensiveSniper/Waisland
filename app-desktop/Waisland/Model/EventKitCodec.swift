import EventKit
import Foundation

/// 工具参数解析失败或目标不存在时抛出,message 原样回给模型。
struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// MCP 参数、GET 查询串、URL scheme 共用的宽松取值层。
/// 模型常把数组/对象序列化成字符串、把数字写成字符串,这里统一兜住;格式错一律报错,不静默忽略。
struct ToolArgs {
    let raw: [String: Any]
    init(_ raw: [String: Any]) { self.raw = raw }

    func has(_ k: String) -> Bool { raw[k] != nil && !(raw[k] is NSNull) }

    func string(_ k: String) -> String? {
        let v: String?
        switch raw[k] {
        case let s as String: v = s
        case let n as NSNumber: v = n.stringValue
        default: v = nil
        }
        let t = v?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty ?? true) ? nil : t
    }

    /// 更新类字段:未出现 → nil(不改);null / "" / "none" → .some(nil)(清空);否则 → 新值。
    func update(_ k: String) -> String?? {
        guard raw.keys.contains(k) else { return nil }
        guard let s = string(k), !["none", "null"].contains(s.lowercased()) else { return .some(nil) }
        return .some(s)
    }

    func bool(_ k: String) -> Bool? {
        switch raw[k] {
        case let b as Bool: return b
        case let s as String:
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        default: return nil
        }
    }

    func int(_ k: String) throws -> Int? {
        guard has(k) else { return nil }
        if let n = raw[k] as? Int { return n }
        if let s = string(k), let n = Int(s) { return n }
        throw ToolError("\(k) 应为整数")
    }

    func date(_ k: String) throws -> Date? {
        guard let s = string(k) else { return nil }
        guard let d = EventKitCodec.parseDate(s) else {
            throw ToolError("\(k) 时间格式不对：\(s)（用 2026-06-10T15:00，或只写日期 2026-06-10）")
        }
        return d
    }

    func isDateOnly(_ k: String) -> Bool { string(k).map(EventKitCodec.isDateOnly) ?? false }

    /// 区间终点:只写日期时包含当天(取次日 0 点)。
    func rangeEnd(_ k: String) throws -> Date? {
        guard let d = try date(k) else { return nil }
        return isDateOnly(k) ? Calendar.current.date(byAdding: .day, value: 1, to: d) : d
    }

    func list(_ k: String) throws -> [Any]? {
        guard has(k) else { return nil }
        if let a = raw[k] as? [Any] { return a }
        if let s = raw[k] as? String {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("["), let a = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [Any] { return a }
            return t.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if raw[k] is NSNumber { return [raw[k]!] }
        throw ToolError("\(k) 应为数组")
    }

    func strings(_ k: String) throws -> [String]? {
        try list(k)?.compactMap { v -> String? in
            if let s = v as? String { return s.trimmingCharacters(in: .whitespaces) }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }.filter { !$0.isEmpty }
    }

    func ints(_ k: String) throws -> [Int]? {
        try list(k)?.map { v in
            if let n = v as? Int { return n }
            if let s = v as? String, let n = Int(s.trimmingCharacters(in: .whitespaces)) { return n }
            throw ToolError("\(k) 里的每一项都应为整数")
        }
    }

    func object(_ k: String) throws -> [String: Any]? {
        guard has(k) else { return nil }
        if let o = raw[k] as? [String: Any] { return o }
        if let s = raw[k] as? String,
           let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] { return o }
        throw ToolError("\(k) 应为对象")
    }
}

// MARK: - 输出结构(下划线键名,可选字段缺省即省略)

struct CalendarDTO: Encodable {
    let id: String
    let title: String
    let source: String
    let writable: Bool
    var isDefault: Bool?
}

struct RecurrenceDTO: Encodable, Equatable {
    let frequency: String
    var interval: Int?
    var daysOfWeek: [String]?
    var daysOfMonth: [Int]?
    var months: [Int]?
    var until: String?
    var count: Int?
}

/// 提醒时间:数字 = 提前多少分钟,字符串 = 绝对时刻。
enum AlarmDTO: Encodable, Equatable {
    case minutesBefore(Int)
    case at(String)
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .minutesBefore(let m): try c.encode(m)
        case .at(let s): try c.encode(s)
        }
    }
}

struct AttendeeDTO: Encodable {
    var name: String?
    var email: String?
    let status: String
}

struct EventDTO: Encodable {
    let id: String
    let title: String
    let start: String
    let end: String
    let allDay: Bool
    let calendar: String
    let calendarId: String
    var location: String?
    var notes: String?
    var url: String?
    var recurrence: RecurrenceDTO?
    var alarms: [AlarmDTO]?
    var organizer: String?
    var attendees: [AttendeeDTO]?
    var status: String?
}

struct ReminderDTO: Encodable {
    let id: String
    let title: String
    let list: String
    let listId: String
    var due: String?
    let completed: Bool
    var completedAt: String?
    var priority: String?
    var notes: String?
    var url: String?
    var recurrence: RecurrenceDTO?
    var alarms: [AlarmDTO]?
}

// MARK: - 编解码

enum EventKitCodec {

    // MARK: 时间

    private static let isoFmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func localFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = format
        return f
    }

    private static let looseFormats = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
                                       "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"]

    /// 完整 ISO8601,或本地时间 `yyyy-MM-dd'T'HH:mm` / `yyyy-MM-dd HH:mm` / `yyyy-MM-dd`。
    static func parseDate(_ s: String) -> Date? {
        // 表单编码会把空格变成 '+',URLComponents 不还原;日期参数里 '+' 只可能是这个来源
        let base = s.trimmingCharacters(in: .whitespaces)
        for c in [base, base.replacingOccurrences(of: "+", with: " ")] {
            if let d = isoFmt.date(from: c) { return d }
            for fmt in looseFormats {
                if let d = localFormatter(fmt).date(from: c) { return d }
            }
        }
        return nil
    }

    static func isDateOnly(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespaces).range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    static func iso(_ d: Date) -> String { localFormatter("yyyy-MM-dd'T'HH:mm").string(from: d) }
    static func day(_ d: Date) -> String { localFormatter("yyyy-MM-dd").string(from: d) }

    static func human(_ d: Date, dateOnly: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = dateOnly ? "M月d日" : "M月d日 HH:mm"
        return f.string(from: d)
    }

    /// 日期分量 → Date:分量自带时区(其他客户端常写 UTC)时按它换算,否则按本地。
    static func date(from comps: DateComponents) -> Date? {
        var cal = Calendar.current
        if let tz = comps.timeZone { cal.timeZone = tz }
        return cal.date(from: comps)
    }

    /// 提醒的日期分量 → 输出串:没有小时分量的是「只有日期」的提醒。
    static func string(from comps: DateComponents) -> String? {
        guard let d = date(from: comps) else { return nil }
        return comps.hour == nil ? day(d) : iso(d)
    }

    static func components(_ d: Date, dateOnly: Bool) -> DateComponents {
        Calendar.current.dateComponents(dateOnly ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute], from: d)
    }

    // MARK: 优先级

    static func priority(from s: String) throws -> Int {
        switch s.lowercased() {
        case "high", "高": return 1
        case "medium", "中": return 5
        case "low", "低": return 9
        case "none", "无": return 0
        default: throw ToolError("priority 只能是 high / medium / low / none")
        }
    }

    static func priorityName(_ p: Int) -> String? {
        switch p {
        case 1...4: return "high"
        case 5: return "medium"
        case 6...9: return "low"
        default: return nil
        }
    }

    // MARK: 重复规则

    private static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    static func weekday(_ s: String) throws -> EKRecurrenceDayOfWeek {
        let t = s.lowercased().trimmingCharacters(in: .whitespaces)
        guard let m = t.range(of: #"^(-?\d+)?([a-z]+)$"#, options: .regularExpression), m == t.startIndex..<t.endIndex,
              let nameStart = t.firstIndex(where: { $0.isLetter }),
              let idx = weekdayNames.firstIndex(of: String(t[nameStart...].prefix(3))),
              let wd = EKWeekday(rawValue: idx + 1) else {
            throw ToolError("days_of_week 里的「\(s)」无法识别(用 mon…sun,每月第几个用 2tue / -1fri)")
        }
        let num = Int(t[..<nameStart]) ?? 0
        return num == 0 ? EKRecurrenceDayOfWeek(wd) : EKRecurrenceDayOfWeek(wd, weekNumber: num)
    }

    static func weekdayString(_ d: EKRecurrenceDayOfWeek) -> String {
        let name = weekdayNames[(d.dayOfTheWeek.rawValue - 1) % 7]
        return d.weekNumber == 0 ? name : "\(d.weekNumber)\(name)"
    }

    /// 返回 nil 表示取消重复(frequency = none)。
    static func recurrenceRule(_ obj: [String: Any]) throws -> EKRecurrenceRule? {
        let a = ToolArgs(obj)
        let freq: EKRecurrenceFrequency
        switch a.string("frequency")?.lowercased() {
        case "daily": freq = .daily
        case "weekly": freq = .weekly
        case "monthly": freq = .monthly
        case "yearly": freq = .yearly
        case "none": return nil
        default: throw ToolError("recurrence.frequency 只能是 daily / weekly / monthly / yearly / none")
        }
        let interval = try a.int("interval") ?? 1
        guard interval >= 1 else { throw ToolError("recurrence.interval 至少为 1") }

        let days = try a.strings("days_of_week")?.map(weekday)
        if let days {
            guard freq != .daily else { throw ToolError("daily 重复不能指定 days_of_week") }
            if freq == .weekly, days.contains(where: { $0.weekNumber != 0 }) {
                throw ToolError("weekly 重复的 days_of_week 不能带序号(序号只用于 monthly / yearly)")
            }
        }
        let monthDays = try a.ints("days_of_month")
        if let monthDays {
            guard freq == .monthly else { throw ToolError("days_of_month 只用于 monthly") }
            guard monthDays.allSatisfy({ (1...31).contains($0) || (-31...(-1)).contains($0) }) else {
                throw ToolError("days_of_month 取 1–31,或 -1 表示最后一天")
            }
        }
        let months = try a.ints("months")
        if let months {
            guard freq == .yearly else { throw ToolError("months 只用于 yearly") }
            guard months.allSatisfy({ (1...12).contains($0) }) else { throw ToolError("months 取 1–12") }
        }

        var end: EKRecurrenceEnd?
        let count = try a.int("count")
        if let untilStr = a.string("until") {
            guard count == nil else { throw ToolError("until 与 count 只能二选一") }
            guard let d = parseDate(untilStr) else { throw ToolError("recurrence.until 日期格式不对：\(untilStr)") }
            // 只写日期时含当天
            let endDate = isDateOnly(untilStr) ? Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: d)! : d
            end = EKRecurrenceEnd(end: endDate)
        } else if let count {
            guard count >= 1 else { throw ToolError("recurrence.count 至少为 1") }
            end = EKRecurrenceEnd(occurrenceCount: count)
        }
        return EKRecurrenceRule(recurrenceWith: freq, interval: interval,
                                daysOfTheWeek: days, daysOfTheMonth: monthDays.map { $0.map(NSNumber.init) },
                                monthsOfTheYear: months.map { $0.map(NSNumber.init) },
                                weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil, end: end)
    }

    static func recurrenceDTO(_ r: EKRecurrenceRule) -> RecurrenceDTO {
        let freq: String
        switch r.frequency {
        case .daily: freq = "daily"
        case .weekly: freq = "weekly"
        case .monthly: freq = "monthly"
        case .yearly: freq = "yearly"
        @unknown default: freq = "unknown"
        }
        var dto = RecurrenceDTO(frequency: freq)
        if r.interval > 1 { dto.interval = r.interval }
        if let d = r.daysOfTheWeek, !d.isEmpty { dto.daysOfWeek = d.map(weekdayString) }
        if let d = r.daysOfTheMonth, !d.isEmpty { dto.daysOfMonth = d.map(\.intValue) }
        if let m = r.monthsOfTheYear, !m.isEmpty { dto.months = m.map(\.intValue) }
        if let end = r.recurrenceEnd {
            if let d = end.endDate { dto.until = day(d) } else if end.occurrenceCount > 0 { dto.count = end.occurrenceCount }
        }
        return dto
    }

    // MARK: 输出

    static func alarmDTOs(_ alarms: [EKAlarm]?) -> [AlarmDTO]? {
        guard let alarms, !alarms.isEmpty else { return nil }
        return alarms.map { a in
            if let d = a.absoluteDate { return .at(iso(d)) }
            return .minutesBefore(Int((-a.relativeOffset / 60).rounded()))
        }
    }

    static func clip(_ s: String?, _ limit: Int = 800) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    static func json<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.keyEncodingStrategy = .convertToSnakeCase
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
