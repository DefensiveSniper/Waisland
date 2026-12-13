import Foundation

/// 会话区的时间:消息之间隔得久了插一行时间分隔,悬停时显示精确时刻。
enum TranscriptTime {
    /// 两条消息之间隔了这么久(或跨了天)才插分隔
    static let gap: TimeInterval = 15 * 60

    /// 当前窗口里哪些消息上方要插分隔:消息 id → 分隔上写的时刻。
    /// 前一条按「结束时刻」算(回复跑完的时刻,其余是出现的时刻);没时间的消息(知识库状态卡)
    /// 与上下文压缩分割线不算数。整段会话的第一条也插一行,写明从什么时候开始。
    static func dividers(in messages: [ChatMessage], window: Range<Int>,
                         calendar: Calendar = .current) -> [UUID: Date] {
        var previousEnd: Date?
        var j = window.lowerBound - 1
        while j >= 0, previousEnd == nil {
            if messages[j].compactionEvent == nil, messages[j].memoryBoundary == nil, !messages[j].pendingNotice {
                previousEnd = messages[j].finishedAt ?? messages[j].createdAt
            }
            j -= 1
        }
        var out: [UUID: Date] = [:]
        for message in messages[window]
            where message.compactionEvent == nil && message.memoryBoundary == nil && !message.pendingNotice {
            guard let at = message.createdAt else { continue }
            if let previousEnd {
                if at.timeIntervalSince(previousEnd) >= gap
                    || !calendar.isDate(at, inSameDayAs: previousEnd) {
                    out[message.id] = at
                }
            } else {
                out[message.id] = at
            }
            previousEnd = message.finishedAt ?? at
        }
        return out
    }

    /// 分隔上的字:今天只写时刻,昨天写「昨天 22:48」,更早写「11 月 11 日 周三 09:40」,跨年再带年份。
    static func dividerLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = clock(date, calendar: calendar)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if calendar.isDateInYesterday(date) { return "昨天 " + time }
        let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
        let weekday = ["日", "一", "二", "三", "四", "五", "六"][((parts.weekday ?? 1) - 1) % 7]
        let day = "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 周\(weekday) " + time
        let sameYear = calendar.component(.year, from: now) == parts.year
        return sameYear ? day : "\(parts.year ?? 0) 年 " + day
    }

    /// 悬停时的时刻:今天只写时刻,昨天写「昨天 22:48」,更早写「11 月 11 日 09:40」,跨年再带年份。
    static func stamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = clock(date, calendar: calendar)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if calendar.isDateInYesterday(date) { return "昨天 " + time }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let day = "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 " + time
        let sameYear = calendar.component(.year, from: now) == parts.year
        return sameYear ? day : "\(parts.year ?? 0) 年 " + day
    }

    /// 回复悬停时的字:结束时刻加用时(「14:33，用时 1 分 12 秒」);还没结束的只写开始时刻。
    static func replyLabel(createdAt: Date?, finishedAt: Date?, now: Date = Date()) -> String? {
        guard let finishedAt else { return createdAt.map { stamp($0, now: now) } }
        let time = stamp(finishedAt, now: now)
        guard let createdAt, let took = duration(finishedAt.timeIntervalSince(createdAt)) else { return time }
        return time + "，用时 " + took
    }

    /// 「8 秒」「1 分 12 秒」「1 小时 3 分」;不到 1 秒返回 nil
    static func duration(_ seconds: TimeInterval) -> String? {
        let total = Int(seconds.rounded())
        guard total >= 1 else { return nil }
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        if h > 0 { return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时" }
        if m > 0 { return s > 0 ? "\(m) 分 \(s) 秒" : "\(m) 分" }
        return "\(s) 秒"
    }

    /// 一步工具调用的耗时:不到 1 秒写毫秒(「340 毫秒」),不到 10 秒带一位小数(「2.4 秒」),
    /// 再长同 `duration`(「26 秒」「1 分 12 秒」)。按四舍五入后的毫秒分档,999.6 毫秒写「1.0 秒」。
    static func stepDuration(_ seconds: TimeInterval) -> String {
        let ms = Int((seconds * 1000).rounded())
        if ms < 1 { return "不到 1 毫秒" }
        if ms < 1000 { return "\(ms) 毫秒" }
        if seconds < 9.95 { return String(format: "%.1f 秒", seconds) }
        return duration(seconds) ?? "\(Int(seconds.rounded())) 秒"
    }

    private static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
