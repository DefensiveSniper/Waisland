import Foundation

/// 盯一个文件或文件夹的 vnode 事件,事件回到主线程。文件夹的 `.write` 只在里面增删改名时来。
final class VnodeWatch {
    private var source: DispatchSourceFileSystemObject?

    init?(path: String,
          events: DispatchSource.FileSystemEvent = [.write, .delete, .rename, .extend, .attrib],
          handler: @escaping @MainActor (DispatchSource.FileSystemEvent) -> Void) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        source.setEventHandler { [weak source] in
            guard let mask = source?.data else { return }
            MainActor.assumeIsolated { handler(mask) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func cancel() {
        source?.cancel()
        source = nil
    }

    deinit { source?.cancel() }
}

/// 列表里的一项。读文件夹时一次带齐,画列表不再碰盘。
struct FolderEntry: Identifiable, Equatable {
    let url: URL
    let name: String
    /// 能展开的文件夹;`.app` 这类包当文件
    let isFolder: Bool
    let modified: Date?
    let size: Int64?
    var id: URL { url }
}

enum FolderRead: Equatable {
    case loaded([FolderEntry])
    case denied
    case missing
}

/// 右侧列表的读盘:只读展开到的那一层,在后台读,读过的留着;
/// 只盯着根与展开着的文件夹,里面有增删改名才重读那一层。
@MainActor
final class FolderListing: ObservableObject {
    @Published private(set) var reads: [URL: FolderRead] = [:]
    private var generations: [URL: Int] = [:]
    private var watches: [URL: VnodeWatch] = [:]
    private var pending: Set<URL> = []

    /// 从来源标签继承已读缓存,避免另开标签时文件树先空白一帧再重画
    func seed(from other: FolderListing, keeping folders: Set<URL>) {
        for folder in folders {
            if let cached = other.reads[folder] {
                reads[folder] = cached
            }
        }
    }

    /// 还没读过就读;并开始盯它。之前没盯着的这段时间里可能变过,读过的也重读一次
    func ensureLoaded(_ folder: URL) {
        if watches[folder] == nil || (reads[folder] == nil && generations[folder] == nil) { load(folder) }
        if watches[folder] == nil {
            watches[folder] = VnodeWatch(path: folder.path, events: [.write, .delete, .rename]) { [weak self] _ in
                self?.scheduleReload(folder)
            }
        }
    }

    /// 只留这些文件夹的盯梢(根与展开着的);读到的内容照旧缓存
    func keepWatching(_ folders: Set<URL>) {
        for folder in watches.keys where !folders.contains(folder) {
            watches.removeValue(forKey: folder)?.cancel()
        }
    }

    func stop() {
        watches.values.forEach { $0.cancel() }
        watches.removeAll()
    }

    /// 「刷新」:重读看得见的这几层,其余缓存丢掉,下次展开时再读
    func refresh(visible: Set<URL>) {
        for folder in Set(reads.keys).subtracting(visible) {
            reads.removeValue(forKey: folder)
            generations.removeValue(forKey: folder)
        }
        visible.forEach(load)
    }

    /// 重读这个东西所在的那一层(列表的键可能带或不带结尾斜杠,按路径找)
    func reloadParent(of url: URL) async {
        let parent = url.deletingLastPathComponent().path
        for folder in reads.keys where folder.path == parent { await reload(folder) }
    }

    private func scheduleReload(_ folder: URL) {
        guard pending.insert(folder).inserted else { return }
        // 一次保存常常连着几个事件,攒 0.2 秒读一次
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self else { return }
            pending.remove(folder)
            load(folder)
        }
    }

    private func load(_ folder: URL) {
        Task { @MainActor [weak self] in await self?.reload(folder) }
    }

    /// 读完才返回:新建、改名后等它,列表里不会先空一下
    func reload(_ folder: URL) async {
        let generation = (generations[folder] ?? 0) + 1
        generations[folder] = generation
        let read = await Task.detached(priority: .userInitiated) { Self.read(folder) }.value
        guard generations[folder] == generation else { return }
        if reads[folder] != read { reads[folder] = read }
    }

    nonisolated private static let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
                                                 .contentModificationDateKey, .fileSizeKey, .localizedNameKey]

    /// 只列这一层,不往下读(否则主目录一打开就会替桌面、文稿、下载弹授权)
    nonisolated static func read(_ folder: URL) -> FolderRead {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                               options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .denied
        }
        // 枚举结果可能换成卷上的物理路径，树节点沿用用户进入的父目录以匹配选区。
        let rebase = urls.first?.deletingLastPathComponent().path != folder.path
        let entries = urls.map { url -> FolderEntry in
            let values = try? url.resourceValues(forKeys: Set(keys))
            var isFolder = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
            if values?.isSymbolicLink == true {
                var isDirectory: ObjCBool = false
                isFolder = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue && !url.pathExtension.lowercased().hasSuffix("app")
            }
            // 文件夹用访达里的名字(Desktop → 桌面);文件名照原样,带扩展名
            let name = isFolder ? (values?.localizedName ?? url.lastPathComponent) : url.lastPathComponent
            let entryURL = rebase ? folder.appendingPathComponent(url.lastPathComponent, isDirectory: url.hasDirectoryPath) : url
            return FolderEntry(url: entryURL, name: name, isFolder: isFolder,
                               modified: values?.contentModificationDate,
                               size: isFolder ? nil : values?.fileSize.map(Int64.init))
        }
        return .loaded(entries.sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        })
    }
}
