import Foundation

/// 按线程 id 找会话记录。会话记录的文件名以线程 id 结尾,按名字直接找那一份是毫秒级;
/// 找不到才退回全部深扫(上千份要好几秒)。启动接回主会话、点开关掉的侧聊、点系统通知都走这里。
enum SessionLookup {
    static func summary(forThread threadID: String,
                        roots: [URL] = [SessionStore.sessionsRoot] + SessionStore.backgroundSessionRoots)
    -> SessionSummary? {
        let suffix = "\(threadID).jsonl"
        // 只要这一条的标题;全表读标题要一秒多
        let titles = ThreadTitleStore.title(of: threadID).map { [threadID: $0] } ?? [:]
        for root in roots {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles])
            while let url = files?.nextObject() as? URL {
                guard url.lastPathComponent.hasSuffix(suffix),
                      let summary = SessionStore.summary(of: url, threadTitles: titles, deep: true),
                      summary.id == threadID else { continue }
                return summary
            }
        }
        return SessionStore.list().first { $0.id == threadID }
    }
}
