import Foundation

/// 正文引用角标（`[[N]](<url>)`）的来源信息表。
///
/// 角标在正文里只是一个 Markdown 链接，除 URL 外不携带任何信息。检索结果里的站点标题
/// 随 `webSearch` item 的 `sources` 下发，这里按 URL 建表，供 hover 气泡反查。
///
/// 按 URL 而非按会话建表：同一 URL 的标题不随会话变化，且正文渲染时拿不到会话上下文。
/// 表随进程存活，条目上限内做 FIFO 淘汰，避免长时间运行后无限增长。
final class CitationSourceStore: @unchecked Sendable {
    static let shared = CitationSourceStore()

    struct Source {
        let title: String
        /// 执行该次检索的 provider（`brave` / `doubao` / `web_search`），可能缺省。
        let provider: String?
    }

    private let lock = NSLock()
    private var byURL: [String: Source] = [:]
    private var insertionOrder: [String] = []
    private let capacity = 600

    private init() {}

    /// 记录一次检索的来源。同 URL 后写覆盖先写——重复检索时以最新标题为准。
    func record(sources: [(url: String, title: String)], provider: String?) {
        guard !sources.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for entry in sources {
            let key = Self.normalize(entry.url)
            guard !key.isEmpty else { continue }
            if byURL[key] == nil { insertionOrder.append(key) }
            byURL[key] = Source(title: entry.title, provider: provider)
        }
        while insertionOrder.count > capacity {
            let oldest = insertionOrder.removeFirst()
            byURL.removeValue(forKey: oldest)
        }
    }

    func source(for url: String) -> Source? {
        let key = Self.normalize(url)
        guard !key.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return byURL[key]
    }

    /// 模型写进正文的 URL 未必与检索结果逐字相同（尾斜杠、fragment 差异很常见），
    /// 故按「去掉 fragment 与尾斜杠」归一后再比对，提高命中率。
    private static func normalize(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[s.startIndex..<hash]) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    #if DEBUG
    /// 测试用：清空表，避免用例间互相污染。
    func resetForTesting() {
        lock.lock(); defer { lock.unlock() }
        byURL.removeAll(); insertionOrder.removeAll()
    }
    #endif
}
