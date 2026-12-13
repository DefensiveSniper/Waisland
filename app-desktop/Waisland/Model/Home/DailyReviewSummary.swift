import Foundation

/// 首页时间线里回顾卡片要的内容,从每日回顾文件(`~/.wai/evolve/skysight/daily/<date>.md`)读出来:
/// 开头那段叙事、时间轴按分类累加的时长、「看了什么」的头两条。
///
/// 文件的样子:一级标题,一段叙事(模型不可用时是一行「叙事暂缺」的说明),
/// `## 时间轴` 下每行 `- HH:MM–HH:MM [分类·时长] 摘要`(兼容无 `- ` 的历史文件),再是 `## 看了什么`、`## 值得记住` 两个列表。
struct DailyReviewSummary: Equatable, Codable, Sendable {
    struct Share: Equatable, Codable, Sendable {
        var name: String
        var minutes: Int
    }

    struct Seen: Equatable, Codable, Sendable {
        var time: String
        var text: String
    }

    /// 回顾的是哪一天(`yyyy-MM-dd`)
    var day: String
    /// 开头那段叙事;nil = 这天没写成叙事,只有时间轴
    var narrative: String?
    /// 时间按分类分段,时长降序;只留开发、浏览、沟通这类活动,应用名一类的并进「其他」放最后
    var shares: [Share] = []
    /// 时间轴各段时长之和(分钟)
    var totalMinutes: Int = 0
    /// 「看了什么」的头两条
    var seen: [Seen] = []

    /// 时间条上单独成段的活动;其余(多是应用名)并进「其他」
    static let activities = ["开发", "浏览", "沟通", "写作/笔记", "观看/收听"]
    static let otherName = "其他"
    /// 时间条最多几段(含「其他」)
    static let maxShares = 4

    static func parse(_ text: String, day: String) -> DailyReviewSummary {
        var summary = DailyReviewSummary(day: day)
        var section = ""
        var narrative: [String] = []
        var minutes: [String: Int] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                section = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if line.hasPrefix("# ") { continue }
            switch section {
            case "":
                // 叙事段:「叙事暂缺」那行是斜体说明,不算叙事
                if !line.isEmpty, !line.contains("叙事暂缺") { narrative.append(line) }
            case "时间轴":
                if let (name, value) = timelineShare(line) { minutes[name, default: 0] += value }
            case "看了什么":
                if summary.seen.count < 2, let item = seenItem(line) { summary.seen.append(item) }
            default:
                continue
            }
        }
        let joined = narrative.joined(separator: "")
        summary.narrative = joined.isEmpty ? nil : joined
        summary.totalMinutes = minutes.values.reduce(0, +)
        summary.shares = shares(minutes)
        return summary
    }

    /// `- HH:MM–HH:MM [开发·1h07m] …` → (开发, 67)；兼容无 `- ` 前缀的旧行
    static func timelineShare(_ line: String) -> (String, Int)? {
        let body = line.hasPrefix("- ") ? line.dropFirst(2) : line[...]
        guard body.first?.isNumber == true,
              let open = body.firstIndex(of: "["), let close = body[open...].firstIndex(of: "]") else { return nil }
        let tag = body[body.index(after: open)..<close]
        guard let dot = tag.lastIndex(of: "·") else { return nil }
        let name = tag[..<dot].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let value = minutes(String(tag[tag.index(after: dot)...])) else { return nil }
        return (name, value)
    }

    /// 「1h07m」「59m」「2h」→ 分钟
    static func minutes(_ text: String) -> Int? {
        var total = 0
        var number = ""
        var matched = false
        for ch in text.trimmingCharacters(in: .whitespaces) {
            if ch.isNumber {
                number.append(ch)
            } else if ch == "h" || ch == "m", let n = Int(number) {
                total += ch == "h" ? n * 60 : n
                number = ""
                matched = true
            } else {
                return nil
            }
        }
        return matched && number.isEmpty ? total : nil
    }

    /// `- 12:40 某件事 — 细节` → (12:40, 某件事);没有破折号就取整句
    static func seenItem(_ line: String) -> Seen? {
        guard line.hasPrefix("- ") else { return nil }
        let body = line.dropFirst(2)
        guard let space = body.firstIndex(of: " ") else { return nil }
        let time = String(body[..<space])
        guard time.count == 5, time.contains(":") else { return nil }
        var text = body[body.index(after: space)...].trimmingCharacters(in: .whitespaces)
        if let dash = text.range(of: " — ") { text = String(text[..<dash.lowerBound]) }
        return text.isEmpty ? nil : Seen(time: time, text: text)
    }

    private static func shares(_ minutes: [String: Int]) -> [Share] {
        var named = minutes.filter { activities.contains($0.key) && $0.value > 0 }
            .map { Share(name: $0.key, minutes: $0.value) }
            .sorted { ($0.minutes, $1.name) > ($1.minutes, $0.name) }
        var other = minutes.filter { !activities.contains($0.key) }.values.reduce(0, +)
        if named.count > maxShares - 1 {
            other += named[(maxShares - 1)...].map(\.minutes).reduce(0, +)
            named = Array(named.prefix(maxShares - 1))
        }
        return other > 0 ? named + [Share(name: otherName, minutes: other)] : named
    }

    /// 「5 小时 33 分」「39 分」「2 小时」
    static func duration(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        if h == 0 { return "\(m) 分" }
        return m == 0 ? "\(h) 小时" : "\(h) 小时 \(m) 分"
    }
}
