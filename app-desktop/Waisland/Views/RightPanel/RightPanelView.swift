import AppKit
import Combine
import QuartzCore

/// 主窗口右侧的多标签原生 AppKit 面板：标签栏 + 选中标签内容（文件/浏览器/终端/详情）+ 空态入口。
@MainActor
final class RightPanelNSView: FlippedNSView {
    static let tabBarHeight: CGFloat = 52
    static let toolbarHeight: CGFloat = 42
    static let controlHeight: CGFloat = 30
    static let leadingInset: CGFloat = 8
    static let trailingInset: CGFloat = 20
    static let buttonSpacing: CGFloat = 6
    static let backgroundTasksSymbol = "square.stack.3d.up"

    let model: RightPanelModel
    weak var surface: SurfaceState? {
        didSet {
            if surface !== oldValue {
                rebuildActiveContentIfNeeded(force: true)
            }
        }
    }

    /// 侧边栏收起且面板放大时，由容器同步写入左边距避让红绿灯胶囊。
    var tabBarLeadingInset: CGFloat {
        get { tabBar.leadingInset }
        set { tabBar.leadingInset = newValue }
    }

    private let tabBar: RightPanelTabBarNSView
    private let topDivider = WaiHairlineView(color: RightPanelNSInk.hairline)
    private let topDividerTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let leftBorder = WaiHairlineView(color: RightPanelNSInk.hairline)
    private let contentContainer = FlippedNSView()
    private let emptyView: RightPanelEmptyNSView

    private var activeTabID: RightPanelTab.ID?
    private var activeTabKindTag: String?
    private var activeContentView: NSView?
    private var activeViewWasCached = false
    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(model: RightPanelModel, surface: SurfaceState? = nil) {
        self.model = model
        self.surface = surface
        self.tabBar = RightPanelTabBarNSView(model: model)
        self.emptyView = RightPanelEmptyNSView()
        super.init(frame: .zero)

        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        contentContainer.clipsToBounds = true
        tabBar.clipsToBounds = true

        tabBar.newTerminalCwdProvider = { [weak self] in self?.newTerminalCwd ?? FileManager.default.homeDirectoryForCurrentUser }
        emptyView.onOpenBrowser = { [weak model] in model?.openNewBrowserTab() }
        emptyView.onOpenFiles = { [weak model] in model?.openFileBrowser() }
        emptyView.onOpenTerminal = { [weak self] in
            guard let self else { return }
            self.model.openTerminal(cwd: self.newTerminalCwd)
        }
        emptyView.onOpenBackgroundTasks = { [weak model] in model?.openBackgroundTasks() }

        addSubview(tabBar)
        addSubview(topDivider)
        addSubview(topDividerTheme)
        addSubview(contentContainer)
        contentContainer.addSubview(emptyView)
        addSubview(leftBorder)

        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }

        bindModel()
        syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func applyTheme() {
        topDivider.isHidden = !ThemeStore.shared.active.isDefault
        topDividerTheme.needsDisplay = true
    }

    func tearDown() {
        cancellables.removeAll()
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
            themeObserver = nil
        }
        if let old = activeContentView {
            if activeViewWasCached {
                if let oldID = activeTabID, model.tabViewCache.contains(oldID) {
                    (old as? RightPanelTabContentLifecycle)?.panelTabWillHide()
                    old.isHidden = true
                }
            } else {
                (old as? RightPanelTabContentLifecycle)?.panelTabWillUnmount()
                old.removeFromSuperview()
            }
            activeContentView = nil
            activeTabID = nil
            activeTabKindTag = nil
            activeViewWasCached = false
        }
        model.tabViewCache.detachAllFromContainer(contentContainer)
    }

    private var newTerminalCwd: URL {
        (surface?.selectedChat.agent as? AppServerBridge)?.workingDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    private func bindModel() {
        model.$tabs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.tabBar.reloadTabs()
                self?.rebuildActiveContentIfNeeded(force: false)
            }
            .store(in: &cancellables)

        model.$selectedID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                self?.tabBar.updateSelection(id, animated: true)
                self?.rebuildActiveContentIfNeeded(force: false)
            }
            .store(in: &cancellables)

        model.$isMaximized
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.tabBar.updateControlStates()
            }
            .store(in: &cancellables)
    }

    private func syncAll() {
        tabBar.reloadTabs()
        tabBar.updateSelection(model.selectedID, animated: false)
        tabBar.updateControlStates()
        rebuildActiveContentIfNeeded(force: true)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        tabBar.frame = NSRect(x: 0, y: 0, width: w, height: Self.tabBarHeight)
        let dividerFrame = NSRect(x: 0, y: Self.tabBarHeight, width: w, height: 1)
        topDivider.frame = dividerFrame
        if topDividerTheme.frame != dividerFrame {
            topDividerTheme.frame = dividerFrame
            topDividerTheme.needsDisplay = true
        }
        let contentY = Self.tabBarHeight + 1
        let contentH = max(0, h - contentY)
        contentContainer.frame = NSRect(x: 0, y: contentY, width: w, height: contentH)
        emptyView.frame = contentContainer.bounds
        activeContentView?.frame = contentContainer.bounds
        leftBorder.frame = NSRect(x: 0, y: 0, width: 1, height: h)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !model.isCollapsed, !isHiddenOrHasHiddenAncestor else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "i" {
            model.isCollapsed = true
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func rebuildActiveContentIfNeeded(force: Bool) {
        let validIDs = Set(model.tabs.map(\.id))
        model.tabViewCache.prune(keeping: validIDs)

        let selected = model.selectedTab
        let nextID = selected?.id
        let nextTag = selected.map(Self.kindTag)
        if !force, nextID == activeTabID, nextTag == activeTabKindTag, activeContentView != nil {
            return
        }

        if let old = activeContentView {
            if activeViewWasCached {
                if let oldID = activeTabID, model.tabViewCache.contains(oldID) {
                    if !force, validIDs.contains(oldID) {
                        (old as? RightPanelTabContentLifecycle)?.panelTabWillHide()
                        old.isHidden = true
                    } else {
                        model.tabViewCache.evict(oldID)
                    }
                }
            } else {
                (old as? RightPanelTabContentLifecycle)?.panelTabWillUnmount()
                old.removeFromSuperview()
            }
            activeContentView = nil
            activeViewWasCached = false
        }

        activeTabID = nextID
        activeTabKindTag = nextTag

        guard let tab = selected, let nextTag else {
            emptyView.isHidden = false
            needsLayout = true
            return
        }

        emptyView.isHidden = true
        let cacheable = Self.isCacheable(tab.kind)
        let view: NSView
        if cacheable,
           let cached = model.tabViewCache.cachedView(for: tab.id, kindTag: nextTag, surface: surface) {
            if cached.superview !== contentContainer {
                contentContainer.addSubview(cached)
            }
            cached.frame = contentContainer.bounds
            cached.isHidden = false
            (cached as? RightPanelTabContentLifecycle)?.panelTabWillShow()
            view = cached
        } else {
            switch tab.kind {
            case .file:
                view = FileTabNSView(session: model.fileSession(for: tab), surface: surface)
            case .web:
                view = BrowserPaneNSView(session: model.browserSession(for: tab), surface: surface)
            case .terminal:
                view = TerminalPaneNSView(session: model.terminalSession(for: tab), model: model, tabID: tab.id, surface: surface)
            case .detail(let detail):
                view = PanelDetailNSView.make(detail: detail) { [weak model] in
                    model?.open($0)
                }
            case .backgroundTasks:
                let center = surface?.center
                view = BackgroundTasksNSView(store: center?.backgroundTasks ?? BackgroundTaskStore(),
                                             focus: model.$focusedBackgroundTaskID.eraseToAnyPublisher(),
                                             onStop: { [weak center] in center?.stopBackgroundTask($0) },
                                             onOpenLog: { [weak model] in model?.open(.file($0)) })
            case .researchMember(let runID, let memberID):
                view = ResearchMemberDetailNSView(runID: runID, memberID: memberID, surface: surface) { [weak model] url in
                    model?.openResearchFile(runID: runID, url: url, pinned: true)
                }
            }
            view.frame = contentContainer.bounds
            view.isHidden = false
            contentContainer.addSubview(view)
            if cacheable {
                model.tabViewCache.store(view, for: tab.id, kindTag: nextTag, surface: surface, activeID: tab.id)
            }
        }
        activeContentView = view
        activeViewWasCached = cacheable
        needsLayout = true
    }

    private static func isCacheable(_ kind: RightPanelTab.Kind) -> Bool {
        // 终端视图本身轻量且 TerminalView 已由 TerminalSession 持久持有
        if case .terminal = kind { return false }
        return true
    }

    private static func kindTag(_ tab: RightPanelTab) -> String {
        switch tab.kind {
        case .file: return "file"
        case .web: return "web"
        case .terminal: return "terminal"
        case .detail(let d): return "detail:" + d.key
        case .backgroundTasks: return "background-tasks"
        case .researchMember(let runID, let memberID): return "research-member:\(runID):\(memberID)"
        }
    }
}

/// 面板子页面生命周期钩子：切走/收起走 Hide/Show 保留实例，关闭或 LRU 淘汰走 Unmount 彻底清理。
@MainActor
protocol RightPanelTabContentLifecycle: AnyObject {
    func panelTabWillHide()
    func panelTabWillShow()
    func panelTabWillUnmount()
}

extension RightPanelTabContentLifecycle {
    func panelTabWillHide() {}
    func panelTabWillShow() {}
}

/// 标签内容视图的有界 LRU 缓存，切标签和收起再展开时复用重视图。
@MainActor
final class RightPanelTabViewCache {
    private struct Entry {
        let kindTag: String
        weak var surface: SurfaceState?
        let hasSurface: Bool
        let view: NSView
    }

    private let capacity: Int
    private var entries: [RightPanelTab.ID: Entry] = [:]
    private var order: [RightPanelTab.ID] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func contains(_ id: RightPanelTab.ID) -> Bool {
        entries[id] != nil
    }

    func cachedView(for id: RightPanelTab.ID, kindTag: String, surface: SurfaceState?) -> NSView? {
        guard let entry = entries[id] else { return nil }
        guard entry.kindTag == kindTag, entry.hasSurface == (surface != nil), entry.surface === surface else {
            evict(id)
            return nil
        }
        touch(id)
        return entry.view
    }

    func store(_ view: NSView, for id: RightPanelTab.ID, kindTag: String, surface: SurfaceState?, activeID: RightPanelTab.ID?) {
        if let existing = entries[id], existing.view !== view {
            evict(id)
        }
        entries[id] = Entry(kindTag: kindTag, surface: surface, hasSurface: surface != nil, view: view)
        touch(id)
        while order.count > capacity {
            guard let victim = order.first(where: { $0 != activeID && $0 != id }) else { break }
            evict(victim)
        }
    }

    func prune(keeping validIDs: Set<RightPanelTab.ID>) {
        for id in order where !validIDs.contains(id) {
            evict(id)
        }
    }

    func evict(_ id: RightPanelTab.ID) {
        order.removeAll { $0 == id }
        guard let entry = entries.removeValue(forKey: id) else { return }
        (entry.view as? RightPanelTabContentLifecycle)?.panelTabWillUnmount()
        entry.view.removeFromSuperview()
    }

    func detachAllFromContainer(_ container: NSView) {
        for entry in entries.values where entry.view.superview === container {
            entry.view.isHidden = true
            entry.view.removeFromSuperview()
        }
    }

    func tearDownAll() {
        let ids = order
        order.removeAll()
        for id in ids {
            guard let entry = entries.removeValue(forKey: id) else { continue }
            (entry.view as? RightPanelTabContentLifecycle)?.panelTabWillUnmount()
            entry.view.removeFromSuperview()
        }
        entries.removeAll()
    }

    private func touch(_ id: RightPanelTab.ID) {
        order.removeAll { $0 == id }
        order.append(id)
    }
}

// MARK: - 顶栏与标签条

@MainActor
private final class RightPanelTabBarNSView: FlippedNSView {
    private static let plusSlot: CGFloat = 34
    private static let tabHeight: CGFloat = RightPanelNSView.controlHeight

    let model: RightPanelModel
    var newTerminalCwdProvider: (() -> URL)?
    var leadingInset: CGFloat = RightPanelNSView.leadingInset {
        didSet {
            if abs(leadingInset - oldValue) > 0.01 {
                needsLayout = true
            }
        }
    }

    private let scrollView = NSScrollView()
    private let docView = FlippedNSView()
    private let noDragBox = TitlebarNoDragBoxView()
    private let plusButton: WaiIconButton
    private let maximizeButton: WaiIconButton
    private let collapseButton: WaiIconButton

    private let placeholderLayer = CAShapeLayer()
    private var itemViews: [RightPanelTab.ID: RightPanelTabItemView] = [:]
    private var orderedIDs: [RightPanelTab.ID] = []
    private var selectedTabID: RightPanelTab.ID?
    private var groupDivider = WaiHairlineView(color: RightPanelNSInk.fieldBorder)

    private var tabFrames = PanelTabFrames()
    private var tabDrag: PanelTabDrag?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(model: RightPanelModel) {
        self.model = model
        self.plusButton = WaiIconButton(symbol: "plus", help: "新建标签", pointSize: 14, side: Self.tabHeight)
        self.maximizeButton = WaiIconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "放大预览 ⌘←",
                                            pointSize: 14, side: Self.tabHeight)
        self.collapseButton = WaiIconButton(symbol: "sidebar.right", help: "收起右侧面板 ⌘→",
                                            pointSize: 15, side: Self.tabHeight)
        super.init(frame: .zero)

        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = docView

        docView.wantsLayer = true
        placeholderLayer.fillColor = NSColor.white.withAlphaComponent(0.03).cgColor
        placeholderLayer.strokeColor = NSColor.white.withAlphaComponent(0.18).cgColor
        placeholderLayer.lineWidth = 1
        placeholderLayer.lineDashPattern = [3, 3]
        placeholderLayer.isHidden = true
        docView.layer?.addSublayer(placeholderLayer)

        groupDivider.isHidden = true
        docView.addSubview(groupDivider)

        plusButton.action = { [weak self] in self?.presentNewTabMenu() }
        maximizeButton.action = { [weak model] in model?.isMaximized.toggle() }
        collapseButton.action = { [weak model] in model?.isCollapsed = true }

        addSubview(scrollView)
        addSubview(noDragBox)
        addSubview(plusButton)
        addSubview(maximizeButton)
        addSubview(collapseButton)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = ThemeStore.shared.active
        guard !theme.isDefault, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ThemeSnowfallNSView.drawTopAmbientGlow(in: ctx, width: bounds.width, theme: theme)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    func updateControlStates() {
        let max = model.isMaximized
        maximizeButton.symbol = max ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        maximizeButton.helpText = max ? "还原预览宽度 ⌘→" : "放大预览 ⌘←"
        maximizeButton.setAccessibilityLabel(max ? "还原预览宽度" : "放大预览")
        collapseButton.helpText = max ? "收起右侧面板" : "收起右侧面板 ⌘→"
    }

    func reloadTabs() {
        let tabs = model.tabs
        let newIDs = tabs.map(\.id)
        if newIDs != orderedIDs {
            // 拖动中标签列表发生变化时放弃当前拖拽
            cancelTabDrag()
        }
        let idSet = Set(newIDs)
        for (id, view) in itemViews where !idSet.contains(id) {
            view.removeFromSuperview()
            itemViews.removeValue(forKey: id)
        }
        for tab in tabs {
            let item: RightPanelTabItemView
            if let existing = itemViews[tab.id] {
                item = existing
            } else {
                item = RightPanelTabItemView(tabID: tab.id)
                item.onSelect = { [weak self] id in
                    self?.model.select(id)
                    self?.model.requestTerminalFocus(id)
                }
                item.onClose = { [weak self] id in
                    self?.model.close(id)
                }
                item.onStopWaiting = { [weak model] id in model?.roll.stop(tab: id) }
                item.onPin = { [weak self] id in
                    self?.model.pin(id)
                }
                item.onDragBegan = { [weak self] id, pointInDoc in
                    self?.beginTabDrag(id: id, pointerX: pointInDoc.x)
                }
                item.onDragMoved = { [weak self] id, pointInDoc in
                    self?.moveTabDrag(id: id, pointerX: pointInDoc.x)
                }
                item.onDragEnded = { [weak self] id in
                    self?.finishTabDrag(id: id)
                }
                docView.addSubview(item)
                itemViews[tab.id] = item
            }
            item.configure(tab: tab, selected: tab.id == model.selectedID, tooltipOverride: tabTooltip(tab))
        }
        orderedIDs = newIDs
        selectedTabID = model.selectedID
        needsLayout = true
    }

    func updateSelection(_ id: RightPanelTab.ID?, animated: Bool) {
        let prev = selectedTabID
        selectedTabID = id
        if let prev, prev != id, let tab = model.tabs.first(where: { $0.id == prev }) {
            itemViews[prev]?.configure(tab: tab, selected: false, tooltipOverride: tabTooltip(tab))
        }
        if let id, let tab = model.tabs.first(where: { $0.id == id }) {
            itemViews[id]?.configure(tab: tab, selected: true, tooltipOverride: tabTooltip(tab))
        }
        guard let id else { return }
        layoutSubtreeIfNeeded()
        scrollTabIntoView(id, animated: animated)
    }

    private func tabTooltip(_ tab: RightPanelTab) -> String? {
        guard case .terminal = tab.kind else { return nil }
        return model.terminalCwd(for: tab.id)?.path ?? tab.displayName
    }

    private func presentNewTabMenu() {
        guard let window = plusButton.window else {
            model.openNewBrowserTab()
            return
        }
        let anchor = window.convertToScreen(plusButton.convert(plusButton.bounds, to: nil))
        let cwd = newTerminalCwdProvider?() ?? FileManager.default.homeDirectoryForCurrentUser
        let items = [
            DeskMenuItem(title: "新建浏览器标签", icon: "globe") { [weak model] in model?.openNewBrowserTab() },
            DeskMenuItem(title: "新建文件标签", icon: "folder") { [weak model] in model?.openFileBrowser() },
            DeskMenuItem(title: "新建终端", icon: "apple.terminal") { [weak model] in model?.openTerminal(cwd: cwd) },
            DeskMenuItem(title: "后台任务", icon: RightPanelNSView.backgroundTasksSymbol) { [weak model] in
                model?.openBackgroundTasks()
            },
        ]
        FloatingMenu.present(items, anchor: anchor, host: window)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let side = Self.tabHeight
        let controlY = floor((h - side) / 2)

        let collapseX = w - RightPanelNSView.trailingInset - side
        let maximizeX = collapseX - RightPanelNSView.buttonSpacing - side
        collapseButton.frame = NSRect(x: collapseX, y: controlY, width: side, height: side)
        maximizeButton.frame = NSRect(x: maximizeX, y: controlY, width: side, height: side)

        let stripRight = maximizeX - 8
        let stripAvailable = max(0, stripRight - leadingInset)
        let room = max(0, stripAvailable - Self.plusSlot)

        let tabs = model.tabs
        let count = CGFloat(max(tabs.count, 1))
        let maxTabWidth = min(160, max(72, (room - 4 * (count - 1)) / count))

        var x: CGFloat = 0
        var dividerShown = false
        tabFrames.values.removeAll(keepingCapacity: true)

        for (index, tab) in tabs.enumerated() {
            if index > 0 {
                x += PanelTabDrag.spacing
            }
            if index > 0, tab.isFileTab, !tabs[index - 1].isFileTab {
                x += 2
                groupDivider.isHidden = false
                groupDivider.frame = NSRect(x: x, y: floor((side - 16) / 2), width: 1, height: 16)
                dividerShown = true
                x += 1 + 2 + PanelTabDrag.spacing
            }
            guard let view = itemViews[tab.id] else { continue }
            let natural = view.preferredWidth()
            let width = min(natural, maxTabWidth)
            let baseFrame = NSRect(x: x, y: 0, width: width, height: side)
            tabFrames.values[tab.id] = baseFrame
            let offset = tabDrag?.offset(of: tab.id) ?? 0
            view.frame = baseFrame.offsetBy(dx: offset, dy: 0)
            x += width
        }
        if !dividerShown {
            groupDivider.isHidden = true
        }
        docView.frame = NSRect(x: 0, y: 0, width: x, height: side)

        let shownStripWidth = min(x, room)
        let stripFrame = NSRect(x: leadingInset, y: controlY, width: shownStripWidth, height: side)
        scrollView.frame = stripFrame
        noDragBox.frame = stripFrame

        let plusX = leadingInset + shownStripWidth + (shownStripWidth > 0 ? 4 : 0)
        plusButton.frame = NSRect(x: plusX, y: controlY, width: side, height: side)

        updatePlaceholderLayer()
    }

    // MARK: 拖动排序

    private func beginTabDrag(id: RightPanelTab.ID, pointerX: CGFloat) {
        guard tabDrag == nil else { return }
        guard let drag = PanelTabDrag(id: id, tabs: model.tabs, frames: tabFrames.values, pointer: pointerX) else {
            return
        }
        tabDrag = drag
        if let lifted = itemViews[id] {
            lifted.setLifted(true)
            docView.addSubview(lifted, positioned: .above, relativeTo: nil)
        }
        updatePlaceholderLayer()
        applyDragPositions(animated: false)
    }

    private func moveTabDrag(id: RightPanelTab.ID, pointerX: CGFloat) {
        guard var drag = tabDrag, drag.id == id, !drag.settling else { return }
        let before = drag.position
        drag.move(to: pointerX)
        tabDrag = drag
        updatePlaceholderLayer()
        applyDragPositions(animated: drag.position != before)
        if drag.position != before {
            scrollTabIntoView(drag.group[drag.position], animated: true)
        }
    }

    private func finishTabDrag(id: RightPanelTab.ID) {
        guard var drag = tabDrag, drag.id == id, !drag.settling else { return }
        drag.settle()
        let position = drag.position
        tabDrag = drag
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if let base = tabFrames.values[id], let view = itemViews[id] {
                view.animator().frame = base.offsetBy(dx: drag.offset(of: id), dy: 0)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in
            guard let self, self.tabDrag?.id == id, self.tabDrag?.settling == true else { return }
            self.itemViews[id]?.setLifted(false)
            self.tabDrag = nil
            self.placeholderLayer.isHidden = true
            self.model.moveTab(id, toPosition: position)
            self.needsLayout = true
        }
    }

    private func cancelTabDrag() {
        guard let id = tabDrag?.id else { return }
        itemViews[id]?.setLifted(false)
        tabDrag = nil
        placeholderLayer.isHidden = true
    }

    private func applyDragPositions(animated: Bool) {
        guard let drag = tabDrag else { return }
        for id in orderedIDs {
            guard let base = tabFrames.values[id], let view = itemViews[id] else { continue }
            let target = base.offsetBy(dx: drag.offset(of: id), dy: 0)
            if id == drag.id || !animated {
                view.frame = target
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    view.animator().frame = target
                }
            }
        }
    }

    private func updatePlaceholderLayer() {
        guard let drag = tabDrag else {
            placeholderLayer.isHidden = true
            return
        }
        placeholderLayer.isHidden = false
        let rect = CGRect(x: drag.slotX, y: 0, width: drag.width, height: Self.tabHeight)
        placeholderLayer.frame = rect
        placeholderLayer.path = CGPath(roundedRect: CGRect(origin: .zero, size: rect.size).insetBy(dx: 0.5, dy: 0.5),
                                       cornerWidth: 7, cornerHeight: 7, transform: nil)
    }

    private func scrollTabIntoView(_ id: RightPanelTab.ID, animated: Bool) {
        guard let rect = tabFrames.values[id] else { return }
        let clip = scrollView.contentView
        let visible = clip.bounds
        var targetX = visible.origin.x
        if rect.minX < visible.minX {
            targetX = rect.minX
        } else if rect.maxX > visible.maxX {
            targetX = rect.maxX - visible.width
        } else {
            return
        }
        let maxX = max(0, docView.frame.width - visible.width)
        targetX = min(max(0, targetX), maxX)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(NSPoint(x: targetX, y: 0))
            }
        } else {
            clip.scroll(to: NSPoint(x: targetX, y: 0))
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

// MARK: - 单个标签按钮

@MainActor
private final class RightPanelTabItemView: FlippedNSView {
    let tabID: RightPanelTab.ID
    var onSelect: ((RightPanelTab.ID) -> Void)?
    var onClose: ((RightPanelTab.ID) -> Void)?
    var onStopWaiting: ((RightPanelTab.ID) -> Void)?
    private var awaitingResult = false
    var onPin: ((RightPanelTab.ID) -> Void)?
    var onDragBegan: ((RightPanelTab.ID, CGPoint) -> Void)?
    var onDragMoved: ((RightPanelTab.ID, CGPoint) -> Void)?
    var onDragEnded: ((RightPanelTab.ID) -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton = TabCloseButtonView()
    private let dirtyDot = CALayer()
    private let activityIcon = PixelLogoNSView(state: .running, size: 14)
    private var isBrowserTarget = false
    private let liftLayer = CALayer()
    private let accentUnderline = CALayer()

    private let tooltipToken = UUID()
    private var tooltipText = ""
    private var tracking: NSTrackingArea?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var selected = false
    private var dirty = false
    private var hovering = false

    private var dragDownInDoc: CGPoint?
    private var isDraggingTab = false

    init(tabID: RightPanelTab.ID) {
        self.tabID = tabID
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous

        liftLayer.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
        liftLayer.cornerRadius = 7
        liftLayer.cornerCurve = .continuous
        liftLayer.shadowColor = NSColor.black.cgColor
        liftLayer.shadowOpacity = 0.4
        liftLayer.shadowRadius = 5
        liftLayer.shadowOffset = CGSize(width: 0, height: -1)
        liftLayer.isHidden = true
        layer?.addSublayer(liftLayer)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        activityIcon.isHidden = true
        addSubview(activityIcon)

        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(titleLabel)

        closeButton.action = { [weak self] in
            guard let self else { return }
            self.onClose?(self.tabID)
        }
        addSubview(closeButton)

        dirtyDot.backgroundColor = NSColor.white.withAlphaComponent(0.75).cgColor
        dirtyDot.cornerRadius = 3.5
        dirtyDot.isHidden = true
        layer?.addSublayer(dirtyDot)

        accentUnderline.cornerRadius = 0.75
        accentUnderline.isHidden = true
        layer?.addSublayer(accentUnderline)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateVisualState() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(tab: RightPanelTab, selected: Bool, tooltipOverride: String?) {
        self.selected = selected
        self.dirty = tab.isDirty

        let italic = tab.isFileTab && !tab.isPinned
        let baseFont = NSFont.systemFont(ofSize: 12)
        if italic {
            let desc = baseFont.fontDescriptor.withSymbolicTraits(.italic)
            titleLabel.font = NSFont(descriptor: desc, size: 12) ?? baseFont
        } else {
            titleLabel.font = baseFont
        }
        awaitingResult = tab.awaitingResult
        let status = tab.browserControl.label ?? (awaitingResult ? "WAI 等待中" : nil)
        titleLabel.stringValue = tab.displayName
        isBrowserTarget = !tab.browserTargets.isEmpty
        activityIcon.isHidden = !tab.browserControl.acting && !awaitingResult && tab.browserControl != .reading
        activityIcon.state = awaitingResult ? .waiting : .running
        iconView.isHidden = !activityIcon.isHidden
        titleLabel.textColor = selected ? RightPanelNSInk.text : RightPanelNSInk.secondaryText

        if let favicon = tab.favicon {
            iconView.image = favicon
            iconView.contentTintColor = nil
        } else {
            let (symbol, tint) = Self.icon(for: tab)
            iconView.image = waiSymbolImage(symbol, pointSize: 11, weight: .medium)
            iconView.contentTintColor = tint ?? (selected ? RightPanelNSInk.text : RightPanelNSInk.secondaryText)
        }

        tooltipText = tooltipOverride ?? Self.defaultTooltip(for: tab)
        WaiTooltip.shared.updateText(token: tooltipToken, text: tooltipText)
        closeButton.setAccessibilityLabel("关闭 \(tab.displayName)")
        setAccessibilityLabel(tab.displayName)
        setAccessibilityValue(status)
        updateVisualState()
        needsLayout = true
    }

    func setLifted(_ flag: Bool) {
        liftLayer.isHidden = !flag
        updateVisualState()
    }

    func preferredWidth() -> CGFloat {
        // leading 10 + icon 14 + gap 6 + text + gap 6 + close 16 + trailing 6
        return 10 + 14 + 6 + titleLabel.fittedWidth + 6 + 16 + 6
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liftLayer.frame = bounds
        let h = bounds.height
        iconView.frame = NSRect(x: 10, y: floor((h - 14) / 2), width: 14, height: 14)
        activityIcon.frame = iconView.frame
        let closeX = bounds.width - 6 - 16
        closeButton.frame = NSRect(x: closeX, y: floor((h - 16) / 2), width: 16, height: 16)
        dirtyDot.frame = NSRect(x: closeX + 4.5, y: floor((h - 7) / 2), width: 7, height: 7)
        let textX: CGFloat = 10 + 14 + 6
        let textW = max(0, closeX - 6 - textX)
        let textH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: textX, y: floor((h - textH) / 2), width: textW, height: textH)
        accentUnderline.frame = NSRect(x: 8, y: h - 1.5, width: max(0, bounds.width - 16), height: 1.5)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // clipsToBounds 为 false（留给拖拽阴影），用精确 bounds 而非 .inVisibleRect
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateVisualState()
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateVisualState()
        guard !tooltipText.isEmpty else { return }
        WaiTooltip.shared.schedule(token: tooltipToken, text: tooltipText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateVisualState()
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    private func reconcileHover() {
        let inside = !WaiHoverGate.isSuppressed && isPointerInsideHit
        if hovering != inside {
            hovering = inside
            updateVisualState()
        }
        if !inside {
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseDown(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
        guard let superview else { return }
        dragDownInDoc = superview.convert(event.locationInWindow, from: nil)
        isDraggingTab = false
    }

    override func rightMouseDown(with event: NSEvent) {
        guard awaitingResult, let window else { super.rightMouseDown(with: event); return }
        let item = DeskMenuItem(title: "停止等待", icon: "stop.circle") { [weak self] in
            guard let self, awaitingResult else { return }
            onStopWaiting?(tabID)
        }
        FloatingMenu.present([item], anchor: window.convertToScreen(convert(bounds, to: nil)), host: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = dragDownInDoc, let superview else { return }
        let cur = superview.convert(event.locationInWindow, from: nil)
        if !isDraggingTab, abs(cur.x - down.x) >= 4 {
            isDraggingTab = true
            onDragBegan?(tabID, down)
        }
        if isDraggingTab {
            onDragMoved?(tabID, cur)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragDownInDoc = nil
            isDraggingTab = false
        }
        if isDraggingTab {
            onDragEnded?(tabID)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        onSelect?(tabID)
        if event.clickCount == 2 {
            onPin?(tabID)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
            WaiTooltip.shared.cancel(token: tooltipToken)
        } else {
            WaiHoverGate.register(self) { [weak self] in self?.reconcileHover() }
        }
    }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    private func updateVisualState() {
        let bg: NSColor
        if isBrowserTarget {
            bg = WaiNSInk.running.withAlphaComponent(selected ? 0.18 : 0.09)
        } else if selected {
            bg = RightPanelNSInk.selectedTab
        } else if hovering {
            bg = RightPanelNSInk.hoverFill.withAlphaComponent(0.06 * 0.6)
        } else {
            bg = .clear
        }
        layer?.backgroundColor = bg.cgColor

        let theme = ThemeStore.shared.active
        let showAccent = selected && !theme.isDefault
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        accentUnderline.isHidden = !showAccent
        if showAccent {
            accentUnderline.backgroundColor = theme.tokens.rightPanelTabAccent.cgColor
        }
        CATransaction.commit()

        let showClose = (selected && !dirty) || hovering
        closeButton.alphaValue = showClose ? 1 : 0
        closeButton.isHidden = !showClose
        dirtyDot.isHidden = !(dirty && !hovering)
    }

    private static func icon(for tab: RightPanelTab) -> (String, NSColor?) {
        switch tab.kind {
        case .web: return ("globe", RightPanelNSInk.web)
        case .terminal: return ("apple.terminal", nil)
        case .detail(let detail): return (detail.symbol, nil)
        case .backgroundTasks: return (RightPanelNSView.backgroundTasksSymbol, WaiNSInk.waiting)
        case .researchMember: return ("person.crop.circle", ResearchInk.teal318)
        case .file: return ("folder", RightPanelNSInk.code)
        }
    }

    private static func defaultTooltip(for tab: RightPanelTab) -> String {
        switch tab.kind {
        case .file(let url): return url.path
        case .terminal: return tab.displayName
        case .detail(let detail): return detail.title
        case .backgroundTasks: return tab.displayName
        case .researchMember(_, let memberID): return tab.pageTitle ?? memberID
        case .web(let url):
            return (tab.isBlankPage || url == RightPanelTab.blankPage)
                ? (tab.pageTitle ?? "新标签页") : BrowserAddress.displayString(for: url)
        }
    }
}

private final class TabCloseButtonView: HoverTrackingNSView {
    var action: (() -> Void)?
    private let icon = NSImageView()
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        icon.image = waiSymbolImage("xmark", pointSize: 8.5, weight: .bold)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        icon.frame = bounds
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

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            action?()
        }
    }

    private func updateAppearance() {
        icon.contentTintColor = NSColor.white.withAlphaComponent(hovering ? 0.9 : 0.5)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.14 : 0).cgColor
    }
}

// MARK: - 无标签空态

@MainActor
private final class RightPanelEmptyNSView: FlippedNSView {
    var onOpenBrowser: (() -> Void)?
    var onOpenFiles: (() -> Void)?
    var onOpenTerminal: (() -> Void)?
    var onOpenBackgroundTasks: (() -> Void)?

    private let watermarkView = ThemeSlotNSView(slotID: .rightPanelEmptyAndTabs)
    private let browserBtn: PanelEntryButtonNSView
    private let fileBtn: PanelEntryButtonNSView
    private let terminalBtn: PanelEntryButtonNSView
    private let tasksBtn: PanelEntryButtonNSView

    override init(frame frameRect: NSRect) {
        browserBtn = PanelEntryButtonNSView(symbol: "globe", tint: RightPanelNSInk.web, title: "新建浏览器标签")
        fileBtn = PanelEntryButtonNSView(symbol: "folder", tint: RightPanelNSInk.code, title: "浏览文件")
        terminalBtn = PanelEntryButtonNSView(symbol: "apple.terminal", tint: RightPanelNSInk.text, title: "新建终端")
        tasksBtn = PanelEntryButtonNSView(symbol: RightPanelNSView.backgroundTasksSymbol, tint: WaiNSInk.waiting, title: "后台任务")
        super.init(frame: frameRect)

        browserBtn.action = { [weak self] in self?.onOpenBrowser?() }
        fileBtn.action = { [weak self] in self?.onOpenFiles?() }
        terminalBtn.action = { [weak self] in self?.onOpenTerminal?() }
        tasksBtn.action = { [weak self] in self?.onOpenBackgroundTasks?() }

        addSubview(watermarkView)
        [browserBtn, fileBtn, terminalBtn, tasksBtn].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        watermarkView.frame = bounds
        let size = NSSize(width: 240, height: 46), gap: CGFloat = 10
        let buttons = [browserBtn, fileBtn, terminalBtn, tasksBtn]
        let total = size.height * CGFloat(buttons.count) + gap * CGFloat(buttons.count - 1)
        let x = floor((bounds.width - size.width) / 2)
        var y = floor((bounds.height - total) / 2)
        for button in buttons {
            button.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            y += size.height + gap
        }
    }
}

private final class PanelEntryButtonNSView: HoverTrackingNSView {
    var action: (() -> Void)?
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var hovering = false
    private var pressed = false
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(symbol: String, tint: NSColor, title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 46))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        iconView.image = waiSymbolImage(symbol, pointSize: 16, weight: .regular)
        iconView.contentTintColor = tint
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13.5)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        addSubview(titleLabel)

        chevronView.image = waiSymbolImage("chevron.right", pointSize: 10, weight: .semibold)
        chevronView.contentTintColor = NSColor.white.withAlphaComponent(0.35)
        chevronView.imageScaling = .scaleNone
        chevronView.imageAlignment = .alignCenter
        addSubview(chevronView)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateAppearance()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAppearance() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let h = bounds.height
        iconView.frame = NSRect(x: 16, y: floor((h - 20) / 2), width: 20, height: 20)
        chevronView.frame = NSRect(x: bounds.width - 16 - 12, y: floor((h - 14) / 2), width: 12, height: 14)
        let titleX: CGFloat = 16 + 20 + 10
        let titleH = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = NSRect(x: titleX, y: floor((h - titleH) / 2),
                                  width: max(0, chevronView.frame.minX - 8 - titleX), height: titleH)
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
    override func mouseExited(with event: NSEvent) { hovering = false; updateAppearance() }
    override func mouseDown(with event: NSEvent) { pressed = true; updateAppearance() }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside { pressed = inside; updateAppearance() }
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if fire { action?() }
    }

    private func updateAppearance() {
        let fillAlpha: CGFloat = pressed ? 0.13 : hovering ? 0.07 : 0.03
        layer?.backgroundColor = NSColor.white.withAlphaComponent(fillAlpha).cgColor
        let theme = ThemeStore.shared.active
        if hovering, !theme.isDefault {
            layer?.borderColor = theme.tokens.userBubbleBorder.cgColor
        } else {
            layer?.borderColor = NSColor.white.withAlphaComponent(hovering ? 0.22 : 0.14).cgColor
        }
    }
}
