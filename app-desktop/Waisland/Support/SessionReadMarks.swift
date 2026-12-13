import Foundation

/// 会话已读水位（threadId → 最后查看时间），存 UserDefaults——纯岛端 UI 状态，
/// 不进内核 state 库。未读判定 = 会话最后活动时间晚于最后查看时间。
///
/// 首次启用时落一条 baseline：存量历史会话一律视为已读，避免升级后整个列表爆蓝点；
/// 之后只有「打过点以后又有新活动」的会话才显示未读。
enum SessionReadMarks {
    private static let marksKey = "sessionReadMarks"          // [threadId: epoch 秒]
    private static let baselineKey = "sessionReadMarksBaseline"

    /// 查看即已读：切换到该会话、导入/恢复、设置里展开 transcript、前台 turn 完成时打点。
    /// threadId 为 nil（会话还没首轮）时忽略。
    static func markViewed(_ threadID: String?, at date: Date = Date()) {
        guard let threadID, !threadID.isEmpty else { return }
        ensureBaseline()
        var marks = UserDefaults.standard.dictionary(forKey: marksKey) as? [String: Double] ?? [:]
        marks[threadID] = date.timeIntervalSince1970
        UserDefaults.standard.set(marks, forKey: marksKey)
    }

    /// 该会话是否未读（有比最后查看更新的活动）。
    static func isUnread(id: String, lastActivity: Date) -> Bool {
        ensureBaseline()
        let defaults = UserDefaults.standard
        let marks = defaults.dictionary(forKey: marksKey) as? [String: Double] ?? [:]
        let watermark = marks[id] ?? defaults.double(forKey: baselineKey)
        return lastActivity.timeIntervalSince1970 > watermark
    }

    /// 首次访问落 baseline=现在：此前的全部历史会话视为已读。
    private static func ensureBaseline() {
        let defaults = UserDefaults.standard
        if defaults.double(forKey: baselineKey) == 0 {
            defaults.set(Date().timeIntervalSince1970, forKey: baselineKey)
        }
    }
}
