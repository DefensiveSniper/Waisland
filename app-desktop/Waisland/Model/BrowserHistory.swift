import Foundation
import CEFBridge

/// 内置浏览器的访问记录,各标签共用,存在浏览器资料目录的 history.json
@MainActor
final class BrowserHistory {
    struct Entry: Codable, Equatable {
        var url: URL
        var title: String?
        var visitedAt: Date
    }

    static let shared = BrowserHistory()
    private static let limit = 300

    private(set) var entries: [Entry]
    private let file = AppPaths.browserProfileRoot.appendingPathComponent("history.json")
    private var saveScheduled = false

    private init() {
        entries = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    /// 同一网址(不计页内锚点)只留最新一条,标题后到时就地补上
    func record(_ url: URL, title: String?) {
        guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return }
        let key = Self.key(url)
        if let first = entries.first, Self.key(first.url) == key {
            entries[0].url = url
            if let title { entries[0].title = title }
        } else {
            entries.removeAll { Self.key($0.url) == key }
            entries.insert(Entry(url: url, title: title, visitedAt: Date()), at: 0)
            if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        }
        scheduleSave()
    }

    func clear() {
        entries.removeAll()
        scheduleSave()
    }

    private static func key(_ url: URL) -> String {
        url.absoluteString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url.absoluteString
    }

    /// 标题与地址常在一拍内连着变,合并成一次写盘
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            saveScheduled = false
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
        }
    }
}

/// 本次启动里内置浏览器的下载,各标签共用;文件本身在「下载」文件夹
@MainActor
final class BrowserDownloads: ObservableObject {
    static let shared = BrowserDownloads()
    /// 新的在前
    @Published private(set) var items: [WAICEFDownload] = []

    func update(_ download: WAICEFDownload) {
        if let index = items.firstIndex(where: { $0.identifier == download.identifier }) {
            items[index] = download
        } else {
            items.insert(download, at: 0)
        }
    }

    func clearFinished() {
        items.removeAll { $0.isComplete || $0.isCanceled }
    }
}
