import AppKit
import Combine
import Foundation

/// 空间:WAI 在会话里做出来、常驻在主窗口「空间」页的小网页。每个空间是 `~/.wai/spaces/<编号>/` 一个文件夹,
/// 由内核的 space_* 工具建、改、删;页面文件由 WAI 用平常改文件的工具直接改。App 只读 `space.json`,
/// 另外写页面经 `wai.state` 存的 `state.json` 和经 `wai.importFiles` 导入的 `files/`。
struct SpaceInfo: Identifiable, Equatable {
    let id: String
    var name: String
    var icon: String
    var description: String
    let folder: URL
    /// 文件夹里最新的修改时间(`state.json` 不算):WAI 直接改页面文件也会跟着变
    var updated: Date
    /// 绑定这个空间的定时任务的计划,比如「每天 08:00」;没有为 nil
    var schedule: String?
    /// 建空间的时间(`space.json` 的 created;没有就取文件夹的创建时间):没排过序的按它排,新建的在下面
    var created: Date = .distantPast
    /// WAI 建空间时设计的 45×45 图标(`icon.svg`);没有时画 `icon` 那个 SF Symbol
    var iconData: Data?

    var entry: URL { folder.appendingPathComponent("index.html") }
}

enum SpaceLibrary {
    static let defaultIcon = "square.on.square.dashed"

    static var root: URL { AppPaths.spacesRoot }

    /// 编号只许小写字母、数字和连字符,不许以连字符开头
    static func isValidID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.count <= 64, first != "-" else { return false }
        return id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    static func load(root: URL = root, jobs: [ScheduledJob] = JobStore.load()) -> [SpaceInfo] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        let spaces = names.filter(isValidID).compactMap { name -> SpaceInfo? in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("space.json")),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            func text(_ key: String) -> String {
                (fields[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let icon = text("icon")
            let bound = jobs.filter { $0.space == name }
            return SpaceInfo(id: name,
                             name: text("name").isEmpty ? name : text("name"),
                             icon: icon.isEmpty || NSImage(systemSymbolName: icon, accessibilityDescription: nil) == nil
                                 ? defaultIcon : icon,
                             description: text("description"),
                             folder: folder,
                             updated: latestChange(in: folder),
                             schedule: bound.isEmpty ? nil : bound.map(\.scheduleLabel).joined(separator: "，"),
                             created: createdDate(text("created"), folder: folder),
                             iconData: iconData(in: folder))
        }
        return spaces.sorted { ($0.created, $0.id) < ($1.created, $1.id) }
    }

    static let iconFile = "icon.svg"

    static func createdDate(_ text: String, folder: URL) -> Date {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        return (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
    }

    /// 用户拖出来的顺序:没在里面的(新建的)按建立时间排在后面
    static func ordered(_ list: [SpaceInfo], by order: [String]) -> [SpaceInfo] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let known = list.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return known + list.filter { rank[$0.id] == nil }
    }

    static func iconData(in folder: URL) -> Data? {
        let url = folder.appendingPathComponent(iconFile)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1024 else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 文件夹里最新的修改时间;只看两层,`state.json` 与 `files/` 不算(那是页面自己存的和用户导入的)
    static func latestChange(in folder: URL) -> Date {
        let fm = FileManager.default
        var latest = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            ?? .distantPast
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: [.skipsHiddenFiles]) else { return latest }
        for case let url as URL in walker {
            let rel = String(url.path.dropFirst(folder.path.count + 1))
            if rel == "state.json" || rel == "files" { walker.skipDescendants(); continue }
            if walker.level > 2 { walker.skipDescendants(); continue }
            if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               date > latest { latest = date }
        }
        return latest
    }

    /// 移到废纸篓,连带删掉绑定它的定时任务。返回删掉的任务名。
    @discardableResult
    static func delete(_ id: String, root: URL = root) throws -> [String] {
        guard isValidID(id) else { throw CocoaError(.fileNoSuchFile) }
        let folder = root.appendingPathComponent(id, isDirectory: true)
        let bound = JobStore.load().filter { $0.space == id }
        guard !bound.contains(where: { $0.lastRun?.status == .running }) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        for job in bound { JobStore.remove(id: job.id) }
        return bound.map(\.title)
    }
}

/// 一个文件在哪个空间里、是哪类改动。FSEvents 报来的路径按这个分发。
enum SpaceChange: Equatable {
    /// 页面文件:整页重载
    case page(String)
    /// `data/` 里的内容:不重载,向页面发 `wai:data`
    case data(String, path: String)
    /// `space.json`:只刷新列表
    case meta(String)
    /// 页面自己存的、用户导入的:不管
    case ignored

    static func classify(_ path: String, root: URL) -> SpaceChange {
        let base = root.standardizedFileURL.path + "/"
        guard path.hasPrefix(base) else { return .ignored }
        let parts = path.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let id = parts.first, SpaceLibrary.isValidID(id) else { return .ignored }
        guard parts.count > 1 else { return .meta(id) }   // 文件夹本身新建或移走
        let rel = parts.dropFirst().joined(separator: "/")
        if rel == "space.json" || rel == SpaceLibrary.iconFile { return .meta(id) }
        if rel == "state.json" || rel.hasPrefix("files/") || rel == "files" { return .ignored }
        if parts.dropFirst().contains(where: { $0.hasPrefix(".") }) { return .ignored }
        if rel == "data" { return .ignored }
        if rel.hasPrefix("data/") { return .data(id, path: rel) }
        return .page(id)
    }
}

/// 主窗口空间页的状态:列表、选中的那个、常驻的网页。挂在 `DesktopNavigation` 上,切走再回来不变。
@MainActor
final class SpacesModel: ObservableObject {
    @Published private(set) var spaces: [SpaceInfo] = []
    @Published private(set) var loaded = false
    @Published var selectedID: String?
    /// 每个空间最近一次载入以来的第一条页面报错;重载后清掉
    @Published private(set) var errors: [String: String] = [:]

    var root: URL
    lazy var host = SpaceWebHost(model: self)
    private var watcher: FolderWatcher?
    private var jobsObserver: AnyCancellable?

    /// 主窗口的导航:`wai-space://` 链接经它切到空间页。AppDelegate 建好主窗口后挂上。
    static weak var navigation: DesktopNavigation?

    init(root: URL = SpaceLibrary.root) {
        self.root = root
        jobsObserver = NotificationCenter.default.publisher(for: JobStore.didChange)
            .sink { [weak self] _ in self?.refresh() }
    }

    var selected: SpaceInfo? { spaces.first { $0.id == selectedID } }

    func start() {
        guard watcher == nil else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        watcher = FolderWatcher(path: root.path) { [weak self] paths in
            self?.handle(paths)
        }
        refresh()
    }

    func refresh() {
        let root = root
        Task.detached(priority: .userInitiated) {
            let spaces = SpaceLibrary.load(root: root)
            await MainActor.run { [weak self] in self?.apply(spaces) }
        }
    }

    /// 离屏出图用:同步读一遍
    func refreshNow() {
        apply(SpaceLibrary.load(root: root))
    }

    /// 拖动排序的结果,跨重启记住
    static let orderKey = "desktop.spaces.order"

    private var savedOrder: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.orderKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.orderKey) }
    }

    /// 把一个空间挪到 `to` 的位置,记下新顺序
    func move(_ id: String, to target: Int) {
        guard let from = spaces.firstIndex(where: { $0.id == id }) else { return }
        var list = spaces
        let item = list.remove(at: from)
        list.insert(item, at: min(max(target, 0), list.count))
        spaces = list
        savedOrder = list.map(\.id)
    }

    private func apply(_ unordered: [SpaceInfo]) {
        let list = SpaceLibrary.ordered(unordered, by: savedOrder)
        if spaces != list { spaces = list }
        loaded = true
        if selectedID == nil || !list.contains(where: { $0.id == selectedID }) {
            selectedID = list.first?.id
        }
        host.retain(Set(list.map(\.id)))
    }

    func select(_ id: String) {
        selectedID = id
    }

    /// `wai-space://<编号>` 链接:切到空间页并选中它
    static func openLink(_ link: Any) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, url.scheme?.lowercased() == SpaceFiles.scheme, let id = url.host?.lowercased(),
              let navigation else { return false }
        navigation.page = .spaces
        navigation.spaces.select(id)
        return true
    }

    func reload(_ id: String) {
        errors[id] = nil
        host.reload(id)
    }

    func reveal(_ id: String) {
        guard let space = spaces.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([space.entry])
    }

    func delete(_ id: String) {
        host.release(id)
        do {
            try SpaceLibrary.delete(id, root: root)
        } catch {
            NSSound.beep()
        }
        refresh()
    }

    func reportError(_ id: String, _ message: String) {
        guard errors[id] == nil else { return }
        errors[id] = message
    }

    func clearError(_ id: String) {
        errors[id] = nil
    }

    private func handle(_ paths: [String]) {
        var reloads = Set<String>()
        var dataChanges: [(String, String)] = []
        var listChanged = false
        let watched = root.resolvingSymlinksInPath()   // FSEvents 报的是解开符号链接后的路径
        for path in paths {
            switch SpaceChange.classify(path, root: watched) {
            case .page(let id): reloads.insert(id); listChanged = true
            case .data(let id, let rel): dataChanges.append((id, rel)); listChanged = true
            case .meta: listChanged = true
            case .ignored: break
            }
        }
        for id in reloads { reload(id) }
        for (id, rel) in dataChanges where !reloads.contains(id) { host.notifyData(id, path: rel) }
        if listChanged { refresh() }
    }
}

/// 递归盯一个目录,事件攒 0.3 秒一批交回主线程。
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor ([String]) -> Void

    init(path: String, onChange: @escaping @MainActor ([String]) -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let resolved = list.prefix(count).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            Task { @MainActor in watcher.onChange(resolved) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagNoDefer)
        // FSEvents 报的是解开符号链接后的真实路径;/private/var 之类与 standardized 路径对不上时按真实路径盯
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        stream = FSEventStreamCreate(nil, callback, &context, [real] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
