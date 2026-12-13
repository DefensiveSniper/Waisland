import Foundation
import Combine

/// 侧边栏里已经关掉的侧聊:和开着的混在一起按最后互动排,点一下从会话记录接着聊。
///
/// 来源是岛的会话记录(`~/.wai/sessions`),去掉主会话、工单的 bot 线程与子智能体。
/// 每份记录读出来的东西按文件(大小与修改时刻)存在磁盘上,启动时先拿上次的结果顶上,
/// 后台只重读新的、变了的。刚关掉的那条先用关掉前的样子顶上,等扫描结果接手。
@MainActor
final class SideChatHistory: ObservableObject {
    struct Entry: Identifiable, Equatable, Sendable {
        /// 线程 id
        let id: String
        var title: String
        /// 最后一次互动(发消息、收到回复)的时刻;打开、切换都不算
        var lastActivityAt: Date
        /// 关闭了记忆生成（无痕会话）。
        var isIncognito: Bool = false
    }

    typealias Scan = @Sendable (_ excluded: Set<String>, _ partial: @escaping @Sendable ([Entry]) -> Void) -> [Entry]

    /// 已关闭的侧聊,最后互动近的在前;开着的由侧边栏自己去掉
    @Published private(set) var closed: [Entry] = []

    private let scan: Scan
    private var loading = false
    private var generation = 0
    private var again: Set<String>?
    private var provisional: [String: Entry] = [:]
    /// 删掉的:扫描途中文件还在,结果里也不再列
    private var removed: Set<String> = []

    init(scan: @escaping Scan) {
        self.scan = scan
    }

    static var live: SideChatHistory {
        let env = ProcessInfo.processInfo.environment
        if env["WAI_SNAPSHOT_DIR"] != nil || env["WAI_SNAPSHOT_ONLY"] != nil || NSClassFromString("XCTestCase") != nil {
            return .fixed([])
        }
        let scanner = SideChatScanner()
        let history = SideChatHistory { scanner.scan(excluding: $0, partial: $1) }
        // 上次存的结果当场读进来(几毫秒),侧边栏第一帧就有列表;主会话与工单由侧边栏另外滤掉
        history.closed = scanner.cachedEntries(excluding: [])
        return history
    }

    static func fixed(_ entries: [Entry]) -> SideChatHistory {
        let history = SideChatHistory { _, _ in entries }
        history.closed = entries.sorted { $0.lastActivityAt > $1.lastActivityAt }
        return history
    }

    /// 重新扫一遍。`excluded`:主会话与工单的线程;正在扫时再来一次,扫完补一轮。
    /// 扫描途中先交出来的一批(上次存的结果、冷启动时最近的几十份)当场列出来。
    func refresh(excluding excluded: Set<String>) {
        guard !loading else { again = excluded; return }
        loading = true
        generation += 1
        let round = generation
        let scan = scan
        let onPartial: @Sendable ([Entry]) -> Void = { [weak self] partial in
            Task { @MainActor [weak self] in
                guard let self, self.loading, self.generation == round else { return }
                self.publish(partial, excluded: excluded)
            }
        }
        Task {
            let entries = await Task.detached(priority: .userInitiated) {
                scan(excluded, onPartial)
            }.value
            for entry in entries { provisional[entry.id] = nil }
            publish(entries, excluded: excluded)
            loading = false
            if let next = again {
                again = nil
                refresh(excluding: next)
            }
        }
    }

    private func publish(_ entries: [Entry], excluded: Set<String>) {
        let ids = Set(entries.map(\.id))
        let next = (entries + provisional.values.filter { !excluded.contains($0.id) && !ids.contains($0.id) })
            .filter { !removed.contains($0.id) }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
        if next != closed { closed = next }
    }

    /// 刚关掉的侧聊:先按关掉前的样子列出来,不等磁盘扫描
    func noteClosed(_ entries: [Entry]) {
        let entries = entries.filter { !removed.contains($0.id) }
        guard !entries.isEmpty else { return }
        for entry in entries { provisional[entry.id] = entry }
        let ids = Set(entries.map(\.id))
        closed = (closed.filter { !ids.contains($0.id) } + entries).sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// 删掉了:当场从列表拿掉,之后的扫描结果里也不再出现
    func remove(_ id: String) {
        removed.insert(id)
        provisional[id] = nil
        closed.removeAll { $0.id == id }
    }

    /// 改了名:当场换标题,不等扫描读回内核里的新名称
    func retitle(_ id: String, _ title: String) {
        provisional[id]?.title = title
        if let i = closed.firstIndex(where: { $0.id == id }) { closed[i].title = title }
    }
}

/// 归档的侧聊:不在侧边栏列出,会话记录原样留着,搜索里照样找得到;从别处点开就回到列表。
@MainActor
final class SideChatArchive: ObservableObject {
    static let shared = SideChatArchive()
    static let key = "desktop.sideChats.archived"

    @Published private(set) var ids: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ids = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func archive(_ id: String) {
        guard ids.insert(id).inserted else { return }
        save()
    }

    func restore(_ id: String) {
        guard ids.remove(id) != nil else { return }
        save()
    }

    private func save() {
        defaults.set(ids.sorted(), forKey: Self.key)
    }
}

/// 置顶的侧聊:按线程记,最近置顶的排最前;置顶区收起与否也记在这里。
@MainActor
final class SideChatPins: ObservableObject {
    /// 离屏快照换成临时的一份,不碰本机的置顶
    static var shared = SideChatPins()
    static let key = "desktop.sideChats.pinned"
    static let collapsedKey = "desktop.sideChats.pinnedCollapsed"

    @Published private(set) var ids: [String]
    @Published var collapsed: Bool {
        didSet { defaults.set(collapsed, forKey: Self.collapsedKey) }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ids = defaults.stringArray(forKey: Self.key) ?? []
        collapsed = defaults.bool(forKey: Self.collapsedKey)
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    func pin(_ id: String) {
        guard !ids.contains(id) else { return }
        ids.insert(id, at: 0)
        save()
    }

    func unpin(_ id: String) {
        guard let index = ids.firstIndex(of: id) else { return }
        ids.remove(at: index)
        save()
    }

    private func save() {
        defaults.set(ids, forKey: Self.key)
    }
}

/// 扫会话记录找侧聊。每份文件读出来的(线程 id、是不是侧聊、标题预览、最后互动)按路径存一份,
/// 大小与修改时刻都没变就不再读。只在后台线程用。
final class SideChatScanner: @unchecked Sendable {
    struct Record: Codable, Equatable {
        let size: Int
        let modifiedAt: Date
        let id: String
        /// 岛里开的对话(不是子智能体、定时任务、后台管线)
        let sideChat: Bool
        /// 首条用户消息的预览;线程有正式名称时显示名称
        var preview: String
        var lastInteraction: Date
        /// 上次扫描时显示的标题,启动先列出来时用
        var title: String
    }

    private struct File {
        let url: URL
        let size: Int
        let modifiedAt: Date
    }

    private struct Index: Codable {
        var version = 1
        var files: [String: Record] = [:]
    }

    /// 冷启动(没有存档)时先交出最近这么多份文件里的侧聊
    static let firstBatch = 40

    private let lock = NSLock()
    private var files: [String: Record]?
    private let indexURL: URL?
    private let roots: [URL]

    init(indexURL: URL? = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/home/sidechats.json"),
         roots: [URL] = [SessionStore.sessionsRoot] + SessionStore.backgroundSessionRoots) {
        self.indexURL = indexURL
        self.roots = roots
    }

    /// 磁盘上存的上一份结果(不读会话记录,不查标题)。启动时同步调,让侧边栏第一帧就有列表。
    func cachedEntries(excluding excluded: Set<String>) -> [SideChatHistory.Entry] {
        lock.lock()
        defer { lock.unlock() }
        let known = files ?? loadIndex()
        files = known
        return Self.entries(known.values, excluded: excluded, titles: nil)
    }

    func scan(excluding excluded: Set<String>,
              partial: (([SideChatHistory.Entry]) -> Void)? = nil) -> [SideChatHistory.Entry] {
        lock.lock()
        defer { lock.unlock() }
        let firstRun = files == nil
        let known = files ?? loadIndex()
        if firstRun, !known.isEmpty, let partial {
            partial(Self.entries(known.values, excluded: excluded, titles: nil))
        }

        // 枚举只拿大小与修改时刻,不读内容
        var listing: [File] = []
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: keys),
                      let size = values.fileSize, let modifiedAt = values.contentModificationDate else { continue }
                listing.append(File(url: url, size: size, modifiedAt: modifiedAt))
            }
        }
        listing.sort { $0.modifiedAt > $1.modifiedAt }

        var fresh: [String: Record] = [:]
        var misses: [File] = []
        for file in listing {
            if let hit = known[file.url.path], hit.size == file.size, hit.modifiedAt == file.modifiedAt {
                fresh[file.url.path] = hit
            } else {
                misses.append(file)
            }
        }
        var changed = known.count != listing.count || !misses.isEmpty
        // 没有存档时先读最近改过的一批交出去,其余并行读完再补
        let cold = known.isEmpty && misses.count > Self.firstBatch
        let batches = cold ? [Array(misses.prefix(Self.firstBatch)), Array(misses.dropFirst(Self.firstBatch))] : [misses]
        for (n, batch) in batches.enumerated() {
            for (file, record) in zip(batch, Self.read(batch)) {
                if let record { fresh[file.url.path] = record }
            }
            if cold, n == 0, let partial {
                partial(Self.entries(fresh.values, excluded: excluded, titles: Self.titles(for: fresh.values)))
            }
        }

        // 正式名称可能在文件不再变之后才改,每次按 id 现查(只查侧聊那几百条,不扫全表)
        let titles = Self.titles(for: fresh.values)
        for (path, record) in fresh where record.sideChat {
            let title = titles[record.id] ?? record.preview
            if title != record.title {
                fresh[path]?.title = title
                changed = true
            }
        }
        files = fresh
        if changed { saveIndex(fresh) }
        return Self.entries(fresh.values, excluded: excluded, titles: titles)
    }

    private static func entries(_ records: some Sequence<Record>, excluded: Set<String>,
                                titles: [String: String]?) -> [SideChatHistory.Entry] {
        let disabled = ThreadTitleStore.disabledMemoryThreadIDs()
        var seen = Set<String>()
        return records.filter { $0.sideChat && !excluded.contains($0.id) }
            .sorted { $0.lastInteraction > $1.lastInteraction }
            .compactMap { record in
                guard seen.insert(record.id).inserted else { return nil }
                let title = titles.map { $0[record.id] ?? record.preview } ?? record.title
                return SideChatHistory.Entry(id: record.id, title: title, lastActivityAt: record.lastInteraction,
                                             isIncognito: disabled.contains(record.id))
            }
    }

    private static func titles(for records: some Sequence<Record>) -> [String: String] {
        ThreadTitleStore.titles(of: records.filter(\.sideChat).map(\.id))
    }

    /// 并行读这些文件(各读各的文件,互不相干),结果按原顺序排
    private static func read(_ files: [File]) -> [Record?] {
        guard files.count > 1 else { return files.map { read($0.url, size: $0.size, modifiedAt: $0.modifiedAt) } }
        let lock = NSLock()
        var out = [Record?](repeating: nil, count: files.count)
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            let record = read(files[i].url, size: files[i].size, modifiedAt: files[i].modifiedAt)
            lock.lock()
            out[i] = record
            lock.unlock()
        }
        return out
    }

    /// 读一份记录:先浅读首行判断是不是侧聊,是才读标题预览与文件尾的最后互动
    private static func read(_ url: URL, size: Int, modifiedAt: Date) -> Record? {
        guard let meta = SessionStore.summary(of: url, threadTitles: [:]) else { return nil }
        let sideChat = meta.isFromIsland && !meta.isSubagent
        guard sideChat else {
            return Record(size: size, modifiedAt: modifiedAt, id: meta.id, sideChat: false,
                          preview: "", lastInteraction: modifiedAt, title: "")
        }
        let preview = SessionStore.enrich(meta, threadTitles: [:]).title
        return Record(size: size, modifiedAt: modifiedAt, id: meta.id, sideChat: true, preview: preview,
                      lastInteraction: lastInteraction(in: url) ?? modifiedAt, title: preview)
    }

    private func loadIndex() -> [String: Record] {
        guard let indexURL, let data = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode(Index.self, from: data), index.version == Index().version
        else { return [:] }
        return index.files
    }

    private func saveIndex(_ files: [String: Record]) {
        guard let indexURL else { return }
        try? FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Index(files: files)) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    /// 最后一条用户消息或回复的时刻:从文件尾往前找。文件的修改时刻不能用,
    /// 打开会话(内核 resume)也可能写文件,那样一点开时间就变了。
    /// 先读最后 32 KB(一轮收尾的几行通常都在这里),找不到再读 256 KB。
    static func lastInteraction(in url: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for tailBytes in [32 << 10, 256 << 10] {
            if let date = lastInteraction(handle, size: size, tailBytes: tailBytes) { return date }
            if UInt64(tailBytes) >= size { break }
        }
        return nil
    }

    private static func lastInteraction(_ handle: FileHandle, size: UInt64, tailBytes: Int) -> Date? {
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            // 先按字面筛,只解析可能是一次互动的那几行
            guard let text = String(data: Data(line), encoding: .utf8),
                  text.contains("\"user_message\"") || text.contains("\"agent_message\""),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  (object["payload"] as? [String: Any]).map({ ["user_message", "agent_message"]
                      .contains($0["type"] as? String ?? "") }) == true,
                  let stamp = object["timestamp"] as? String else { continue }
            if let date = parser.date(from: stamp) { return date }
        }
        return nil
    }
}

extension ChatSession {
    /// 侧边栏排序与时间用的「最后互动」:最后一条消息开始(或回复写完)的时刻。
    /// `lastActivityAt` 在切换、唤醒时也会刷新(闲置休眠按它算),不能拿来排序。
    var lastInteractionAt: Date {
        let messageAt = messages.last(where: { $0.createdAt != nil }).flatMap { $0.finishedAt ?? $0.createdAt }
        if role == .research, let store = researchStore {
            return max(store.lastUpdatedDate, messageAt ?? .distantPast)
        }
        return messageAt ?? lastActivityAt
    }
}
