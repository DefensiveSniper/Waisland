import Foundation

/// 只读图谱的观察镜头；每个镜头只筛选已有事实，不改变事实内容。
enum MemoryGraphLens: String, CaseIterable, Identifiable {
    case all
    case recent
    case lowConfidence
    case remembered
    case corrected

    var id: String { rawValue }

    /// 返回镜头在界面中的短名称。
    var label: String {
        switch self {
        case .all: return "全部画像"
        case .recent: return "最近 30 天"
        case .lowConfidence: return "低置信度"
        case .remembered: return "主动记住"
        case .corrected: return "用户修正"
        }
    }

    /// 返回镜头的辅助解释。
    var detail: String {
        switch self {
        case .all: return "显示所有当前画像事实"
        case .recent: return "最近确认过的事实"
        case .lowConfidence: return "置信度低于 75% 的事实"
        case .remembered: return "通过主动记住写入的事实"
        case .corrected: return "用户曾经修正过的事实"
        }
    }

    /// 判断一条画像事实是否属于当前观察镜头。
    func matches(_ fact: EvolveProfileFact, now: Date = Date()) -> Bool {
        switch self {
        case .all:
            return true
        case .recent:
            guard let date = MemoryGraphDate.parse(fact.lastConfirmed) else { return false }
            return date >= now.addingTimeInterval(-30 * 24 * 60 * 60)
        case .lowConfidence:
            return fact.confidence < 0.75
        case .remembered:
            return fact.source == "remember"
        case .corrected:
            return fact.source == "user_edit"
        }
    }
}

/// 画像事实时间字段的集中解析与展示工具。
enum MemoryGraphDate {
    /// 解析 profile 中的日期或 ISO8601 时间。
    static func parse(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        if let date = dayParser.date(from: value) { return date }
        return isoParser.date(from: value)
    }

    /// 将画像日期显示为紧凑的中文日期。
    static func display(_ value: String) -> String {
        guard let date = parse(value) else { return value.isEmpty ? "—" : value }
        return dayDisplay.string(from: date)
    }

    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let isoParser = ISO8601DateFormatter()

    private static let dayDisplay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()
}
