import AppKit
import Combine
import UniformTypeIdentifiers

/// 列表按哪一列排：点表头切换，再点同一列反序；文件夹始终排在文件前面。
enum FileListSort: String {
    case name, modified, size

    var defaultAscending: Bool { self == .name }

    func sorted(_ entries: [FolderEntry], ascending: Bool) -> [FolderEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            let order: ComparisonResult
            switch self {
            case .name: order = lhs.name.localizedStandardCompare(rhs.name)
            case .modified: order = Self.compare(lhs.modified ?? .distantPast, rhs.modified ?? .distantPast)
            case .size: order = Self.compare(lhs.size ?? -1, rhs.size ?? -1)
            }
            if order == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : lhs > rhs ? .orderedDescending : .orderedSame
    }
}

/// 列表与标签上的文件图标：只看扩展名，不碰盘。
enum FileSymbol {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: (symbol: String, tint: NSColor)] = [:]

        func value(for key: String, compute: () -> (symbol: String, tint: NSColor)) -> (symbol: String, tint: NSColor) {
            lock.lock()
            if let hit = map[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let computed = compute()
            lock.lock()
            if map.count >= 512 { map.removeAll(keepingCapacity: true) }
            map[key] = computed
            lock.unlock()
            return computed
        }
    }

    private static let cache = Cache()

    static func forEntry(_ entry: FolderEntry) -> (symbol: String, tint: NSColor) {
        if entry.isFolder { return ("folder", RightPanelNSInk.code) }
        return forFile(entry.url)
    }

    static func forFile(_ url: URL) -> (symbol: String, tint: NSColor) {
        let ext = url.pathExtension.lowercased()
        let key = ext.isEmpty ? "name:" + url.lastPathComponent.lowercased() : ext
        return cache.value(for: key) {
            if FileLanguage.markdownExtensions.contains(ext) { return ("doc.text", RightPanelNSInk.secondaryText) }
            if FileLanguage.forFile(url) != nil {
                return ("chevron.left.forwardslash.chevron.right", RightPanelNSInk.code)
            }
            if let type = UTType(filenameExtension: ext) {
                if type.conforms(to: .application) || type.conforms(to: .applicationBundle) {
                    return ("app", RightPanelNSInk.secondaryText)
                }
                if type.conforms(to: .image) { return ("photo", RightPanelNSInk.secondaryText) }
                if type.conforms(to: .pdf) { return ("doc.richtext", RightPanelNSInk.secondaryText) }
                if type.conforms(to: .audiovisualContent) { return ("film", RightPanelNSInk.secondaryText) }
                if type.conforms(to: .archive) || type.conforms(to: .diskImage) {
                    return ("archivebox", RightPanelNSInk.secondaryText)
                }
            }
            return ("doc", RightPanelNSInk.secondaryText)
        }
    }
}

/// 列表里的修改日期：窄时「今天」「11/18」，拖宽后写全。
enum FileListDate {
    private static let short: DateFormatter = formatter("M/d")
    private static let shortYear: DateFormatter = formatter("yy/M/d")
    private static let time: DateFormatter = formatter("HH:mm")
    private static let long: DateFormatter = formatter("M月d日 HH:mm")
    private static let longYear: DateFormatter = formatter("yyyy年M月d日")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = format
        return formatter
    }

    static func text(_ date: Date?, detailed: Bool) -> String {
        guard let date else { return "--" }
        let calendar = Calendar.current
        let sameYear = calendar.isDate(date, equalTo: Date(), toGranularity: .year)
        if calendar.isDateInToday(date) { return detailed ? "今天 " + time.string(from: date) : "今天" }
        if calendar.isDateInYesterday(date) { return detailed ? "昨天 " + time.string(from: date) : "昨天" }
        if detailed { return sameYear ? long.string(from: date) : longYear.string(from: date) }
        return sameYear ? short.string(from: date) : shortYear.string(from: date)
    }
}

// MARK: - 原生 NSTableView 文件树

@MainActor
final class FileListNSView: FlippedNSView, NSTableViewDataSource, NSTableViewDelegate, ContextMenuHandling {
    private static let sortKeyDefaultsKey = "desktop.fileTab.sortKey"
    private static let sortAscDefaultsKey = "desktop.fileTab.sortAscending"
    private static let sortDidChangeNotification = Notification.Name("wai.fileList.sortDidChange")
    private static let rowHeight: CGFloat = 24
    private static let verticalInset: CGFloat = 4

    fileprivate enum Row {
        case entry(FolderEntry, depth: Int)
        case note(String, parent: URL, depth: Int)
        case naming(folder: Bool, depth: Int)
        case namingError(String, depth: Int)

        var id: String {
            switch self {
            case .entry(let entry, _): return entry.url.path
            case .note(_, let parent, _): return "note:" + parent.path
            case .naming: return "naming"
            case .namingError: return "naming-error"
            }
        }
    }

    let session: FileTabSession
    private let headerView = FlippedNSView()
    private let backButton: WaiIconButton
    private let forwardButton: WaiIconButton
    private let nameSortButton = FileSortHeaderButton(title: "名称", key: .name)
    private let dateSortButton = FileSortHeaderButton(title: "修改日期", key: .modified)
    private let sizeSortButton = FileSortHeaderButton(title: "大小", key: .size)

    private let scrollView = NSScrollView()
    private let tableView = FileTreeTableView()
    private let noticeLabel = NSTextField(labelWithString: "")

    private var rows: [Row] = []
    private var hoveredRow: Int = -1
    private var menuTarget: URL?
    // 目录高亮只属于文件树，预览区继续保留正在编辑的文档。
    private var selectedFolder: URL?
    private var highlightedItem: URL? { selectedFolder ?? session.selection }
    private var lastDetailed = false
    private var lastLayoutSize: CGSize = .zero
    private var activeNaming: FileNaming?
    private var activeNamingField: NamingTextField?
    private var activeNamingChrome: NamingFieldChromeView?
    private var isRestoringScroll = false

    private var boundsObserver: NSObjectProtocol?
    private var sortObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []

    private var sort: FileListSort {
        get { FileListSort(rawValue: UserDefaults.standard.string(forKey: Self.sortKeyDefaultsKey) ?? "") ?? .name }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.sortKeyDefaultsKey) }
    }

    private var sortAscending: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.sortAscDefaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.sortAscDefaultsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.sortAscDefaultsKey) }
    }

    private var detailed: Bool { bounds.width >= 300 }

    init(session: FileTabSession) {
        self.session = session
        backButton = WaiIconButton(symbol: "chevron.left", help: "后退", pointSize: 10, weight: .semibold, side: 20)
        forwardButton = WaiIconButton(symbol: "chevron.right", help: "前进", pointSize: 10, weight: .semibold, side: 20)
        super.init(frame: .zero)

        clipsToBounds = true
        backButton.action = { [weak session] in session?.goBack() }
        forwardButton.action = { [weak session] in session?.goForward() }

        for btn in [nameSortButton, dateSortButton, sizeSortButton] {
            btn.onClick = { [weak self] key in self?.toggleSort(key) }
        }

        headerView.addSubview(backButton)
        headerView.addSubview(forwardButton)
        headerView.addSubview(nameSortButton)
        headerView.addSubview(dateSortButton)
        headerView.addSubview(sizeSortButton)
        addSubview(headerView)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.onHoverRowChanged = { [weak self] next in self?.setHoveredRow(next) }
        tableView.onRowClicked = { [weak self] row, event in self?.handleRowClick(row: row, event: event) }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: Self.verticalInset, left: 0, bottom: Self.verticalInset, right: 0)
        addSubview(scrollView)

        noticeLabel.font = .systemFont(ofSize: 12)
        noticeLabel.textColor = RightPanelNSInk.tertiaryText
        noticeLabel.alignment = .center
        noticeLabel.isHidden = true
        addSubview(noticeLabel)

        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScrollBoundsChanged() }
        }

        sortObserver = NotificationCenter.default.addObserver(
            forName: Self.sortDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHeader()
                self?.rebuildRows(preserveNamingFocus: false)
            }
        }

        bindSession()
        updateHeader()
        if let naming = session.naming {
            handleNamingChanged(naming)
        } else {
            rebuildRows(preserveNamingFocus: false)
        }
        scheduleScrollRestoreIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let sortObserver { NotificationCenter.default.removeObserver(sortObserver) }
    }

    private func bindSession() {
        session.listing.$reads
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.rebuildRows(preserveNamingFocus: true) }
            .store(in: &cancellables)

        session.$folder
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.selectedFolder = nil
                self?.rebuildRows(preserveNamingFocus: false)
            }
            .store(in: &cancellables)

        session.$expanded
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.rebuildRows(preserveNamingFocus: true) }
            .store(in: &cancellables)

        session.$selection
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.selectedFolder = nil
                self?.refreshVisibleSelectionStates()
            }
            .store(in: &cancellables)

        session.$isDirty
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshVisibleSelectionStates() }
            .store(in: &cancellables)

        session.$canGoBack
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateHeader() }
            .store(in: &cancellables)

        session.$canGoForward
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateHeader() }
            .store(in: &cancellables)

        session.$naming
            .receive(on: DispatchQueue.main)
            .sink { [weak self] naming in self?.handleNamingChanged(naming) }
            .store(in: &cancellables)

        session.$namingError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleNamingErrorChanged() }
            .store(in: &cancellables)

        session.$listScrollToken
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleScrollRestoreIfNeeded() }
            .store(in: &cancellables)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            scheduleScrollRestoreIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        // 滑出/滑入动画仅平移 x，宽高不变时跳过表头与列宽重排
        guard abs(size.width - lastLayoutSize.width) > 0.5 || abs(size.height - lastLayoutSize.height) > 0.5 else {
            return
        }
        lastLayoutSize = size
        let w = size.width
        let h = size.height

        headerView.frame = NSRect(x: 0, y: 0, width: w, height: 30)
        layoutHeader(width: w)

        let bodyRect = NSRect(x: 0, y: 30, width: w, height: max(0, h - 30))
        scrollView.frame = bodyRect
        if let col = tableView.tableColumns.first, abs(col.width - w) > 0.5 {
            col.width = w
        }

        let noticeH = ceil(noticeLabel.intrinsicContentSize.height)
        noticeLabel.frame = NSRect(x: 12, y: 30 + 24, width: max(0, w - 24), height: noticeH)
        if session.pendingListReveal != nil { scheduleScrollRestoreIfNeeded() }

        let isDetailed = detailed
        if isDetailed != lastDetailed {
            lastDetailed = isDetailed
            updateHeader()
            refreshVisibleEntryStates()
        }
    }

    private func layoutHeader(width w: CGFloat) {
        let navY: CGFloat = 5
        backButton.frame = NSRect(x: 4, y: navY, width: 20, height: 20)
        forwardButton.frame = NSRect(x: 4 + 20 + 6, y: navY, width: 20, height: 20)

        let colsX: CGFloat = 4 + 20 + 6 + 20 + 2
        let colsW = max(0, w - colsX - 8)
        let showSize = detailed
        sizeSortButton.isHidden = !showSize
        dateSortButton.title = w < 204 ? "日期" : "修改日期"

        let buttons: [FileSortHeaderButton] = showSize
            ? [nameSortButton, dateSortButton, sizeSortButton]
            : [nameSortButton, dateSortButton]
        let spacing: CGFloat = 6
        let eachW = max(20, (colsW - spacing * CGFloat(buttons.count - 1)) / CGFloat(buttons.count))
        var x = colsX
        for btn in buttons {
            btn.frame = NSRect(x: x, y: 4, width: eachW, height: 22)
            x += eachW + spacing
        }
    }

    private func updateHeader() {
        backButton.isEnabled = session.canGoBack
        forwardButton.isEnabled = session.canGoForward
        let current = sort
        let asc = sortAscending
        nameSortButton.configure(active: current == .name, ascending: asc)
        dateSortButton.configure(active: current == .modified, ascending: asc)
        sizeSortButton.configure(active: current == .size, ascending: asc)
    }

    private func toggleSort(_ key: FileListSort) {
        if sort == key {
            sortAscending.toggle()
        } else {
            sort = key
            sortAscending = key.defaultAscending
        }
        NotificationCenter.default.post(name: Self.sortDidChangeNotification, object: nil)
    }

    // MARK: 数据构建与局部刷新

    private func isCreating(in parent: URL) -> Bool {
        if case .create(let target, _)? = session.naming { return target == parent }
        return false
    }

    private func computeRows(from entries: [FolderEntry]) -> [Row] {
        var result: [Row] = []
        let currentSort = sort
        let asc = sortAscending
        func addNaming(_ isFolder: Bool, depth: Int) {
            result.append(.naming(folder: isFolder, depth: depth))
            if let error = session.namingError { result.append(.namingError(error, depth: depth)) }
        }
        func add(_ entries: [FolderEntry], parent: URL, depth: Int) {
            // 默认名称升序已在后台读盘时排好，避免主线程重复排序
            let sorted = (currentSort == .name && asc) ? entries : currentSort.sorted(entries, ascending: asc)
            var namingAt: Int?
            var namingFolder = false
            if case .create(let target, let isFolder)? = session.naming, target == parent {
                namingFolder = isFolder
                namingAt = isFolder ? 0 : (sorted.firstIndex { !$0.isFolder } ?? sorted.count)
            }
            for (index, entry) in sorted.enumerated() {
                if index == namingAt { addNaming(namingFolder, depth: depth) }
                result.append(.entry(entry, depth: depth))
                guard entry.isFolder, session.expanded.contains(entry.url) else { continue }
                let child = depth + 1
                switch session.listing.reads[entry.url] {
                case .loaded(let children)?:
                    if children.isEmpty, !isCreating(in: entry.url) {
                        result.append(.note("空文件夹", parent: entry.url, depth: child))
                    } else {
                        add(children, parent: entry.url, depth: child)
                    }
                case let read:
                    if case .create(let target, let isFolder)? = session.naming, target == entry.url {
                        addNaming(isFolder, depth: child)
                    }
                    let text = read == .denied ? "没有权限读取" : read == .missing ? "找不到这个文件夹" : "读取中…"
                    result.append(.note(text, parent: entry.url, depth: child))
                }
            }
            if namingAt == sorted.count { addNaming(namingFolder, depth: depth) }
        }
        add(entries, parent: session.folder, depth: 0)
        return result
    }

    private func rebuildRows(preserveNamingFocus: Bool) {
        switch session.listing.reads[session.folder] {
        case nil:
            rows = []
            noticeLabel.isHidden = true
            scrollView.isHidden = true
            tableView.reloadData()
        case .denied?:
            rows = []
            noticeLabel.stringValue = "没有权限读取这个文件夹"
            noticeLabel.isHidden = false
            scrollView.isHidden = true
            tableView.reloadData()
        case .missing?:
            rows = []
            noticeLabel.stringValue = "找不到这个文件夹"
            noticeLabel.isHidden = false
            scrollView.isHidden = true
            tableView.reloadData()
        case .loaded(let entries)?:
            if entries.isEmpty, !isCreating(in: session.folder) {
                rows = []
                noticeLabel.stringValue = "空文件夹"
                noticeLabel.isHidden = false
                scrollView.isHidden = true
                tableView.reloadData()
            } else {
                noticeLabel.isHidden = true
                scrollView.isHidden = false
                let next = computeRows(from: entries)
                if let selectedFolder, !next.contains(where: { $0.id == selectedFolder.path }) {
                    self.selectedFolder = nil
                }
                if preserveNamingFocus, activeNaming != nil, activeNaming == session.naming,
                   next.map(\.id) == rows.map(\.id) {
                    return
                }
                rows = next
                tableView.reloadData()
            }
        }
        // 展开与目录读取都会重建行，静止指针不会再触发 mouseMoved。
        tableView.reconcileHover()
        scheduleScrollRestoreIfNeeded()
    }

    private func handleNamingChanged(_ naming: FileNaming?) {
        if naming != activeNaming {
            activeNamingField?.stopWatchingClicks()
            activeNamingField = nil
            activeNamingChrome = nil
            activeNaming = naming
            if let naming {
                let selectsStem: Bool
                switch naming {
                case .create(_, let folder): selectsStem = !folder
                case .rename(let url):
                    var isDir: ObjCBool = false
                    let isFolder = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
                    selectsStem = !isFolder
                }
                let field = NamingTextField(session: session, selectsStem: selectsStem)
                let chrome = NamingFieldChromeView(field: field, hasError: session.namingError != nil)
                activeNamingField = field
                activeNamingChrome = chrome
            }
        }
        rebuildRows(preserveNamingFocus: false)
        if let naming {
            let targetID: String
            if case .rename(let url) = naming { targetID = url.path } else { targetID = "naming" }
            if let idx = rows.firstIndex(where: { $0.id == targetID }) {
                DispatchQueue.main.async { [weak self] in
                    self?.tableView.scrollRowToVisible(idx)
                }
            }
        }
    }

    private func handleNamingErrorChanged() {
        let hasError = session.namingError != nil
        activeNamingChrome?.setHasError(hasError)
        guard case .loaded(let entries)? = session.listing.reads[session.folder] else { return }
        let oldCount = rows.count
        let oldErrorIndex = rows.firstIndex { if case .namingError = $0 { return true }; return false }
        let nextRows = computeRows(from: entries)
        let newErrorIndex = nextRows.firstIndex { if case .namingError = $0 { return true }; return false }
        let tableCount = tableView.numberOfRows
        // 仅在表行数同步且仅增删错误行时做局部更新，避免命名输入框失焦
        if !scrollView.isHidden, tableCount == oldCount {
            rows = nextRows
            if oldErrorIndex == nil, let insertAt = newErrorIndex,
               nextRows.count == oldCount + 1, insertAt <= tableCount {
                tableView.insertRows(at: IndexSet(integer: insertAt), withAnimation: [])
                return
            }
            if let removeAt = oldErrorIndex, newErrorIndex == nil,
               nextRows.count == oldCount - 1, removeAt < tableCount {
                tableView.removeRows(at: IndexSet(integer: removeAt), withAnimation: [])
                return
            }
            if let idx = newErrorIndex, oldErrorIndex == idx, nextRows.count == oldCount, idx < tableCount {
                tableView.reloadData(forRowIndexes: IndexSet(integer: idx), columnIndexes: IndexSet(integer: 0))
                return
            }
        }
        rebuildRows(preserveNamingFocus: true)
    }

    private func refreshVisibleEntryStates() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            guard rows.indices.contains(row), case .entry(let entry, let depth) = rows[row],
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileListEntryCellView else {
                continue
            }
            configureEntryCell(cell, entry: entry, depth: depth, row: row)
        }
    }

    private func refreshVisibleSelectionStates() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            guard rows.indices.contains(row), case .entry(let entry, _) = rows[row],
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileListEntryCellView else {
                continue
            }
            cell.updateSelectionState(
                selected: highlightedItem == entry.url,
                dirty: session.selection == entry.url && session.isDirty,
                menuOpen: menuTarget == entry.url,
                hovering: hoveredRow == row
            )
        }
    }

    private func setHoveredRow(_ next: Int) {
        guard next != hoveredRow else { return }
        let prev = hoveredRow
        hoveredRow = next
        updateRowHighlight(prev)
        updateRowHighlight(next)
    }

    private func updateRowHighlight(_ row: Int) {
        guard rows.indices.contains(row), case .entry(let entry, _) = rows[row],
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileListEntryCellView else {
            return
        }
        cell.updateBackground(selected: highlightedItem == entry.url,
                              menuOpen: menuTarget == entry.url,
                              hovering: hoveredRow == row)
    }

    private func handleRowClick(row: Int, event: NSEvent) {
        guard rows.indices.contains(row), case .entry(let entry, _) = rows[row] else { return }
        if session.naming == .rename(entry.url) { return }
        if entry.isFolder {
            let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileListEntryCellView
            if cell?.hitsChevron(event.locationInWindow) == true {
                session.toggleExpanded(entry.url)
            } else if event.clickCount == 2 {
                session.navigate(to: entry.url)
            } else {
                selectedFolder = entry.url
                refreshVisibleSelectionStates()
                session.onSelectFile?(entry.url)
            }
        } else {
            selectedFolder = nil
            refreshVisibleSelectionStates()
            if event.clickCount == 2 { session.pinFromList(entry.url) } else { session.openFromList(entry.url) }
        }
    }

    // MARK: 滚动保存与恢复

    private func handleScrollBoundsChanged() {
        guard !isRestoringScroll, session.pendingListScrollY == nil else { return }
        let offset = max(0, scrollView.contentView.bounds.origin.y + Self.verticalInset)
        session.listScrollY = offset
    }

    func scheduleScrollRestoreIfNeeded() {
        guard session.pendingListScrollY != nil || session.pendingListReveal != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.restoreScrollPosition() }
    }

    private func restoreScrollPosition() {
        // 列表数据和标签挂载可先后到达，等行与视口都就绪再消费一次定位请求。
        if let url = session.pendingListReveal {
            guard !isHiddenOrHasHiddenAncestor, scrollView.bounds.height > 0,
                  let read = session.listing.reads[session.folder] else { return }
            guard case .loaded(let entries) = read, url == (session.selection ?? session.folder) else {
                session.pendingListReveal = nil
                return
            }
            let row = rows.firstIndex(where: { $0.id == url.path })
            if row == nil, entries.contains(where: { $0.url == url }) { return }
            session.pendingListReveal = nil
            selectedFolder = nil
            refreshVisibleSelectionStates()
            if let row { tableView.scrollRowToVisible(row) }
            return
        }
        guard let target = session.pendingListScrollY else { return }
        session.pendingListScrollY = nil
        let clip = scrollView.contentView
        let docHeight = scrollView.documentView?.frame.height ?? 0
        let maxOffset = max(0, docHeight + Self.verticalInset * 2 - clip.bounds.height)
        let clamped = min(max(0, target), maxOffset)
        let originY = clamped - Self.verticalInset
        isRestoringScroll = true
        if abs(clip.bounds.origin.y - originY) > 0.5 {
            clip.scroll(to: NSPoint(x: 0, y: originY))
            scrollView.reflectScrolledClipView(clip)
        }
        session.listScrollY = clamped
        isRestoringScroll = false
    }

    // MARK: ContextMenuHandling

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        let ptInSelf = convert(locationInWindow, from: nil)
        guard ptInSelf.y >= 30 else { return false }

        let readable: Bool
        var target: FolderEntry?
        if case .loaded = session.listing.reads[session.folder] {
            readable = true
            let ptInTable = tableView.convert(locationInWindow, from: nil)
            let row = tableView.row(at: ptInTable)
            if rows.indices.contains(row), case .entry(let entry, _) = rows[row] {
                target = entry
            }
        } else {
            readable = false
        }

        let items: [DeskMenuItem]
        if let target {
            items = target.isFolder ? FileListMenu.folder(target.url, session: session)
                                    : FileListMenu.file(target.url, session: session)
        } else {
            items = FileListMenu.blank(session: session, readable: readable)
        }

        setMenuTarget(target?.url)
        let screenPoint = window.convertPoint(toScreen: locationInWindow)
        FloatingMenu.present(items, anchor: NSRect(origin: screenPoint, size: .zero), host: window) { [weak self] in
            self?.setMenuTarget(nil)
        }
        return true
    }

    private func setMenuTarget(_ url: URL?) {
        let old = menuTarget
        menuTarget = url
        guard old != url else { return }
        for (idx, row) in rows.enumerated() {
            if case .entry(let entry, _) = row, entry.url == old || entry.url == url {
                updateRowHighlight(idx)
            }
        }
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { Self.rowHeight }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .entry(let entry, let depth):
            let id = NSUserInterfaceItemIdentifier("entry")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FileListEntryCellView)
                ?? FileListEntryCellView(identifier: id)
            configureEntryCell(cell, entry: entry, depth: depth, row: row)
            return cell
        case .note(let text, _, let depth):
            let id = NSUserInterfaceItemIdentifier("note")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FileListNoteCellView)
                ?? FileListNoteCellView(identifier: id)
            cell.configure(text: text, depth: depth, isError: false)
            return cell
        case .naming(let folder, let depth):
            let id = NSUserInterfaceItemIdentifier("naming")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FileListNamingCellView)
                ?? FileListNamingCellView(identifier: id)
            cell.configure(folder: folder, depth: depth, chrome: activeNamingChrome)
            return cell
        case .namingError(let text, let depth):
            let id = NSUserInterfaceItemIdentifier("error")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FileListNoteCellView)
                ?? FileListNoteCellView(identifier: id)
            cell.configure(text: text, depth: depth, isError: true)
            return cell
        }
    }

    private func configureEntryCell(_ cell: FileListEntryCellView, entry: FolderEntry, depth: Int, row: Int) {
        let renaming = session.naming == .rename(entry.url)
        cell.configure(
            entry: entry,
            depth: depth,
            detailed: detailed,
            expanded: session.expanded.contains(entry.url),
            selected: highlightedItem == entry.url,
            dirty: session.selection == entry.url && session.isDirty,
            menuOpen: menuTarget == entry.url,
            hovering: hoveredRow == row,
            namingChrome: renaming ? activeNamingChrome : nil
        )
    }
}

// MARK: - NSTableView 子类（行悬停、单击/双击与 Tooltip）

private final class FileTreeTableView: NSTableView {
    var onHoverRowChanged: ((Int) -> Void)?
    var onRowClicked: ((Int, NSEvent) -> Void)?

    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        onHoverRowChanged?(row(at: pt))
    }

    override func mouseExited(with event: NSEvent) {
        onHoverRowChanged?(-1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            onHoverRowChanged?(-1)
        } else {
            WaiHoverGate.register(self) { [weak self] in self?.reconcileHover() }
        }
    }

    func reconcileHover() {
        guard !WaiHoverGate.isSuppressed, let window, isPointerInsideHit else {
            onHoverRowChanged?(-1)
            return
        }
        onHoverRowChanged?(row(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let clicked = row(at: pt)
        // 只对正在行内改名的输入框放行；只读文件名/日期标签同样是 NSTextField，不能吞掉行点击
        if let hit = hitTest(pt), hit is NamingTextField || hit is NSTextView {
            super.mouseDown(with: event)
            return
        }
        if clicked >= 0 {
            onRowClicked?(clicked, event)
        }
    }
}

// MARK: - 表头排序按钮

private final class FileSortHeaderButton: HoverTrackingNSView {
    let key: FileListSort
    var onClick: ((FileListSort) -> Void)?
    var title: String {
        didSet {
            if title != oldValue {
                titleLabel.stringValue = title
                needsLayout = true
            }
        }
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var active = false
    private var ascending = true
    private var hovering = false
    private var pressed = false

    init(title: String, key: FileListSort) {
        self.title = title
        self.key = key
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(titleLabel)

        chevronView.imageScaling = .scaleNone
        chevronView.imageAlignment = .alignCenter
        chevronView.isHidden = true
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(active: Bool, ascending: Bool) {
        self.active = active
        self.ascending = ascending
        chevronView.isHidden = !active
        if active {
            chevronView.image = waiSymbolImage(ascending ? "chevron.up" : "chevron.down", pointSize: 7.5, weight: .bold)
        }
        updateAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let textW = titleLabel.fittedWidth
        let textH = ceil(titleLabel.intrinsicContentSize.height)
        let chevW: CGFloat = active ? 9 : 0
        let gap: CGFloat = active ? 2 : 0
        let avail = max(0, bounds.width - 4)
        let totalW = min(avail, textW + gap + chevW)
        let startX = floor((bounds.width - totalW) / 2)
        let drawTextW = max(0, totalW - gap - chevW)
        titleLabel.frame = NSRect(x: startX, y: floor((bounds.height - textH) / 2), width: drawTextW, height: textH)
        if active {
            chevronView.frame = NSRect(x: startX + drawTextW + gap, y: floor((bounds.height - 10) / 2),
                                       width: chevW, height: 10)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateAppearance()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
        } else {
            WaiHoverGate.register(self) { [weak self] in
                guard let self else { return }
                let inside = !WaiHoverGate.isSuppressed && self.isPointerInsideHit
                if self.hovering != inside {
                    self.hovering = inside
                    self.updateAppearance()
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if fire { onClick?(key) }
    }

    private func updateAppearance() {
        let textAlpha: CGFloat = active ? 0.86 : hovering ? 0.76 : 0.56
        let color = NSColor.white.withAlphaComponent(textAlpha)
        titleLabel.textColor = color
        chevronView.contentTintColor = color
        let bgAlpha: CGFloat = pressed ? 0.13 : hovering ? 0.07 : 0
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
    }
}

// MARK: - 列表单元格

private final class FileListEntryCellView: FlippedNSView {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private let bgView = FlippedNSView()
    private let chevronView = NSImageView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let dirtyDot = CALayer()
    private weak var attachedChrome: NamingFieldChromeView?

    private var depth = 0
    private var detailed = false
    private var dirty = false
    private var renaming = false
    private var isFolderEntry = false
    private var baseIconTint: NSColor = RightPanelNSInk.secondaryText

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        clipsToBounds = true

        bgView.wantsLayer = true
        bgView.clipsToBounds = true
        bgView.layer?.cornerRadius = 5
        bgView.layer?.cornerCurve = .continuous
        addSubview(bgView)

        chevronView.imageScaling = .scaleNone
        chevronView.imageAlignment = .alignCenter
        bgView.addSubview(chevronView)

        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        bgView.addSubview(iconView)

        nameLabel.font = .systemFont(ofSize: 12)
        nameLabel.configureSingleLine(truncation: .byTruncatingMiddle)
        bgView.addSubview(nameLabel)

        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.configureSingleLine(truncation: .byClipping)
        bgView.addSubview(dateLabel)

        sizeLabel.font = .systemFont(ofSize: 11)
        sizeLabel.alignment = .right
        sizeLabel.configureSingleLine(truncation: .byClipping)
        bgView.addSubview(sizeLabel)

        dirtyDot.backgroundColor = NSColor.white.withAlphaComponent(0.75).cgColor
        dirtyDot.cornerRadius = 3
        dirtyDot.isHidden = true
        bgView.layer?.addSublayer(dirtyDot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(entry: FolderEntry, depth: Int, detailed: Bool, expanded: Bool,
                   selected: Bool, dirty: Bool, menuOpen: Bool, hovering: Bool,
                   namingChrome: NamingFieldChromeView?) {
        self.depth = depth
        self.detailed = detailed
        self.dirty = dirty
        self.renaming = namingChrome != nil
        self.isFolderEntry = entry.isFolder

        if entry.isFolder {
            chevronView.isHidden = false
            chevronView.image = waiSymbolImage(expanded ? "chevron.down" : "chevron.right", pointSize: 8.5, weight: .semibold)
            chevronView.contentTintColor = selected ? NSColor.white.withAlphaComponent(0.8) : RightPanelNSInk.tertiaryText
        } else {
            chevronView.isHidden = true
        }

        let symbol = FileSymbol.forEntry(entry)
        baseIconTint = symbol.tint
        iconView.image = waiSymbolImage(symbol.symbol, pointSize: 12, weight: .regular)
        iconView.contentTintColor = selected ? .white : symbol.tint

        if let chrome = namingChrome {
            nameLabel.isHidden = true
            dateLabel.isHidden = true
            sizeLabel.isHidden = true
            dirtyDot.isHidden = true
            if chrome.superview !== bgView {
                chrome.removeFromSuperview()
                bgView.addSubview(chrome)
            }
            attachedChrome = chrome
        } else {
            if let old = attachedChrome, old.superview === bgView {
                old.removeFromSuperview()
            }
            attachedChrome = nil
            nameLabel.isHidden = false
            nameLabel.stringValue = entry.name
            nameLabel.textColor = selected ? .white : RightPanelNSInk.text.withAlphaComponent(0.88 * 0.92)

            dirtyDot.isHidden = !dirty
            dateLabel.isHidden = dirty
            dateLabel.stringValue = FileListDate.text(entry.modified, detailed: detailed)
            dateLabel.textColor = selected ? NSColor.white.withAlphaComponent(0.75) : RightPanelNSInk.tertiaryText

            sizeLabel.isHidden = !detailed
            if detailed {
                sizeLabel.stringValue = entry.size.map { Self.byteFormatter.string(fromByteCount: $0) } ?? "--"
                sizeLabel.textColor = selected ? NSColor.white.withAlphaComponent(0.75) : RightPanelNSInk.tertiaryText
            }
        }

        updateBackground(selected: selected, menuOpen: menuOpen, hovering: hovering)
        needsLayout = true
    }

    func updateSelectionState(selected: Bool, dirty: Bool, menuOpen: Bool, hovering: Bool) {
        let dirtyChanged = self.dirty != dirty
        self.dirty = dirty
        if isFolderEntry {
            chevronView.contentTintColor = selected ? NSColor.white.withAlphaComponent(0.8) : RightPanelNSInk.tertiaryText
        }
        iconView.contentTintColor = selected ? .white : baseIconTint
        if !renaming {
            nameLabel.textColor = selected ? .white : RightPanelNSInk.text.withAlphaComponent(0.88 * 0.92)
            dirtyDot.isHidden = !dirty
            dateLabel.isHidden = dirty
            dateLabel.textColor = selected ? NSColor.white.withAlphaComponent(0.75) : RightPanelNSInk.tertiaryText
            if detailed {
                sizeLabel.textColor = selected ? NSColor.white.withAlphaComponent(0.75) : RightPanelNSInk.tertiaryText
            }
        }
        updateBackground(selected: selected, menuOpen: menuOpen, hovering: hovering)
        if dirtyChanged && !renaming { needsLayout = true }
    }

    func hitsChevron(_ point: NSPoint) -> Bool {
        !chevronView.isHidden && chevronView.bounds.insetBy(dx: -4, dy: -5).contains(chevronView.convert(point, from: nil))
    }

    func updateBackground(selected: Bool, menuOpen: Bool, hovering: Bool) {
        let color: NSColor
        if selected {
            color = RightPanelNSInk.code.withAlphaComponent(0.24)
        } else if menuOpen {
            color = NSColor.white.withAlphaComponent(0.10)
        } else if hovering {
            color = RightPanelNSInk.hoverFill
        } else {
            color = .clear
        }
        bgView.layer?.backgroundColor = color.cgColor
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        bgView.frame = NSRect(x: 6, y: 0, width: max(0, bounds.width - 12), height: h)
        let bw = bgView.bounds.width

        var x = CGFloat(depth) * 14 + 6
        chevronView.frame = NSRect(x: x, y: floor((h - 12) / 2), width: 10, height: 12)
        x += 10 + 5
        iconView.frame = NSRect(x: x, y: floor((h - 16) / 2), width: 16, height: 16)
        x += 16 + 5

        let rightLimit = bw - 8
        if renaming, let chrome = attachedChrome {
            chrome.frame = NSRect(x: x, y: floor((h - 20) / 2), width: max(20, rightLimit - x), height: 20)
            return
        }

        var trailing = rightLimit
        if detailed {
            let sizeW: CGFloat = 54
            let sizeH = ceil(sizeLabel.intrinsicContentSize.height)
            sizeLabel.frame = NSRect(x: trailing - sizeW, y: floor((h - sizeH) / 2), width: sizeW, height: sizeH)
            trailing -= sizeW + 5
        }

        if dirty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dirtyDot.frame = NSRect(x: trailing - 6, y: floor((h - 6) / 2), width: 6, height: 6)
            CATransaction.commit()
            trailing -= 6 + 5
        } else {
            let dateW: CGFloat = detailed ? 112 : dateLabel.fittedWidth
            let dateH = ceil(dateLabel.intrinsicContentSize.height)
            dateLabel.frame = NSRect(x: trailing - dateW, y: floor((h - dateH) / 2), width: dateW, height: dateH)
            trailing -= dateW + 5
        }

        let nameH = ceil(nameLabel.intrinsicContentSize.height)
        nameLabel.frame = NSRect(x: x, y: floor((h - nameH) / 2), width: max(0, trailing - x), height: nameH)
    }
}

private final class FileListNoteCellView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")
    private var depth = 0

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        clipsToBounds = true
        label.font = .systemFont(ofSize: 11)
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, depth: Int, isError: Bool) {
        self.depth = depth
        label.stringValue = text
        label.textColor = isError ? DeskNSInk.danger : RightPanelNSInk.tertiaryText
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let x = CGFloat(depth) * 14 + 33
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: x, y: floor((bounds.height - h) / 2),
                             width: max(0, bounds.width - x - 8), height: h)
    }
}

private final class FileListNamingCellView: FlippedNSView {
    private let iconView = NSImageView()
    private weak var attachedChrome: NamingFieldChromeView?
    private var depth = 0

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(folder: Bool, depth: Int, chrome: NamingFieldChromeView?) {
        self.depth = depth
        iconView.image = waiSymbolImage(folder ? "folder" : "doc", pointSize: 12, weight: .regular)
        iconView.contentTintColor = folder ? RightPanelNSInk.code : RightPanelNSInk.secondaryText
        if let chrome {
            if chrome.superview !== self {
                chrome.removeFromSuperview()
                addSubview(chrome)
            }
            attachedChrome = chrome
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let x = 6 + CGFloat(depth) * 14 + 6 + 10 + 5
        iconView.frame = NSRect(x: x, y: floor((h - 16) / 2), width: 16, height: 16)
        let fieldX = x + 16 + 5
        attachedChrome?.frame = NSRect(x: fieldX, y: floor((h - 20) / 2),
                                       width: max(20, bounds.width - 14 - fieldX), height: 20)
    }
}

private final class NamingFieldChromeView: FlippedNSView {
    let field: NamingTextField

    init(field: NamingTextField, hasError: Bool) {
        self.field = field
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        layer?.borderWidth = 1
        setHasError(hasError)
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setHasError(_ hasError: Bool) {
        layer?.borderColor = (hasError ? DeskNSInk.danger : DeskNSInk.highlight).cgColor
    }

    override func layout() {
        super.layout()
        field.frame = NSRect(x: 4, y: floor((bounds.height - 16) / 2),
                             width: max(0, bounds.width - 8), height: 16)
    }
}
