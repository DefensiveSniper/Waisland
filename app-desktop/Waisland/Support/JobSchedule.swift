import Foundation

// MARK: - 调度规则与约束（与内核 ~/.wai/jobs/jobs.json 共享同一份格式）
//
// 校验规则与内核 `island_jobs.rs` 一致,两侧的测试跑同一份用例
// `wai/core/src/tools/handlers/island_specs/jobs_cases.json`;改规则先改用例。

extension Calendar {
    /// 任务的日期都按公历写,不跟系统历法走。
    static var jobs: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

/// 单日活跃时段:只在 [start, end) 内触发,可跨午夜。
struct JobActiveHours: Codable, Equatable, Sendable {
    var start: String
    var end: String

    /// 起止的分钟数;格式不对为 nil
    var bounds: (start: Int, end: Int)? {
        guard let (sh, sm) = JobSchedule.parseClock(start), let (eh, em) = JobSchedule.parseClock(end) else { return nil }
        return (sh * 60 + sm, eh * 60 + em)
    }

    func contains(minute: Int) -> Bool {
        guard let (start, end) = bounds else { return true }
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    var validationError: String? {
        guard JobSchedule.parseClock(start) != nil else { return "时段的开始时间格式应为 HH:MM" }
        guard JobSchedule.parseClock(end) != nil else { return "时段的结束时间格式应为 HH:MM" }
        if let (start, end) = bounds, start == end { return "时段的开始与结束不能相同" }
        return nil
    }
}

/// 第二层：例外与边界约束。对所有会自动触发的节奏一视同仁，写了就生效。
struct JobConstraints: Codable, Equatable, Sendable {
    /// 不执行的日期：支持单日 `"YYYY-MM-DD"` 或区间 `"YYYY-MM-DD..YYYY-MM-DD"`。
    var excludeDates: [String] = []
    /// 不执行的星期（ISO 1=周一 ... 7=周日）。
    var excludeWeekdays: [Int] = []
    /// 每日仅在该时段内触发。
    var activeHours: JobActiveHours?
    /// 生效起始日期 `"YYYY-MM-DD"`（含当天）。
    var startDate: String?
    /// 生效截止日期 `"YYYY-MM-DD"`（含当天）。
    var endDate: String?
    /// 是否忽略全局静默时段。
    var ignoreQuietHours: Bool = false

    enum CodingKeys: String, CodingKey {
        case excludeDates, excludeWeekdays, activeHours, startDate, endDate, ignoreQuietHours
    }

    init(excludeDates: [String] = [], excludeWeekdays: [Int] = [], activeHours: JobActiveHours? = nil,
         startDate: String? = nil, endDate: String? = nil, ignoreQuietHours: Bool = false) {
        self.excludeDates = excludeDates
        self.excludeWeekdays = excludeWeekdays
        self.activeHours = activeHours
        self.startDate = startDate
        self.endDate = endDate
        self.ignoreQuietHours = ignoreQuietHours
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        excludeDates = try c.decodeIfPresent([String].self, forKey: .excludeDates) ?? []
        excludeWeekdays = Array(Set(try c.decodeIfPresent([Int].self, forKey: .excludeWeekdays) ?? [])).sorted()
        activeHours = try c.decodeIfPresent(JobActiveHours.self, forKey: .activeHours)
        startDate = try c.decodeIfPresent(String.self, forKey: .startDate)
        endDate = try c.decodeIfPresent(String.self, forKey: .endDate)
        ignoreQuietHours = try c.decodeIfPresent(Bool.self, forKey: .ignoreQuietHours) ?? false
        if let error = validationError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: error))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !excludeDates.isEmpty { try c.encode(excludeDates, forKey: .excludeDates) }
        if !excludeWeekdays.isEmpty { try c.encode(excludeWeekdays, forKey: .excludeWeekdays) }
        try c.encodeIfPresent(activeHours, forKey: .activeHours)
        try c.encodeIfPresent(startDate, forKey: .startDate)
        try c.encodeIfPresent(endDate, forKey: .endDate)
        if ignoreQuietHours { try c.encode(true, forKey: .ignoreQuietHours) }
    }

    var isEmpty: Bool { self == JobConstraints() }

    /// 去掉已经过去的排除日期:它们不再起作用,留着只会让「例外 N」越来越大。
    func pruned(now: Date = Date(), calendar: Calendar = .jobs) -> JobConstraints {
        let today = JobSchedule.formatYMD(now, calendar: calendar)
        var out = self
        out.excludeDates.removeAll { (JobSchedule.parseDateRange($0)?.end ?? $0) < today }
        return out
    }

    /// 现在还起作用的例外条数（列表徽标与编辑器摘要）。
    func effectiveCount(for schedule: JobSchedule, now: Date = Date(), calendar: Calendar = .jobs) -> Int {
        if schedule.isManual { return 0 }
        var count = pruned(now: now, calendar: calendar).excludeDates.count
        if startDate != nil || endDate != nil { count += 1 }
        if !excludeWeekdays.isEmpty { count += 1 }
        if activeHours != nil { count += 1 }
        if ignoreQuietHours { count += 1 }
        return count
    }

    func allowsDate(_ date: Date, calendar: Calendar = .jobs) -> Bool {
        let day = JobSchedule.formatYMD(date, calendar: calendar)
        if let startDate, day < startDate { return false }
        if let endDate, day > endDate { return false }
        if excludeWeekdays.contains(JobSchedule.isoWeekday(date, calendar: calendar)) { return false }
        return !excludes(day)
    }

    /// 某一天(`YYYY-MM-DD`)是不是写在不执行的日期里。
    func excludes(_ day: String) -> Bool {
        excludeDates.contains { token in
            if let range = JobSchedule.parseDateRange(token) { return day >= range.start && day <= range.end }
            return day == token
        }
    }

    func allowsMoment(_ date: Date, calendar: Calendar = .jobs) -> Bool {
        guard allowsDate(date, calendar: calendar) else { return false }
        return activeHours?.contains(minute: JobSchedule.minuteOfDay(date, calendar: calendar)) ?? true
    }

    var validationError: String? {
        for token in excludeDates where !JobSchedule.validateExcludeDateToken(token) {
            return "不执行的日期格式有误：\(token)"
        }
        if excludeWeekdays.contains(where: { !(1...7).contains($0) }) { return "不执行的星期必须在 1~7 之间" }
        if Set(excludeWeekdays).count == 7 { return "不能把一周七天全排除" }
        if let startDate, JobSchedule.parseYMD(startDate) == nil { return "开始日期格式有误：\(startDate)" }
        if let endDate, JobSchedule.parseYMD(endDate) == nil { return "截止日期格式有误：\(endDate)" }
        if let startDate, let endDate, startDate > endDate { return "截止日期不能早于开始日期" }
        return activeHours?.validationError
    }
}

/// 第一层：触发规则（决定什么时候该跑）。
enum JobSchedule: Codable, Equatable, Sendable {
    case manual
    case interval(everyMinutes: Int)
    case daily(times: [String])
    case weekly(weekdays: [Int], times: [String])
    case monthly(days: [Int], times: [String])
    case once(at: String)
    case cron(expr: String)

    enum CodingKeys: String, CodingKey {
        case kind, everyMinutes, times, weekdays, days, at, expr
    }

    /// 间隔的分钟数:最短 5 分钟,最长一年
    static let intervalRange = 5...525_600

    var isOnce: Bool {
        if case .once = self { return true }
        return false
    }

    var isManual: Bool {
        if case .manual = self { return true }
        return false
    }

    var isRecurring: Bool { !isOnce && !isManual }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "manual":
            self = .manual
        case "interval":
            let mins = try c.decode(Int.self, forKey: .everyMinutes)
            guard Self.intervalRange.contains(mins) else {
                throw DecodingError.dataCorruptedError(forKey: .everyMinutes, in: c,
                                                       debugDescription: "everyMinutes 超出范围")
            }
            self = .interval(everyMinutes: mins)
        case "daily":
            let rawTimes = try c.decode([String].self, forKey: .times)
            let times = try Self.decodeNormalizedTimes(rawTimes, in: c, forKey: .times)
            self = .daily(times: times)
        case "weekly":
            let rawDays = try c.decode([Int].self, forKey: .weekdays)
            guard !rawDays.isEmpty, rawDays.allSatisfy({ (1...7).contains($0) }) else {
                throw DecodingError.dataCorruptedError(forKey: .weekdays, in: c,
                                                       debugDescription: "weekdays 必须为 1~7 非空数组")
            }
            let rawTimes = try c.decode([String].self, forKey: .times)
            let times = try Self.decodeNormalizedTimes(rawTimes, in: c, forKey: .times)
            self = .weekly(weekdays: Array(Set(rawDays)).sorted(), times: times)
        case "monthly":
            let rawDays = try c.decode([Int].self, forKey: .days)
            guard !rawDays.isEmpty, rawDays.allSatisfy({ (1...31).contains($0) || $0 == -1 }) else {
                throw DecodingError.dataCorruptedError(forKey: .days, in: c,
                                                       debugDescription: "days 必须为 1~31 或 -1 的非空数组")
            }
            let rawTimes = try c.decode([String].self, forKey: .times)
            let times = try Self.decodeNormalizedTimes(rawTimes, in: c, forKey: .times)
            self = .monthly(days: Self.sortMonthDays(rawDays), times: times)
        case "once":
            let at = try c.decode(String.self, forKey: .at)
            guard Self.normalizeLocalDateTime(at) != nil else {
                throw DecodingError.dataCorruptedError(forKey: .at, in: c,
                                                       debugDescription: "once.at 格式有误: \(at)")
            }
            self = .once(at: Self.normalizeLocalDateTime(at) ?? at)
        case "cron":
            let expr = try c.decode(String.self, forKey: .expr)
            if case .failure(let err) = CronExpression.parse(expr) {
                throw DecodingError.dataCorruptedError(forKey: .expr, in: c, debugDescription: err.message)
            }
            self = .cron(expr: expr.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c,
                                                   debugDescription: "未知调度类型: \(kind)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .manual:
            try c.encode("manual", forKey: .kind)
        case .interval(let m):
            try c.encode("interval", forKey: .kind)
            try c.encode(m, forKey: .everyMinutes)
        case .daily(let times):
            try c.encode("daily", forKey: .kind)
            try c.encode(Self.normalizeTimes(times) ?? times, forKey: .times)
        case .weekly(let weekdays, let times):
            try c.encode("weekly", forKey: .kind)
            try c.encode(Array(Set(weekdays)).sorted(), forKey: .weekdays)
            try c.encode(Self.normalizeTimes(times) ?? times, forKey: .times)
        case .monthly(let days, let times):
            try c.encode("monthly", forKey: .kind)
            try c.encode(Self.sortMonthDays(days), forKey: .days)
            try c.encode(Self.normalizeTimes(times) ?? times, forKey: .times)
        case .once(let at):
            try c.encode("once", forKey: .kind)
            try c.encode(Self.normalizeLocalDateTime(at) ?? at, forKey: .at)
        case .cron(let expr):
            try c.encode("cron", forKey: .kind)
            try c.encode(expr.trimmingCharacters(in: .whitespacesAndNewlines), forKey: .expr)
        }
    }

    /// 人类可读的节奏标签（列表中 `JobChip` 与 `jobs_list` 共用）。
    var label: String {
        switch self {
        case .manual:
            return "仅手动"
        case .interval(let m):
            guard m > 0 else { return "仅手动" }
            return m % 60 == 0 ? "每 \(m / 60) 小时" : "每 \(m) 分钟"
        case .daily(let times):
            return "每天 " + Self.displayTimes(times)
        case .weekly(let weekdays, let times):
            let sorted = Array(Set(weekdays)).sorted()
            let wLabel: String
            if sorted == [1, 2, 3, 4, 5] {
                wLabel = "工作日"
            } else if sorted == [6, 7] {
                wLabel = "周末"
            } else {
                wLabel = "每周" + sorted.map(Self.shortWeekdayName).joined()
            }
            return "\(wLabel) \(Self.displayTimes(times))"
        case .monthly(let days, let times):
            return "每月 \(Self.monthDayLabels(days).joined(separator: "、")) \(Self.displayTimes(times))"
        case .once(let at):
            if let (ymdPart, hmPart) = Self.splitLocalDateTime(at),
               let (_, m, d) = Self.parseYMD(ymdPart),
               let (hh, mm) = Self.parseClock(hmPart) {
                return String(format: "%02d/%02d %02d:%02d 单次", m, d, hh, mm)
            }
            return "\(at) 单次"
        case .cron(let expr):
            return expr.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    func validationError(requireFutureOnce: Bool = false, now: Date = Date(),
                         calendar: Calendar = .jobs) -> String? {
        switch self {
        case .manual:
            return nil
        case .interval(let m):
            return m < 5 ? "间隔至少 5 分钟" : Self.intervalRange.contains(m) ? nil : "间隔最长一年"
        case .daily(let times):
            return Self.validateTimes(times)
        case .weekly(let weekdays, let times):
            if weekdays.isEmpty || weekdays.contains(where: { !(1...7).contains($0) }) {
                return "请至少选择一天星期"
            }
            return Self.validateTimes(times)
        case .monthly(let days, let times):
            if days.isEmpty || days.contains(where: { !((1...31).contains($0) || $0 == -1) }) {
                return "请至少选择一个日期"
            }
            return Self.validateTimes(times)
        case .once(let at):
            guard let target = Self.parseLocalDateTime(at, calendar: calendar) else {
                return "日期或时刻格式有误"
            }
            if requireFutureOnce && target <= now {
                return "指定时间不能早于当前时刻"
            }
            return nil
        case .cron(let expr):
            if case .failure(let err) = CronExpression.parse(expr) {
                return err.message
            }
            return nil
        }
    }

    // MARK: - 解析与格式化辅助

    static func shortWeekdayName(_ iso: Int) -> String {
        switch iso {
        case 1: return "一"
        case 2: return "二"
        case 3: return "三"
        case 4: return "四"
        case 5: return "五"
        case 6: return "六"
        case 7: return "日"
        default: return ""
        }
    }

    static func sortMonthDays(_ days: [Int]) -> [Int] {
        let unique = Set(days)
        var pos = unique.filter { (1...31).contains($0) }.sorted()
        if unique.contains(-1) { pos.append(-1) }
        return pos
    }

    /// 每月的日子按连着的几天合并;最后一天单独一段。
    static func monthDayRuns(_ days: [Int]) -> [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        for day in sortMonthDays(days) where day > 0 {
            if let last = runs.last, last.upperBound == day - 1 {
                runs[runs.count - 1] = last.lowerBound...day
            } else {
                runs.append(day...day)
            }
        }
        return runs
    }

    static func monthDayLabel(_ run: ClosedRange<Int>) -> String {
        run.count == 1 ? "\(run.lowerBound) 日" : "\(run.lowerBound) 到 \(run.upperBound) 日"
    }

    static func monthDayLabels(_ days: [Int]) -> [String] {
        monthDayRuns(days).map(monthDayLabel) + (days.contains(-1) ? ["最后一天"] : [])
    }

    private static func displayTimes(_ times: [String]) -> String {
        (normalizeTimes(times) ?? times).joined(separator: "、")
    }

    static func normalizeTimes(_ raw: [String]) -> [String]? {
        guard !raw.isEmpty else { return nil }
        var set = Set<String>()
        for item in raw {
            guard let (h, m) = parseClock(item) else { return nil }
            set.insert(formatClock(h, m))
        }
        guard (1...8).contains(set.count) else { return nil }
        return set.sorted()
    }

    private static func validateTimes(_ times: [String]) -> String? {
        guard !times.isEmpty else { return "请至少设置一个时刻" }
        guard times.count <= 8 else { return "单日最多设置 8 个时刻" }
        for item in times where parseClock(item) == nil {
            return "时刻格式有误：\(item)"
        }
        return nil
    }

    private static func decodeNormalizedTimes(_ raw: [String],
                                              in container: KeyedDecodingContainer<CodingKeys>,
                                              forKey key: CodingKeys) throws -> [String] {
        guard let normalized = normalizeTimes(raw) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container,
                                                   debugDescription: "times 必须包含 1~8 个 HH:MM 时刻")
        }
        return normalized
    }

    static func formatClock(_ hour: Int, _ minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    static func parseClock(_ text: String) -> (Int, Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              (1...2).contains(parts[0].count), parts[1].count == 2,
              parts[0].allSatisfy(\.isASCII), parts[0].allSatisfy(\.isNumber),
              parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber),
              let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m)
        else { return nil }
        return (h, m)
    }

    static func parseYMD(_ text: String) -> (Int, Int, Int)? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1970...2100).contains(y), (1...12).contains(m), (1...31).contains(d)
        else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d; comps.hour = 12
        guard let date = cal.date(from: comps),
              cal.component(.year, from: date) == y,
              cal.component(.month, from: date) == m,
              cal.component(.day, from: date) == d
        else { return nil }
        return (y, m, d)
    }

    static func formatYMD(_ date: Date, calendar: Calendar = .jobs) -> String {
        let y = calendar.component(.year, from: date)
        let m = calendar.component(.month, from: date)
        let d = calendar.component(.day, from: date)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func minuteOfDay(_ date: Date, calendar: Calendar = .jobs) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    static func moment(_ day: Date, minute: Int, calendar: Calendar = .jobs) -> Date? {
        var c = calendar.dateComponents([.year, .month, .day], from: day)
        c.hour = minute / 60; c.minute = minute % 60; c.second = 0
        return calendar.date(from: c)
    }

    static func minutes(_ times: [String]) -> [Int] {
        times.compactMap(parseClock).map { $0.0 * 60 + $0.1 }.sorted()
    }

    static func lastDay(of date: Date, calendar: Calendar = .jobs) -> Int {
        calendar.range(of: .day, in: .month, for: date)?.upperBound.advanced(by: -1) ?? 31
    }

    static func splitLocalDateTime(_ text: String) -> (String, String)? {
        let parts = text.split(separator: "T", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    static func normalizeLocalDateTime(_ text: String) -> String? {
        guard let (d, t) = splitLocalDateTime(text),
              let (y, m, day) = parseYMD(d),
              let (hh, mm) = parseClock(t)
        else { return nil }
        return String(format: "%04d-%02d-%02dT%02d:%02d", y, m, day, hh, mm)
    }

    static func parseLocalDateTime(_ text: String, calendar: Calendar = .jobs) -> Date? {
        guard let (d, t) = splitLocalDateTime(text),
              let (y, m, day) = parseYMD(d),
              let (hh, mm) = parseClock(t)
        else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = day
        comps.hour = hh; comps.minute = mm; comps.second = 0
        guard let date = calendar.date(from: comps),
              calendar.component(.year, from: date) == y,
              calendar.component(.month, from: date) == m,
              calendar.component(.day, from: date) == day,
              calendar.component(.hour, from: date) == hh,
              calendar.component(.minute, from: date) == mm
        else { return nil }
        return date
    }

    static func parseDateRange(_ token: String) -> (start: String, end: String)? {
        guard let range = token.range(of: "..") else { return nil }
        let left = String(token[..<range.lowerBound])
        let right = String(token[range.upperBound...])
        guard !right.contains(".."), parseYMD(left) != nil, parseYMD(right) != nil, left <= right else {
            return nil
        }
        return (left, right)
    }

    static func validateExcludeDateToken(_ token: String) -> Bool {
        if token.contains("..") { return parseDateRange(token) != nil }
        return parseYMD(token) != nil
    }

    /// Apple `Calendar` 是 1=周日..7=周六，统一转换成 ISO `1=周一..7=周日`。
    static func isoWeekday(_ date: Date, calendar: Calendar = .jobs) -> Int {
        let w = calendar.component(.weekday, from: date)
        return w == 1 ? 7 : w - 1
    }
}

// MARK: - 5 段 Cron 解析与匹配

struct CronParseError: Error, Equatable {
    let message: String
}

struct CronExpression: Equatable, Sendable {
    struct DayOfMonth: Equatable, Sendable {
        let values: Set<Int>
        let hasLast: Bool
        let isWildcard: Bool
    }

    /// 命中的那天里的触发时刻（分钟数，升序）
    let slots: [Int]
    let dom: DayOfMonth
    let months: Set<Int>
    let weekdays: Set<Int> // ISO 1...7
    let dowWildcard: Bool

    static func parse(_ expr: String) -> Result<CronExpression, CronParseError> {
        let parts = expr.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard parts.count == 5 else {
            return .failure(CronParseError(message: "Cron 需要 5 段：分 时 日 月 周"))
        }
        guard let mins = parseField(parts[0], range: 0...59, allowLast: false) else {
            return .failure(CronParseError(message: "第 1 段（分）格式有误，范围 0-59"))
        }
        guard let hrs = parseField(parts[1], range: 0...23, allowLast: false) else {
            return .failure(CronParseError(message: "第 2 段（时）格式有误，范围 0-23"))
        }
        guard let domParsed = parseField(parts[2], range: 1...31, allowLast: true) else {
            return .failure(CronParseError(message: "第 3 段（日）格式有误，范围 1-31 或 L"))
        }
        guard let mons = parseField(parts[3], range: 1...12, allowLast: false) else {
            return .failure(CronParseError(message: "第 4 段（月）格式有误，范围 1-12"))
        }
        guard let dows = parseField(parts[4], range: 0...7, allowLast: false) else {
            return .failure(CronParseError(message: "第 5 段（周）格式有误，范围 0-7"))
        }
        let isoDow = Set(dows.values.map { $0 == 0 ? 7 : $0 })
        let slots = hrs.values.sorted().flatMap { h in mins.values.sorted().map { h * 60 + $0 } }
        for (i, slot) in slots.enumerated() where slots.count > 1 {
            let next = i + 1 < slots.count ? slots[i + 1] : slots[0] + 1_440
            if next - slot < 5 { return .failure(CronParseError(message: "Cron 两次触发至少隔 5 分钟")) }
        }
        return .success(CronExpression(
            slots: slots,
            dom: DayOfMonth(values: domParsed.values, hasLast: domParsed.hasLast, isWildcard: parts[2] == "*"),
            months: mons.values,
            weekdays: isoDow,
            dowWildcard: parts[4] == "*"
        ))
    }

    /// 只认 1~4 位 ASCII 数字：正负号和超长数字两侧都拒绝
    private static func number(_ text: Substring) -> Int? {
        guard (1...4).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    private struct FieldSet {
        var values: Set<Int>
        var hasLast: Bool
    }

    private static func parseField(_ field: String, range: ClosedRange<Int>, allowLast: Bool) -> FieldSet? {
        var values = Set<Int>()
        var hasLast = false
        let items = field.split(separator: ",", omittingEmptySubsequences: false)
        guard !items.isEmpty else { return nil }
        for rawItem in items {
            let item = rawItem.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { return nil }
            if allowLast && item.uppercased() == "L" {
                hasLast = true
                continue
            }
            let slash = item.split(separator: "/", omittingEmptySubsequences: false)
            guard slash.count <= 2 else { return nil }
            let step: Int
            if slash.count == 2 {
                guard let s = number(slash[1]), s > 0 else { return nil }
                step = s
            } else {
                step = 1
            }
            let base = String(slash[0])
            let lo: Int
            let hi: Int
            if base == "*" {
                lo = range.lowerBound
                hi = range.upperBound
            } else if base.contains("-") {
                let bounds = base.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let a = number(bounds[0]), let b = number(bounds[1]),
                      a <= b, range.contains(a), range.contains(b)
                else { return nil }
                lo = a; hi = b
            } else {
                guard let single = number(base[...]), range.contains(single) else { return nil }
                lo = single
                hi = slash.count == 2 ? range.upperBound : single
            }
            var v = lo
            while v <= hi {
                values.insert(v)
                v += step
            }
        }
        guard !values.isEmpty || hasLast else { return nil }
        return FieldSet(values: values, hasLast: hasLast)
    }

    func matchesDay(_ day: Date, calendar: Calendar = .jobs) -> Bool {
        let month = calendar.component(.month, from: day)
        guard months.contains(month) else { return false }
        let dayNum = calendar.component(.day, from: day)
        let lastDay = JobSchedule.lastDay(of: day, calendar: calendar)
        let domOK = dom.values.contains(dayNum) || (dom.hasLast && dayNum == lastDay)
        let dowOK = weekdays.contains(JobSchedule.isoWeekday(day, calendar: calendar))
        if dom.isWildcard && dowWildcard { return true }
        if dom.isWildcard { return dowOK }
        if dowWildcard { return domOK }
        return domOK || dowOK
    }
}

// MARK: - 静默时段

/// 全局静默时段的起止（当天的分钟数，可跨午夜）。
struct QuietHours: Equatable, Sendable {
    let start: Int
    let end: Int

    func contains(_ date: Date, calendar: Calendar = .jobs) -> Bool {
        let minute = JobSchedule.minuteOfDay(date, calendar: calendar)
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    /// 静默里的某一刻推迟到什么时候；不在静默里就是它自己。
    func deferred(_ date: Date, calendar: Calendar = .jobs) -> Date {
        guard contains(date, calendar: calendar) else { return date }
        let crosses = start > end && JobSchedule.minuteOfDay(date, calendar: calendar) >= start
        let today = calendar.startOfDay(for: date)
        let day = crosses ? calendar.date(byAdding: .day, value: 1, to: today) ?? today : today
        return JobSchedule.moment(day, minute: end, calendar: calendar) ?? date
    }
}

// MARK: - 统一调度引擎（JobScheduler、首页、设置页共用）

/// 错过的计划只补当天的；落在静默时段里的推迟到静默结束，跨过午夜也照推。
enum JobScheduleEngine {
    /// 往后最多找这么多天：够跨过两个闰年。
    private static let horizon = 2_930

    static func isDue(_ job: ScheduledJob, now: Date = Date(), quiet: QuietHours? = nil,
                      ignoringEnabled: Bool = false, calendar: Calendar = .jobs) -> Bool {
        guard job.enabled || ignoringEnabled else { return false }
        let quiet = job.constraints.ignoreQuietHours ? nil : quiet
        if quiet?.contains(now, calendar: calendar) == true { return false }
        if case .interval(let minutes) = job.schedule {
            guard let anchor = job.scheduleAnchor,
                  now >= anchor.addingTimeInterval(TimeInterval(minutes * 60)) else { return false }
            return job.constraints.allowsMoment(now, calendar: calendar)
        }
        guard let anchor = anchor(job), job.constraints.allowsDate(now, calendar: calendar),
              let plan = SlotPlan(job.schedule) else { return false }
        let today = calendar.startOfDay(for: now)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return false }
        for day in [today, yesterday] {
            for slot in plan.slots(on: day, constraints: job.constraints, calendar: calendar)
            where slot > anchor && slot <= now {
                let effective = quiet?.deferred(slot, calendar: calendar) ?? slot
                if effective <= now, calendar.isDate(effective, inSameDayAs: now) { return true }
            }
        }
        return false
    }

    /// 下一次会跑的时刻；已经到点的记为现在。
    static func nextFire(_ job: ScheduledJob, now: Date = Date(), quiet: QuietHours? = nil,
                         calendar: Calendar = .jobs) -> Date? {
        if isDue(job, now: now, quiet: quiet, ignoringEnabled: true, calendar: calendar) { return now }
        let quiet = job.constraints.ignoreQuietHours ? nil : quiet
        let next: Date?
        if case .interval(let minutes) = job.schedule {
            let step = TimeInterval(minutes * 60)
            next = firstAllowed(from: job.scheduleAnchor.map { max(now, $0.addingTimeInterval(step)) }
                                    ?? now.addingTimeInterval(step),
                                constraints: job.constraints, calendar: calendar)
        } else {
            if job.schedule.isOnce, job.completedAt != nil { return nil }
            next = firstSlot(job.schedule, constraints: job.constraints,
                             after: job.scheduleAnchor.map { max(now, $0) } ?? now, calendar: calendar)
        }
        return next.map { quiet?.deferred($0, calendar: calendar) ?? $0 }
    }

    /// 从 `now` 往后还有没有能跑的时刻；新建、改规则与重新启用时据此拦下永远不会跑的任务。
    static func hasFuture(_ schedule: JobSchedule, constraints: JobConstraints, now: Date = Date(),
                          calendar: Calendar = .jobs) -> Bool {
        switch schedule {
        case .manual: return true
        case .interval(let minutes):
            return firstAllowed(from: now.addingTimeInterval(TimeInterval(minutes * 60)),
                                constraints: constraints, calendar: calendar) != nil
        default:
            return firstSlot(schedule, constraints: constraints, after: now, calendar: calendar) != nil
        }
    }

    /// 单次任务已经没有机会按原定时刻跑了：当天没跑成，推迟到的那天也过了。
    static func expired(_ job: ScheduledJob, now: Date = Date(), quiet: QuietHours? = nil,
                        calendar: Calendar = .jobs) -> Bool {
        guard job.completedAt == nil, case .once(let at) = job.schedule,
              let target = JobSchedule.parseLocalDateTime(at, calendar: calendar) else { return false }
        let effective = job.constraints.ignoreQuietHours ? target : quiet?.deferred(target, calendar: calendar) ?? target
        return calendar.startOfDay(for: effective) < calendar.startOfDay(for: now)
    }

    /// 单次任务没有基线也算数：它的时刻本身就是一次性的；跑过的不再有下一次。
    private static func anchor(_ job: ScheduledJob) -> Date? {
        guard job.schedule.isOnce else { return job.scheduleAnchor }
        return job.completedAt == nil ? job.scheduleAnchor ?? .distantPast : nil
    }

    /// 某一天有哪些计划时刻。
    private struct SlotPlan {
        let minutes: [Int]
        let matches: (Date, Calendar) -> Bool

        init?(_ schedule: JobSchedule) {
            switch schedule {
            case .manual, .interval:
                return nil
            case .daily(let times):
                minutes = JobSchedule.minutes(times)
                matches = { _, _ in true }
            case .weekly(let weekdays, let times):
                minutes = JobSchedule.minutes(times)
                matches = { weekdays.contains(JobSchedule.isoWeekday($0, calendar: $1)) }
            case .monthly(let days, let times):
                minutes = JobSchedule.minutes(times)
                matches = { day, calendar in
                    let number = calendar.component(.day, from: day)
                    return days.contains(number)
                        || (days.contains(-1) && number == JobSchedule.lastDay(of: day, calendar: calendar))
                }
            case .once(let at):
                guard let (day, clock) = JobSchedule.splitLocalDateTime(at) else { return nil }
                minutes = JobSchedule.minutes([clock])
                matches = { JobSchedule.formatYMD($0, calendar: $1) == day }
            case .cron(let expr):
                guard case .success(let cron) = CronExpression.parse(expr) else { return nil }
                minutes = cron.slots
                matches = { cron.matchesDay($0, calendar: $1) }
            }
        }

        func slots(on day: Date, constraints: JobConstraints, calendar: Calendar) -> [Date] {
            guard matches(day, calendar), constraints.allowsDate(day, calendar: calendar) else { return [] }
            return minutes
                .filter { constraints.activeHours?.contains(minute: $0) ?? true }
                .compactMap { JobSchedule.moment(day, minute: $0, calendar: calendar) }
        }
    }

    private static func firstSlot(_ schedule: JobSchedule, constraints: JobConstraints, after date: Date,
                                  calendar: Calendar) -> Date? {
        guard let plan = SlotPlan(schedule) else { return nil }
        if case .once(let at) = schedule {
            guard let target = JobSchedule.parseLocalDateTime(at, calendar: calendar), target > date,
                  constraints.allowsMoment(target, calendar: calendar) else { return nil }
            return target
        }
        return eachDay(from: date, constraints: constraints, calendar: calendar) { day in
            plan.slots(on: day, constraints: constraints, calendar: calendar).first { $0 > date }
        }
    }

    private static func firstAllowed(from date: Date, constraints: JobConstraints, calendar: Calendar) -> Date? {
        eachDay(from: date, constraints: constraints, calendar: calendar) { day in
            guard constraints.allowsDate(day, calendar: calendar) else { return nil }
            let earliest = max(day, date)
            guard let hours = constraints.activeHours, let bounds = hours.bounds,
                  !hours.contains(minute: JobSchedule.minuteOfDay(earliest, calendar: calendar)) else { return earliest }
            guard let opening = JobSchedule.moment(day, minute: bounds.start, calendar: calendar),
                  opening > earliest else { return nil }
            return opening
        }
    }

    /// 从 `date` 那天（或生效日,取晚的）起逐天找，过了截止日期就停。
    private static func eachDay(from date: Date, constraints: JobConstraints, calendar: Calendar,
                                _ body: (Date) -> Date?) -> Date? {
        var day = calendar.startOfDay(for: date)
        if let start = constraints.startDate.flatMap({ JobSchedule.parseLocalDateTime("\($0)T00:00", calendar: calendar) }) {
            day = max(day, start)
        }
        let last = constraints.endDate.flatMap { JobSchedule.parseLocalDateTime("\($0)T00:00", calendar: calendar) }
        for _ in 0..<horizon {
            if let last, day > last { return nil }
            if let hit = body(day) { return hit }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            day = next
        }
        return nil
    }
}
