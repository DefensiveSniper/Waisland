import AppKit
import Combine

/// 编辑区的光标与行数:只有底栏看它,打字时不让整个文件标签跟着重算。
@MainActor
final class EditorCaret: ObservableObject {
    @Published var line = 1
    @Published var column = 1
    @Published var lineCount = 0
}

/// 列表里正在输入名字的那一行
enum FileNaming: Equatable {
    case create(parent: URL, folder: Bool)
    case rename(URL)
}

/// 一个文件标签的状态:右侧列表的根与展开、左侧在看的文件、编辑中的正文。
/// 挂在 RightPanelModel 上而不是视图里,切标签、收起面板都不丢没存的修改。
@MainActor
final class FileTabSession: ObservableObject {
    enum Mode { case preview, edit }

    /// 文件在别处被改了(或删了),而这边还有没存的修改
    enum ExternalChange: Equatable { case modified, deleted }

    /// 文件树此刻的展示状态:从列表另开文件标签时原样带过去,不跳目录、不折叠、不丢滚动位置
    struct TreeState {
        let folder: URL
        let expanded: Set<URL>
        let backStack: [URL]
        let forwardStack: [URL]
        let scrollY: CGFloat
        let listing: FolderListing
    }

    /// 重启后复原这个标签用的位置。不含正文:没存的修改退出前已经问过
    struct SavedState: Codable, Equatable, Sendable {
        var folder: URL
        var selection: URL?
        var expanded: [URL]
        var editing: Bool
        var scrollY: Double

        /// 标签指向的东西:在看的文件,没有就是文件夹
        var target: URL { selection ?? folder }

        /// 刚开、还没显示过的标签
        static func opened(_ url: URL) -> SavedState {
            var isDirectory: ObjCBool = false
            let isFolder = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
            return SavedState(folder: isFolder ? url : url.deletingLastPathComponent(),
                              selection: isFolder ? nil : url, expanded: [], editing: false, scrollY: 0)
        }

        func moved(from old: URL, to new: URL) -> SavedState {
            var state = self
            state.folder = FileTabSession.moved(folder, from: old, to: new)
            state.selection = selection.map { FileTabSession.moved($0, from: old, to: new) }
            state.expanded = expanded.map { FileTabSession.moved($0, from: old, to: new) }
            return state
        }
    }

    /// 右侧列表的根
    @Published private(set) var folder: URL { didSet { onStateChange?() } }
    /// 左侧在看的文件;nil 时只浏览
    @Published private(set) var selection: URL? {
        didSet {
            if selection != oldValue { marqueeOn = false }
            onStateChange?()
        }
    }
    /// 预览上的框选开着;换文件就关
    @Published var marqueeOn = false
    @Published private(set) var expanded: Set<URL> = [] { didSet { onStateChange?() } }
    @Published var mode: Mode = .preview {
        didSet {
            // 切到编辑就是要留着改:固定下来
            if mode == .edit { pinned = true }
            onStateChange?()
        }
    }
    /// 固定了(标签标题正体):列表里单击别的文件另开一个标签;没固定(斜体)时原地换文件
    @Published var pinned = false {
        didSet { if pinned != oldValue { notifyChange() } }
    }
    /// 选中文件读盘的结果:类型、编码与换行(存回去照原样)
    @Published private(set) var document: FilePreviewDocument?
    @Published private(set) var isDirty = false
    @Published private(set) var externalChange: ExternalChange?
    @Published var saveError: String?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var naming: FileNaming?
    /// 名字用不了的原因,显示在输入框下面
    @Published private(set) var namingError: String?

    /// 正文以编辑器为准:打字时写进来,不发布;整篇换掉(载入、重读、放弃修改)时 `loadToken` 变,
    /// 编辑器据此换掉自己的文字,不拿正文去比(比了会冲掉输入法正在组的字)
    private(set) var text = ""
    @Published private(set) var loadToken = 0
    private var savedText = ""

    let caret = EditorCaret()
    let listing = FolderListing()
    /// 持久化在会话上的撤销栈，切标签或收起面板再回来不丢撤销历史
    let undoManager = UndoManager()
    /// 代码预览与编辑器共用的滚动位置(两边行高、边距一致,同一个值就是同一行);换文件归零
    var scrollY: CGFloat = 0 {
        didSet { if scrollY != oldValue { onStateChange?() } }
    }
    /// 文件树列表当前的纵向滚动位置;从树里另开标签时带到新标签,避免列表跳回顶部
    var listScrollY: CGFloat = 0
    var pendingListScrollY: CGFloat?
    var pendingListReveal: URL?
    @Published private(set) var listScrollToken = 0
    /// 位置变了(文件夹、文件、展开、模式、滚动):标签存档要更新
    var onStateChange: (() -> Void)?
    /// 网页预览里点了外链:开进内置浏览器
    var openWeb: ((URL) -> Void)?
    /// 另开一个标签打开文件或文件夹(第二个参数:打开成固定的;第三个参数:从文件树打开文件时带去原树状态)
    var openInNewTab: ((URL, Bool, TreeState?) -> Void)?
    var sendToWAI: ((URL) -> Void)?
    var openTerminal: ((URL) -> Void)?
    /// 改了名、进了废纸篓:所有文件标签都要跟着变
    var onSelectFile: ((URL) -> Void)?
    var onSaved: ((URL) -> Void)?
    var onItemMoved: ((URL, URL) -> Void)?
    var onItemRemoved: ((URL) -> Void)?
    /// 输入框里现在的字;打字时不发布,不让列表跟着重算
    private(set) var namingDraft = ""
    private var namingDefault = ""
    private var namingBusy = false

    /// 标签跟着变:在看的文件(没有就是文件夹)、有没有没存的修改
    var onChange: ((URL, Bool) -> Void)?
    /// 弹主窗口的自绘确认框
    var confirm: ((ConfirmRequest) -> Void)?

    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var stamp: FileStamp?
    private var fileWatch: VnodeWatch?
    private var parentWatch: VnodeWatch?
    private var watchedInode: UInt64?
    private var watchedParent: URL?
    private var checkScheduled = false
    private var loadGeneration = 0

    /// 打开文件就定位到它所在的文件夹并选中;打开文件夹就从它开始浏览。
    /// `saved` 是重启前的位置:东西不在了就退到还在的最近一层文件夹;`inheriting` 保留来源标签的文件树状态
    init(url: URL, restoring saved: SavedState? = nil, inheriting tree: TreeState? = nil) {
        // 会话里的路径可能带 `..`、`~` 展开前的样子;规范一下,列表里才对得上选中行
        var url = URL(fileURLWithPath: (url.path as NSString).expandingTildeInPath).standardizedFileURL
        if saved != nil {
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
                url = url.deletingLastPathComponent()
            }
        }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if exists, isDirectory.boolValue {
            folder = url
        } else {
            let parent = url.deletingLastPathComponent()
            folder = FileManager.default.fileExists(atPath: parent.path)
                ? parent : FileManager.default.homeDirectoryForCurrentUser
            selection = url
        }
        if let saved { restore(saved) }
        if let tree {
            applyTreeState(tree)
        } else {
            listing.ensureLoaded(folder)
            expanded.forEach(listing.ensureLoaded)
        }
        if let selection { loadDocument(selection) }
    }

    var treeState: TreeState {
        TreeState(folder: folder, expanded: expanded, backStack: backStack, forwardStack: forwardStack,
                  scrollY: listScrollY, listing: listing)
    }

    /// 原样接管另一标签的文件树根、展开项、前进后退栈与滚动位置
    func applyTreeState(_ tree: TreeState) {
        naming = nil
        namingError = nil
        folder = tree.folder
        expanded = tree.expanded
        backStack = tree.backStack
        forwardStack = tree.forwardStack
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
        listScrollY = tree.scrollY
        pendingListReveal = nil
        pendingListScrollY = tree.scrollY > 0 ? tree.scrollY : nil
        listScrollToken += 1
        let visible = expanded.union([folder])
        listing.seed(from: tree.listing, keeping: visible)
        visible.forEach(listing.ensureLoaded)
        listing.keepWatching(visible)
    }

    private func restore(_ saved: SavedState) {
        func isFolder(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        if isFolder(saved.folder) { folder = saved.folder }
        let root = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        expanded = Set(saved.expanded.filter { $0.path.hasPrefix(root) && isFolder($0) })
        if selection != nil {
            mode = saved.editing ? .edit : .preview
            scrollY = saved.scrollY
        }
    }

    var savedState: SavedState {
        SavedState(folder: folder, selection: selection, expanded: expanded.sorted { $0.path < $1.path },
                   editing: mode == .edit, scrollY: Double(scrollY))
    }

    /// 标签上与路径条末尾显示的名字:文件用文件名,文件夹用访达里的名字
    var title: String {
        if let selection { return selection.lastPathComponent }
        return FileManager.default.displayName(atPath: folder.path)
    }

    /// 能编辑的:读得出文本的 Markdown 与代码/纯文本
    var isEditable: Bool {
        guard let document, document.url == selection, document.decoded != nil else { return false }
        switch document.kind {
        case .markdown, .code: return true
        default: return false
        }
    }

    var canMarquee: Bool {
        guard let document, document.url == selection else { return false }
        return document.kind.allowsMarquee
    }

    // MARK: 浏览

    /// 复用文件标签时只定位右侧列表，保留编辑器的正文、选区和撤销栈。
    func revealInList() {
        if let selection { navigate(to: selection.deletingLastPathComponent()) }
        pendingListScrollY = nil
        pendingListReveal = selection ?? folder
        listScrollToken += 1
    }

    func navigate(to folder: URL) {
        guard folder != self.folder else { return }
        backStack.append(self.folder)
        forwardStack.removeAll()
        setFolder(folder)
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(folder)
        setFolder(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(folder)
        setFolder(next)
    }

    private func setFolder(_ folder: URL) {
        naming = nil
        namingError = nil
        self.folder = folder
        expanded = []
        listScrollY = 0
        pendingListScrollY = 0
        pendingListReveal = nil
        listScrollToken += 1
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
        listing.ensureLoaded(folder)
        listing.keepWatching([folder])
        if selection == nil { notifyChange() }
    }

    func toggleExpanded(_ folder: URL) {
        if expanded.contains(folder) {
            expanded = expanded.filter { !$0.path.hasPrefix(folder.path + "/") && $0 != folder }
        } else {
            expanded.insert(folder)
            listing.ensureLoaded(folder)
        }
        listing.keepWatching(expanded.union([self.folder]))
    }

    /// 列表里单击文件:固定的标签另开一个(没固定的)标签并跳过去,没固定的原地换
    func openFromList(_ url: URL) {
        guard url != selection else { return }
        if pinned, selection != nil {
            openInNewTab?(url, false, treeState)
        } else {
            requestSelect(url)
        }
    }

    /// 列表里双击文件:把显示它的那个标签固定下来
    func pinFromList(_ url: URL) {
        if url == selection {
            pinned = true
        } else {
            openInNewTab?(url, true, treeState)
        }
    }

    /// 在列表里点了一个文件:有没存的修改先问
    func requestSelect(_ url: URL, mode: Mode = .preview) {
        guard url != selection else { return }
        guardUnsaved { [weak self] in self?.select(url, mode: mode) }
    }

    private func select(_ url: URL, mode: Mode) {
        onSelectFile?(url)
        selection = url
        self.mode = mode
        scrollY = 0
        externalChange = nil
        saveError = nil
        isDirty = false
        undoManager.removeAllActions()
        loadDocument(url)
        notifyChange()
    }

    // MARK: 右键:新建、改名、废纸篓、刷新

    func refresh() {
        listing.refresh(visible: expanded.union([folder]))
        checkDisk()
    }

    /// 在这个文件夹里出一行输入框;折叠着的先展开
    func beginCreate(folder isFolder: Bool, in parent: URL) {
        if parent != folder, !expanded.contains(parent) {
            expanded.insert(parent)
            listing.ensureLoaded(parent)
            listing.keepWatching(expanded.union([folder]))
        }
        namingDefault = FileOperations.defaultName(folder: isFolder, in: parent)
        namingDraft = namingDefault
        namingError = nil
        naming = .create(parent: parent, folder: isFolder)
    }

    func beginRename(_ url: URL) {
        namingDefault = url.lastPathComponent
        namingDraft = namingDefault
        namingError = nil
        naming = .rename(url)
    }

    func namingTextDidChange(_ text: String) {
        namingDraft = text
        if namingError != nil { namingError = nil }
    }

    func cancelNaming() {
        naming = nil
        namingError = nil
    }

    /// `leaving`:点到了框外。没动过默认名就当没建;出错时不留输入框,原因放到提示条上
    func commitNaming(leaving: Bool) {
        guard let current = naming, !namingBusy else { return }
        let name = namingDraft
        let unchanged = name.trimmingCharacters(in: .whitespacesAndNewlines) == namingDefault
        if case .rename = current, unchanged { return cancelNaming() }
        if leaving, unchanged { return cancelNaming() }
        namingBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { namingBusy = false }
            do {
                try await perform(current, name: name)
                if naming == current { cancelNaming() }
            } catch {
                guard naming == current else { return }
                if leaving {
                    cancelNaming()
                    saveError = error.localizedDescription
                } else {
                    namingError = error.localizedDescription
                }
            }
        }
    }

    private func perform(_ naming: FileNaming, name: String) async throws {
        switch naming {
        case .create(let parent, let isFolder):
            let created = try await Task.detached(priority: .userInitiated) {
                isFolder ? try FileOperations.createFolder(named: name, in: parent)
                         : try FileOperations.createFile(named: name, in: parent)
            }.value
            await listing.reload(parent)
            // 新文件是空的,直接进编辑
            if !isFolder { requestSelect(created, mode: .edit) }
        case .rename(let url):
            let renamed = try await Task.detached(priority: .userInitiated) {
                try FileOperations.rename(url, to: name)
            }.value
            onItemMoved?(url, renamed)
            await listing.reloadParent(of: renamed)
        }
    }

    /// 里面有没存的修改先问;废纸篓里还找得回来,不再多弹一次确认
    func moveToTrash(_ url: URL) {
        let trash: () -> Void = { [weak self] in self?.performTrash(url) }
        if let selection, Self.path(selection, isInside: url) {
            guardUnsaved(then: trash)
        } else {
            trash()
        }
    }

    private func performTrash(_ url: URL) {
        Task { @MainActor [weak self] in
            do {
                _ = try await Task.detached(priority: .userInitiated) { try FileOperations.trash(url) }.value
            } catch {
                self?.saveError = error.localizedDescription
                return
            }
            guard let self else { return }
            onItemRemoved?(url)
            await listing.reloadParent(of: url)
        }
    }

    nonisolated static func path(_ url: URL, isInside container: URL) -> Bool {
        url.path == container.path || url.path.hasPrefix(container.path + "/")
    }

    /// `old` 改名成 `new` 之后,这个路径现在在哪
    nonisolated static func moved(_ url: URL, from old: URL, to new: URL) -> URL {
        guard path(url, isInside: old) else { return url }
        return URL(fileURLWithPath: new.path + url.path.dropFirst(old.path.count), isDirectory: url.hasDirectoryPath)
    }

    /// 某个文件或文件夹改了名:根、展开、前进后退与在看的文件都换到新路径,没存的修改跟着走
    func itemMoved(from old: URL, to new: URL) {
        func moved(_ url: URL) -> URL { Self.moved(url, from: old, to: new) }
        backStack = backStack.map(moved)
        forwardStack = forwardStack.map(moved)
        let rootMoved = Self.path(folder, isInside: old)
        if rootMoved { folder = moved(folder) }
        expanded = Set(expanded.map(moved))
        for visible in expanded.union([folder]) { listing.ensureLoaded(visible) }
        listing.keepWatching(expanded.union([folder]))
        if let selection, Self.path(selection, isInside: old) {
            follow(to: moved(selection))
        } else if rootMoved, selection == nil {
            notifyChange()
        }
    }

    private func follow(to url: URL) {
        selection = url
        if let document, let decoded = document.decoded {
            let ext = url.pathExtension.lowercased()
            let kind: FilePreviewKind = FileLanguage.markdownExtensions.contains(ext)
                ? .markdown : .code(language: FileLanguage.forFile(url)?.id)
            self.document = FilePreviewDocument(url: url, kind: kind, decoded: decoded)
            watchFile(url, inode: stamp?.inode)
        }
        // 没改过的按新扩展名重读一次(比如改成了图片)
        if !isDirty { loadDocument(url) }
        notifyChange()
    }

    /// 东西进了废纸篓:在看它就退回只浏览;还有没存的修改时留着,由提示条问
    func itemRemoved(_ url: URL) {
        let kept = expanded.filter { !Self.path($0, isInside: url) }
        if kept != expanded {
            expanded = kept
            listing.keepWatching(expanded.union([folder]))
        }
        guard let selection, Self.path(selection, isInside: url), !isDirty else { return }
        loadGeneration += 1
        fileWatch?.cancel()
        parentWatch?.cancel()
        fileWatch = nil
        parentWatch = nil
        watchedInode = nil
        watchedParent = nil
        stamp = nil
        self.selection = nil
        document = nil
        text = ""
        savedText = ""
        undoManager.removeAllActions()
        loadToken += 1
        mode = .preview
        scrollY = 0
        externalChange = nil
        notifyChange()
    }

    // MARK: 读盘与外部改动

    private func loadDocument(_ url: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        Task { @MainActor [weak self] in
            let (document, stamp) = await Task.detached(priority: .userInitiated) {
                (FilePreviewDocument.load(url), FileStamp.read(url))
            }.value
            guard let self, loadGeneration == generation, selection == url else { return }
            // 重读的路上又打了字:不拿盘上的盖掉,改成出提示条让人选
            if isDirty, self.document?.url == url {
                externalChange = stamp == nil ? .deleted : .modified
                return
            }
            apply(document, stamp: stamp)
        }
    }

    private func apply(_ document: FilePreviewDocument, stamp: FileStamp?) {
        self.document = document
        text = document.decoded?.text ?? ""
        savedText = text
        undoManager.removeAllActions()
        loadToken += 1
        self.stamp = stamp
        externalChange = nil
        if isDirty {
            isDirty = false
            notifyChange()
        }
        watchFile(document.url, inode: stamp?.inode)
    }

    /// 盯文件本身(原地写入)和它所在的文件夹(编辑器先写临时文件再换上去,文件本身的盯梢就失效了)
    private func watchFile(_ url: URL, inode: UInt64?) {
        if watchedInode != inode || fileWatch == nil {
            fileWatch?.cancel()
            fileWatch = VnodeWatch(path: url.path) { [weak self] _ in self?.scheduleDiskCheck() }
            watchedInode = inode
        }
        let parent = url.deletingLastPathComponent()
        if watchedParent != parent {
            parentWatch?.cancel()
            parentWatch = VnodeWatch(path: parent.path, events: [.write, .rename, .delete]) { [weak self] _ in
                self?.scheduleDiskCheck()
            }
            watchedParent = parent
        }
    }

    private func scheduleDiskCheck() {
        guard !checkScheduled else { return }
        checkScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            checkScheduled = false
            checkDisk()
        }
    }

    /// 修改时间、大小、inode 有一样变了才算改过;自己刚存的已记在 `stamp` 里,不会当成别处的改动
    private func checkDisk() {
        guard let url = selection, document?.url == url else { return }
        let current = FileStamp.read(url)
        guard current != stamp else { return }
        if let inode = current?.inode, inode != watchedInode { watchFile(url, inode: inode) }
        if isDirty {
            externalChange = current == nil ? .deleted : .modified
        } else {
            loadDocument(url)
        }
    }

    /// 提示条上的「载入新版本」:丢掉这边的修改,读盘上的
    func loadExternalVersion() {
        guard let url = selection else { return }
        externalChange = nil
        isDirty = false
        notifyChange()
        loadDocument(url)
    }

    /// 提示条上的「保留我的」:之后存下去就盖掉别处的改动
    func keepMine() {
        guard let url = selection else { return }
        stamp = FileStamp.read(url)
        externalChange = nil
    }

    // MARK: 编辑与保存

    /// 编辑器每改一次调一次
    func editorDidChange(_ newText: String) {
        text = newText
        let dirty = newText != savedText
        if dirty != isDirty {
            isDirty = dirty
            // 动手改了:固定下来
            if dirty { pinned = true }
            notifyChange()
        }
    }

    /// ⌘S。存不进去时把原因挂在 `saveError`,返回 false
    @discardableResult
    func save() -> Bool {
        guard isDirty, let url = selection, let document, document.url == url,
              let decoded = document.decoded else { return !isDirty }
        // 盘上的已经不是读进来(或「保留我的」时)的样子:别悄悄盖掉,先出提示条
        let onDisk = FileStamp.read(url)
        guard onDisk == stamp else {
            externalChange = onDisk == nil ? .deleted : .modified
            return false
        }
        guard let data = FilePreviewText.encode(text, like: decoded) else {
            saveError = "这个文件是 \(decoded.encodingName) 编码，存不下新输入的字符"
            return false
        }
        do {
            try FilePreviewText.write(data, to: url)
        } catch {
            saveError = "存不进去：\(error.localizedDescription)"
            return false
        }
        let updated = FilePreviewText.Decoded(text: text, encodingName: decoded.encodingName,
                                              lineCount: FilePreviewText.lineCount(text),
                                              encoding: decoded.encoding, bom: decoded.bom, crlf: decoded.crlf)
        var saved = FilePreviewDocument(url: url, kind: document.kind, decoded: updated)
        if document.kind == .markdown, let split = MarkdownFrontMatter.split(text) {
            saved.frontMatter = split.fields
            saved.markdownBody = split.body
        }
        self.document = saved
        savedText = text
        saveError = nil
        externalChange = nil
        stamp = FileStamp.read(url)
        if let inode = stamp?.inode { watchFile(url, inode: inode) }
        isDirty = false
        notifyChange()
        onSaved?(url)
        return true
    }

    /// 「不保存」:回到上次存下的样子
    func discardChanges() {
        guard isDirty else { return }
        text = savedText
        undoManager.removeAllActions()
        loadToken += 1
        isDirty = false
        externalChange = nil
        notifyChange()
    }

    /// 有没存的修改时先弹「保存 / 不保存 / 取消」,选了前两个才接着做
    func guardUnsaved(then proceed: @escaping () -> Void) {
        guard isDirty, let confirm else {
            proceed()
            return
        }
        confirm(ConfirmRequest(
            title: "要存下对「\(title)」的修改吗？",
            message: "不保存的话，这次的改动会丢掉。",
            confirmTitle: "保存",
            destructive: false,
            secondaryTitle: "不保存",
            secondaryAction: { [weak self] in
                self?.discardChanges()
                proceed()
            },
            action: { [weak self] in
                if self?.save() == true { proceed() }
            }))
    }

    /// 关标签时调:停掉所有盯梢
    func tearDown() {
        fileWatch?.cancel()
        parentWatch?.cancel()
        listing.stop()
        undoManager.removeAllActions()
    }

    func notifyChange() {
        onChange?(selection ?? folder, isDirty)
    }
}

/// 判断文件有没有在别处被改过的指纹
struct FileStamp: Equatable {
    let modified: Date?
    let size: Int64?
    let inode: UInt64?

    nonisolated static func read(_ url: URL) -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return FileStamp(modified: attributes[.modificationDate] as? Date,
                         size: (attributes[.size] as? NSNumber)?.int64Value,
                         inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
}
