import AppKit
import CEFBridge
import Combine

/// 右侧面板的一个标签:文件标签或内置浏览器。id 稳定,网页标签随浏览、文件标签随选中改写 `kind` 而不重建视图。
struct RightPanelTab: Identifiable, Equatable {
    enum Kind: Hashable {
        /// 文件标签:左边在看的文件;只浏览时是右边列表的那个文件夹
        case file(URL)
        case web(URL)
        /// 内置终端标签:持有一个仅内存态的 session id,关闭即销毁,重启不恢复
        case terminal(UUID)
        /// 首页时间线上一条事件的详情(知识库改动、关于你的变化、定时任务…)
        case detail(PanelDetail)
        /// 科研会话成员详情标签，按运行 ID 与成员 ID 去重。
        case researchMember(runID: String, memberID: String)
        /// 所有会话的后台命令,只有一个标签
        case backgroundTasks

        /// 会话里点到的路径或链接该进哪种标签:网页与本地 HTML 进浏览器,其余进文件预览。
        init(link url: URL) {
            if url.isFileURL {
                let ext = url.pathExtension.lowercased()
                self = (ext == "html" || ext == "htm") ? .web(url) : .file(url)
            } else {
                self = .web(url)
            }
        }

        /// 去重用的规范形:本地路径展开 `~`、消掉 `..` 与符号链接;网址统一小写主机与空路径。
        var dedupeKey: String {
            switch self {
            case .file(let url): return "file:" + Self.canonicalFilePath(url)
            case .terminal(let id): return "terminal:" + id.uuidString
            case .detail(let detail): return "detail:" + detail.key
            case .backgroundTasks: return "background-tasks"
            case .researchMember(let runID, let memberID): return "research-member:\(runID):\(memberID)"
            case .web(let url):
                if url.isFileURL { return "web-file:" + Self.canonicalFilePath(url) }
                guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                    return "web:" + url.absoluteString
                }
                parts.scheme = parts.scheme?.lowercased()
                parts.host = parts.host?.lowercased()
                if parts.path.isEmpty, parts.host != nil { parts.path = "/" }
                return "web:" + (parts.string ?? url.absoluteString)
            }
        }

        private static func canonicalFilePath(_ url: URL) -> String {
            let expanded = (url.path as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        }
    }

    /// 新建浏览器标签的空白页;地址栏为空,等用户输入。
    static let blankPage = URL(string: "about:blank")!

    let id: UUID
    var kind: Kind
    /// 网页标题,由浏览器加载后回填;文件标签放文件名或文件夹在访达里的名字。
    var pageTitle: String?
    /// 网页的站点图标,下载到了才有;没有时标签上画地球。
    var favicon: NSImage?
    /// WAI 的浏览器工具开的;标签列表里据此注明谁开的,重启后照样记得。
    var openedByWAI = false
    var browserControl: BrowserControl.State = .idle
    var browserTargets = Set<UUID>()
    var awaitingResult = false
    /// 文件标签里有改了没存的内容:标签上的 × 换成圆点
    var isDirty = false
    /// 文件标签固定了(标题正体):列表里点别的文件另开一个标签。没固定的(斜体)原地换文件
    var isPinned = false
    /// 弹窗或链接打开时的来源标签:子页自关时退回它
    var openerID: UUID?

    init(kind: Kind, id: UUID = UUID()) {
        self.id = id
        self.kind = kind
    }

    var isBlankPage: Bool { kind == .web(Self.blankPage) && openerID == nil }

    /// 文件标签排在右边一组,网页与详情在左边
    var isFileTab: Bool {
        if case .file = kind { return true }
        return false
    }

    /// 标签上显示的名字:本地文件用文件名,网页用标题,退回主机名。
    var displayName: String {
        switch kind {
        case .file(let url): return pageTitle ?? url.lastPathComponent
        case .terminal: return pageTitle ?? "终端"
        case .detail(let detail): return detail.title
        case .backgroundTasks: return "后台任务"
        case .researchMember(_, let memberID): return pageTitle ?? memberID
        case .web(let url):
            if isBlankPage { return "新标签页" }
            if url.isFileURL { return url.lastPathComponent }
            if let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
            if url == Self.blankPage { return "新标签页" }
            return url.host ?? url.absoluteString
        }
    }
}

/// 主窗口右侧面板的状态:标签、选中项与收起。
/// 浏览器会话挂在这里而不是视图上,切标签、收起再展开都保住网页与前进后退历史。
@MainActor
final class RightPanelModel: ObservableObject {
    /// 右侧面板标签作用域：普通页面共享 `.shared`，每个科研会话独享 `.research(runID)`。
    enum Scope: Hashable {
        case shared
        case research(String)
    }

    private struct ScopedWorkspace {
        var tabs: [RightPanelTab]
        var selectedID: RightPanelTab.ID?
        var isCollapsed: Bool
    }

    private(set) lazy var roll: InternalRollContext = {
        let roll = InternalRollContext()
        roll.panel = self
        roll.onWaiting = { [weak self] id, waiting in
            self?.updateTab(id) { $0.awaitingResult = waiting }
        }
        return roll
    }()

    @Published private(set) var activeScope: Scope = .shared
    @Published private(set) var tabs: [RightPanelTab] = []
    @Published private(set) var selectedID: RightPanelTab.ID? {
        didSet {
            // 没兑现的焦点请求不跨标签留着,否则以后切回来会抢走用户正在打字的焦点
            if pendingTerminalFocusID != selectedID { pendingTerminalFocusID = nil }
            syncTerminalSelection()
        }
    }
    @Published var isCollapsed = false {
        didSet {
            if isCollapsed {
                isMaximized = false
                pendingTerminalFocusID = nil
            }
            syncTerminalSelection()
        }
    }
    /// 放大预览:面板铺到会话区最左边
    @Published var isMaximized = false
    /// 放大动画走完、面板已经盖满会话区
    @Published var coversMain = false
    /// 用户主动点开或切到终端时置为该标签 id,视图据此把键盘焦点交进终端;WAI 打开时不设,不抢焦点
    @Published var pendingTerminalFocusID: RightPanelTab.ID?
    /// 「后台任务」里要展开并圈出的那一条
    @Published private(set) var focusedBackgroundTaskID: String?

    private var browserSessions: [RightPanelTab.ID: BrowserSession] = [:]
    private var fileSessions: [RightPanelTab.ID: FileTabSession] = [:]
    private var terminalSessions: [RightPanelTab.ID: TerminalSession] = [:]
    private var savedScopes: [Scope: ScopedWorkspace] = [:]
    /// 缓存原始 favicon PNG 数据，避免每次自动存盘在主线程重编码 NSImage
    private var faviconPNGs: [RightPanelTab.ID: Data] = [:]
    /// 面板内容视图的有界 LRU 缓存，切标签和收起面板时不销毁重视图
    let tabViewCache = RightPanelTabViewCache(capacity: 4)
    /// 记录还没建 `TerminalSession` 之前的初始工作目录(按 tab id)
    private var terminalInitialCwds: [RightPanelTab.ID: URL] = [:]
    /// 复原回来、还没显示过的文件标签的位置:第一次显示时才读盘,启动不碰这些文件夹
    private var restoredFileStates: [RightPanelTab.ID: FileTabSession.SavedState] = [:]
    /// 从文件树另开文件标签时带过去的文件树状态:首次建会话时消费,原样保留根、展开与滚动
    private var inheritedFileTrees: [RightPanelTab.ID: FileTabSession.TreeState] = [:]
    private let fileStateChanged = PassthroughSubject<Void, Never>()
    /// 弹主窗口的自绘确认框(关掉有没存修改的文件标签时);主窗口建面板时接上
    var confirmPresenter: ((ConfirmRequest) -> Void)?
    var sendToWAI: ((URL) -> Void)?

    var selectedTab: RightPanelTab? {
        guard let selectedID else { return nil }
        return tabs.first { $0.id == selectedID }
    }

    /// 切换右侧面板作用域并暂存/恢复各自标签、选中态与收起态，保证科研会话间隔离。
    func switchScope(to scope: Scope) {
        guard scope != activeScope else { return }
        savedScopes[activeScope] = ScopedWorkspace(tabs: tabs, selectedID: selectedID, isCollapsed: isCollapsed)
        activeScope = scope
        if let restored = savedScopes.removeValue(forKey: scope) {
            tabs = restored.tabs
            selectedID = restored.selectedID
            isCollapsed = restored.isCollapsed
        } else {
            tabs = []
            selectedID = nil
            isCollapsed = true
        }
    }

    /// 跟随当前选中会话同步右侧面板作用域，非科研会话统一回落到共享作用域。
    func syncScope(for chat: ChatSession?) {
        roll.focusedChat = chat
        if let chat, chat.role == .research, let runID = chat.researchRunID {
            switchScope(to: .research(runID))
        } else {
            switchScope(to: .shared)
        }
    }

    /// 在所属科研会话作用域内打开或聚焦成员详情标签。
    func openResearchMember(runID: String, memberID: String, title: String? = nil) {
        switchScope(to: .research(runID))
        open(.researchMember(runID: runID, memberID: memberID))
        if let title, !title.isEmpty,
           let id = selectedID, let index = tabs.firstIndex(where: { $0.id == id }) {
            tabs[index].pageTitle = title
        }
    }

    /// 在所属科研会话作用域内打开或聚焦产物文档预览标签。
    func openResearchFile(runID: String, url: URL, pinned: Bool = true) {
        switchScope(to: .research(runID))
        open(.file(url), pinned: pinned)
    }

    /// 读取指定作用域当前保存的标签列表。
    func tabs(for scope: Scope) -> [RightPanelTab] {
        scope == activeScope ? tabs : (savedScopes[scope]?.tabs ?? [])
    }

    /// 科研会话关闭时销毁其专属右侧面板标签与底层会话缓存。
    func closeResearchScope(_ runID: String) {
        let scope = Scope.research(runID)
        if activeScope == scope { switchScope(to: .shared) }
        guard let removed = savedScopes.removeValue(forKey: scope) else { return }
        for tab in removed.tabs {
            tearDownTabResources(tab.id)
        }
    }

    /// 打开文件或网页:已有同一目标的标签就选中它,否则新开一个;面板收起时一并展开。
    /// `pinned`:文件标签打开成固定的(正体)
    func open(_ kind: RightPanelTab.Kind, pinned: Bool = false) {
        isCollapsed = false
        let existing: RightPanelTab?
        if kind == .web(RightPanelTab.blankPage) {
            existing = tabs.first(where: \.isBlankPage)
        } else {
            let key = kind.dedupeKey
            existing = tabs.first { $0.kind.dedupeKey == key }
        }
        var tab = existing ?? RightPanelTab(kind: kind)
        if case .file(let url) = kind, let chat = roll.viewer(in: activeScope) {
            roll.record("打开文件项 \(url.path)", tab: tab.id, for: chat.id)
        }
        if existing != nil {
            selectedID = tab.id
            if pinned { pin(tab.id) }
            return
        }
        if case .file(let url) = kind {
            tab.pageTitle = Self.fileTitle(url)
            tab.isPinned = pinned
        }
        insert(tab)
        selectedID = tab.id
    }

    /// 从文件树另开或切到某个文件标签:带了来源树状态时原样沿用,不让文件树跳目录
    func openFile(_ url: URL, pinned: Bool = false, inheriting tree: FileTabSession.TreeState?) {
        let kind = RightPanelTab.Kind.file(url)
        let existing = tabs.first { $0.kind.dedupeKey == kind.dedupeKey }
        open(kind, pinned: pinned)
        guard let tree, let id = existing?.id ?? selectedID else { return }
        if let existingSession = fileSessions[id] {
            existingSession.applyTreeState(tree)
        } else {
            inheritedFileTrees[id] = tree
            if var saved = restoredFileStates[id] {
                saved.folder = tree.folder
                saved.expanded = tree.expanded.sorted { $0.path < $1.path }
                restoredFileStates[id] = saved
            }
        }
    }

    /// 菜单动作在关闭后才派发，来源标签已切走时不能把旧目标带到新的工作区。
    func openInFileManager(_ url: URL, from source: RightPanelTab.ID) {
        guard selectedID == source, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        open(.file(url))
        guard let tab = selectedTab else { return }
        fileSession(for: tab).revealInList()
    }

    /// 把文件标签固定下来(双击标签、双击列表里的文件、动手编辑时)
    func pin(_ id: RightPanelTab.ID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs[index].isFileTab, !tabs[index].isPinned else { return }
        tabs[index].isPinned = true
        fileSessions[id]?.pinned = true
    }

    /// 标签栏左边一组网页与详情、右边一组文件;数组本身就按这个顺序,关标签选邻居时不乱
    private func insert(_ tab: RightPanelTab) {
        let index = tab.isFileTab ? tabs.count : (tabs.firstIndex(where: \.isFileTab) ?? tabs.count)
        tabs.insert(tab, at: index)
    }

    /// 拖动排序:挪到所在这一组的第 `position` 位,不跨组
    func moveTab(_ id: RightPanelTab.ID, toPosition position: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        var arranged = tabs
        let tab = arranged.remove(at: from)
        let slots = arranged.indices.filter { arranged[$0].isFileTab == tab.isFileTab }
        let index: Int
        if slots.isEmpty {
            index = from
        } else if position < slots.count {
            index = slots[max(position, 0)]
        } else {
            index = slots[slots.count - 1] + 1
        }
        arranged.insert(tab, at: index)
        if arranged.map(\.id) != tabs.map(\.id) { tabs = arranged }
    }

    /// 「浏览文件」「新建文件标签」:从主目录开始
    func openFileBrowser() {
        open(.file(FileManager.default.homeDirectoryForCurrentUser))
    }

    private static func fileTitle(_ url: URL) -> String {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return FileManager.default.displayName(atPath: url.path)
        }
        return url.lastPathComponent
    }

    /// WAI 的浏览器工具开的标签:总是新开(不和用户的标签合并),不抢用户正在看的那个;
    /// 面板上还没有标签时才选中它。收起状态保持不变,浏览器在后台照样能驱动。
    func openAgentTab(_ url: URL) -> RightPanelTab.ID {
        var tab = RightPanelTab(kind: .web(url))
        tab.openedByWAI = true
        insert(tab)
        if selectedID == nil { selectedID = tab.id }
        return tab.id
    }

    /// 打开「后台任务」;`focus` 是要展开并圈出的那一条。
    func openBackgroundTasks(focus id: String? = nil) {
        open(.backgroundTasks)
        focusedBackgroundTaskID = id
    }

    /// 「+」:已有空白标签就选中它,不叠一排空页。
    func openNewBrowserTab() {
        open(.web(RightPanelTab.blankPage))
    }

    /// 新建终端标签:总是新开(同目录可开多个 shell)。WAI 开的展开面板并切过去但不抢焦点;用户开的顺带聚焦。
    @discardableResult
    func openTerminal(cwd: URL? = nil, openedByWAI: Bool = false) -> RightPanelTab.ID {
        isCollapsed = false
        let resolvedCwd = cwd ?? FileManager.default.homeDirectoryForCurrentUser
        var tab = RightPanelTab(kind: .terminal(UUID()))
        tab.openedByWAI = openedByWAI
        tab.pageTitle = Self.terminalTitle(for: resolvedCwd)
        terminalInitialCwds[tab.id] = resolvedCwd
        insert(tab)
        selectedID = tab.id
        if !openedByWAI {
            pendingTerminalFocusID = tab.id
        }
        return tab.id
    }

    func requestTerminalFocus(_ id: RightPanelTab.ID) {
        guard tabs.contains(where: { $0.id == id && !$0.isFileTab }),
              case .terminal = tabs.first(where: { $0.id == id })?.kind else { return }
        pendingTerminalFocusID = id
    }

    func select(_ id: RightPanelTab.ID) {
        guard let item = tabs.first(where: { $0.id == id }) else { return }
        if selectedID != id, let chat = roll.viewer(in: activeScope), let name = objectName(item) {
            roll.record("切换到 \(name) \(item.displayName.prefix(128))", tab: id, for: chat.id)
        }
        selectedID = id
    }

    /// 关掉选中的标签时选中它右边的邻居,没有就选左边的;最后一个标签关掉时面板随之收起。
    /// 文件标签里有没存的修改先问「保存 / 不保存 / 取消」;有命令在跑的终端先确认。
    func close(_ id: RightPanelTab.ID) {
        if let session = fileSessions[id], session.isDirty {
            session.guardUnsaved { [weak self] in self?.remove(id) }
        } else if let session = terminalSessions[id], session.isBusy, let confirmPresenter {
            let name = tabs.first(where: { $0.id == id })?.displayName ?? "终端"
            confirmPresenter(ConfirmRequest(
                title: "「\(name)」里还有命令在跑",
                message: "关闭这个终端标签会结束里面正在执行的命令。",
                confirmTitle: "仍要关闭",
                destructive: true,
                action: { [weak self] in self?.remove(id) }
            ))
        } else {
            remove(id)
        }
    }

    private func remove(_ id: RightPanelTab.ID, preferOpener: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let openerID = tabs[index].openerID
        if let openerID {
            browserSessions[openerID]?.cdp.page.popupClosed(id, byPage: preferOpener)
        }
        tabs.remove(at: index)
        tearDownTabResources(id)
        if tabs.isEmpty { isCollapsed = true }
        guard selectedID == id else { return }
        if preferOpener, let openerID, tabs.contains(where: { $0.id == openerID }) {
            selectedID = openerID
        } else {
            selectedID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    private func tearDownTabResources(_ id: RightPanelTab.ID) {
        roll.detach(tab: id)
        TerminalTools.detach(id)
        roll.stop(tab: id)
        tabViewCache.evict(id)
        faviconPNGs.removeValue(forKey: id)
        browserSessions.removeValue(forKey: id)?.tearDown()
        fileSessions.removeValue(forKey: id)?.tearDown()
        terminalSessions.removeValue(forKey: id)?.tearDown()
        terminalInitialCwds.removeValue(forKey: id)
        restoredFileStates.removeValue(forKey: id)
        inheritedFileTrees.removeValue(forKey: id)
    }

    /// 网页脚本调 window.close() 自关:关闭标签并在被选中时切回来源标签
    func webTabDidCloseItself(_ id: RightPanelTab.ID) {
        guard !isTerminating else { return }
        remove(id, preferOpener: true)
    }

    /// 右键「在新标签页打开」:在来源标签右侧打开(已有同网址就切过去)
    func openWebLink(_ url: URL, after openerID: RightPanelTab.ID) {
        guard !isTerminating else { return }
        isCollapsed = false
        let kind = RightPanelTab.Kind.web(url)
        let key = kind.dedupeKey
        if let existing = tabs.first(where: { $0.kind.dedupeKey == key }) {
            selectedID = existing.id
            return
        }
        var tab = RightPanelTab(kind: kind)
        tab.openerID = openerID
        insertWebTab(tab, after: openerID)
        selectedID = tab.id
    }

    /// 把弹窗或 target=_blank 收编成来源标签旁的新网页标签;非后台且原标签正在看时切过去,不强制展开面板。
    @discardableResult
    func insertPopupTab(from openerID: RightPanelTab.ID, targetURL: URL?, inBackground: Bool,
                        session: BrowserSession? = nil) -> RightPanelTab.ID {
        var tab = RightPanelTab(kind: .web(targetURL ?? RightPanelTab.blankPage))
        tab.openerID = openerID
        let opener = tabs.first(where: { $0.id == openerID })
        let agentInput = browserSessions[openerID]?.agentInput == true
        tab.openedByWAI = agentInput || ((opener?.openedByWAI ?? false) && selectedID != openerID)
        insertWebTab(tab, after: openerID)
        if !inBackground, !agentInput, selectedID == openerID || selectedID == nil { selectedID = tab.id }
        if let session {
            wireBrowserSession(session, for: tab.id)
            browserSessions[tab.id] = session
        }
        browserSessions[openerID]?.cdp.page.popupOpened(tab.id)
        return tab.id
    }

    private func insertWebTab(_ tab: RightPanelTab, after openerID: RightPanelTab.ID) {
        if let openerIndex = tabs.firstIndex(where: { $0.id == openerID }), !tabs[openerIndex].isFileTab {
            tabs.insert(tab, at: openerIndex + 1)
        } else {
            insert(tab)
        }
    }

    private func openPopup(from openerID: RightPanelTab.ID, targetURL: URL?, inBackground: Bool) -> WAICEFBrowser? {
        guard !isTerminating else { return nil }
        guard let session = BrowserSession(popupTargetURL: targetURL) else { return nil }
        insertPopupTab(from: openerID, targetURL: targetURL, inBackground: inBackground, session: session)
        return session.browser
    }

    func toggleCollapsed() {
        isCollapsed.toggle()
    }

    /// ⌘←：逐档展开（收缩 → 展开 → 最大）
    func stepExpand() {
        if isCollapsed {
            isCollapsed = false
        } else if !isMaximized {
            isMaximized = true
        }
    }

    /// ⌘→：逐档收缩（最大 → 展开 → 收缩）
    func stepCollapse() {
        if isCollapsed { return }
        if isMaximized {
            isMaximized = false
        } else {
            isCollapsed = true
        }
    }

    /// 网页标签的浏览器会话,首次显示时才建。
    func browserSession(for tab: RightPanelTab) -> BrowserSession {
        if let session = browserSessions[tab.id] { return session }
        guard case .web(let url) = tab.kind else {
            preconditionFailure("browserSession(for:) 只接受网页标签")
        }
        let session = BrowserSession(url: tab.isBlankPage ? nil : url)
        wireBrowserSession(session, for: tab.id)
        browserSessions[tab.id] = session
        return session
    }

    private func updateTab(_ id: UUID, change: (inout RightPanelTab) -> Void) {
        if let index = tabs.firstIndex(where: { $0.id == id }) {
            change(&tabs[index])
        } else if let scope = savedScopes.first(where: { $0.value.tabs.contains { $0.id == id } })?.key,
                  let index = savedScopes[scope]?.tabs.firstIndex(where: { $0.id == id }) {
            change(&savedScopes[scope]!.tabs[index])
        }
    }

    func cancelCollaboration(_ caller: UUID) {
        roll.endParticipation(caller)
        roll.cancelWaits(for: caller)
        endBrowserTurn(caller, cancelled: true)
    }

    func endBrowserTurn(_ caller: UUID, cancelled: Bool = false) {
        for session in browserSessions.values {
            if cancelled { session.control.abandon(caller) }
            else { session.control.endTurn(caller) }
        }
        for tab in allScopedTabs where tab.browserTargets.contains(caller) {
            updateTab(tab.id) { $0.browserTargets.remove(caller) }
        }
    }

    // 高亮跟随调用开始的顺序，后台标签的迟到回包和用户切换选中页均不改变它。
    private func targetBrowserTab(_ id: UUID, by caller: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              !tabs[index].browserTargets.contains(caller) else { return }
        var next = tabs
        if let previous = next.firstIndex(where: { $0.browserTargets.contains(caller) }) {
            next[previous].browserTargets.remove(caller)
        }
        next[index].browserTargets.insert(caller)
        tabs = next
    }

    private func wireBrowserSession(_ session: BrowserSession, for id: RightPanelTab.ID) {
        session.tabID = id
        let scope = activeScope
        var intent: (viewer: UUID, time: ContinuousClock.Instant, object: InternalRollContext.Object?)?
        session.onUserActivity = { [weak self, weak session] tookOver in
            guard let self, let chat = roll.viewer(in: scope) else { return }
            intent = tookOver ? nil : (chat.id, .now, session?.activityObject)
            let label = BrowserTools.label(for: id)
            roll.record("用户" + (tookOver ? "接管 " : "操作 ") + label, tab: id, for: chat.id,
                        object: session?.activityObject, action: .input)
        }
        // 页面标签只能补充刚刚收到的原生输入。网页事件不能独立发起协作或改变权限。
        session.reply.watcher?.onControlClick = { [weak self, weak session] text, action in
            guard let self, let original = intent, original.time.duration(to: .now) < .seconds(2),
                  session?.agentInput == false, let viewer = roll.viewer(in: scope), viewer.id == original.viewer else { return }
            intent = nil
            let summary = "用户点击 \(BrowserTools.label(for: id)) 的「\(text)」，结果待核对"
            if action, let object = original.object, let state = session?.control.state, state == .idle || state == .reading {
                roll.changed(object, tab: id, viewer: viewer, action: .click, summary: summary)
            } else {
                roll.record(summary, tab: id, for: viewer.id, object: original.object, action: .click)
            }
        }
        session.onDownloaded = { [weak self] path, viewer in
            guard let self, let viewer else { return }
            roll.record("\(BrowserTools.label(for: id)) 下载完成 \(path)", tab: id, for: viewer, source: .system, action: .download)
            roll.downloaded(by: viewer)
        }
        session.openInFileManager = { [weak self] url in self?.openInFileManager(url, from: id) }
        session.downloadViewer = { [weak self] in self?.roll.viewer(in: scope)?.id }
        session.control.onHandBack = { [weak self] caller in self?.roll.handBack(tab: id, to: caller) }
        session.control.onUse = { [weak self] caller in self?.targetBrowserTab(id, by: caller) }
        session.control.onChange = { [weak self] state in
            self?.updateTab(id) {
                $0.browserControl = state
                if !state.acting && state != .reading { $0.browserTargets.removeAll() }
            }
        }
        session.onNavigate = { [weak self] url, title in
            guard let self else { return }
            webTabDidNavigate(id, to: url, title: title)
            guard let viewer = roll.viewer(in: scope), selectedID == id, !isCollapsed,
                  browserSessions[id]?.agentInput == false else { return }
            roll.record("\(BrowserTools.label(for: id)) 页面变化 \(url.host ?? "") \((title ?? "").prefix(128))",
                        tab: id, for: viewer.id, object: browserSessions[id]?.activityObject, source: .system, action: .navigation)
        }
        session.onFavicon = { [weak self] image, png in
            guard let self, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
            self.faviconPNGs[id] = png
            tabs[index].favicon = image
        }
        session.onPopup = { [weak self] url, inBackground in
            self?.openPopup(from: id, targetURL: url, inBackground: inBackground)
        }
        session.onOpenInNewTab = { [weak self] url, inBackground in
            guard let self, !self.isTerminating else { return }
            self.insertPopupTab(from: id, targetURL: url, inBackground: inBackground)
        }
        session.onSelfClose = { [weak self] in
            self?.webTabDidCloseItself(id)
        }
        session.openLinkInNewTab = { [weak self] url in
            self?.openWebLink(url, after: id)
        }
    }

    /// 文件标签的状态,首次显示时才建;之后切标签、收起面板都留着(没存的修改不丢)。
    func fileSession(for tab: RightPanelTab) -> FileTabSession {
        if let session = fileSessions[tab.id] { return session }
        guard case .file(let url) = tab.kind else {
            preconditionFailure("fileSession(for:) 只接受文件标签")
        }
        let id = tab.id
        let saved = restoredFileStates.removeValue(forKey: id)
        let inherited = inheritedFileTrees.removeValue(forKey: id)
        let session = FileTabSession(url: saved?.target ?? url, restoring: saved, inheriting: inherited)
        // 先于回调接上:这里还在画视图,不能回头改标签
        session.pinned = tab.isPinned
        session.onStateChange = { [weak self] in self?.fileStateChanged.send() }
        session.onChange = { [weak self, weak session] url, dirty in
            guard let self, let session, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
            var tab = tabs[index]
            tab.kind = .file(url)
            tab.pageTitle = session.title
            tab.isDirty = dirty
            tab.isPinned = session.pinned
            if tab != tabs[index] { tabs[index] = tab }
        }
        session.confirm = { [weak self] request in self?.confirmPresenter?(request) }
        session.openWeb = { [weak self] url in self?.open(.web(url)) }
        session.openInNewTab = { [weak self] url, pinned, tree in
            self?.openFile(url, pinned: pinned, inheriting: tree)
        }
        let scope = activeScope
        session.openTerminal = { [weak self] folder in
            var isDirectory: ObjCBool = false
            guard let self, selectedID == id, folder.isFileURL,
                  FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
            openTerminal(cwd: folder)
        }
        session.sendToWAI = { [weak self] url in
            guard let self, activeScope == scope, tabs.contains(where: { $0.id == id }) else { return }
            sendToWAI?(url)
        }
        session.onSelectFile = { [weak self] url in
            guard let self, let chat = roll.viewer(in: scope) else { return }
            roll.record("用户选中 \(url.path)", tab: id, for: chat.id, object: .file(url.standardizedFileURL))
        }
        session.onSaved = { [weak self] url in
            guard let self else { return }
            if let chat = roll.viewer(in: scope) {
                roll.changed(.file(url.standardizedFileURL), tab: id, viewer: chat, action: .save,
                             summary: "用户保存 f-\(id.uuidString) \(url.path)")
            }
            roll.saved(tab: id, url: url)
        }
        session.onItemMoved = { [weak self] old, new in
            self?.roll.moved(old, to: new, tab: id, scope: scope)
            self?.roll.fileChanged(from: old, to: new)
            self?.fileSessions.values.forEach { $0.itemMoved(from: old, to: new) }
            self?.moveUnopenedTabs(from: old, to: new)
        }
        session.onItemRemoved = { [weak self] url in
            if let chat = self?.roll.viewer(in: scope) {
                self?.roll.record("用户移到废纸篓 \(url.path)", tab: id, for: chat.id, object: .file(url.standardizedFileURL), action: .remove)
            }
            self?.roll.fileChanged(from: url, to: nil)
            self?.fileSessions.values.forEach { $0.itemRemoved(url) }
        }
        fileSessions[id] = session
        // 上次的文件不在了、退到了文件夹:标签跟过去。这里还在画视图,挪到下一拍
        if saved != nil, (session.selection ?? session.folder) != url {
            DispatchQueue.main.async { [weak session] in session?.notifyChange() }
        }
        return session
    }

    /// 还没显示过的复原标签没有会话,改名时在这里跟过去
    private func moveUnopenedTabs(from old: URL, to new: URL) {
        for (id, state) in restoredFileStates {
            let updated = state.moved(from: old, to: new)
            guard updated != state else { continue }
            restoredFileStates[id] = updated
            guard let index = tabs.firstIndex(where: { $0.id == id }) else { continue }
            tabs[index].kind = .file(updated.target)
            tabs[index].pageTitle = Self.fileTitle(updated.target)
        }
    }

    var liveTabIDs: Set<UUID> { Set(allScopedTabs.map(\.id)) }

    /// 仅检查已经挂载的编辑器，别名和硬链接也要保护同一份草稿。
    func hasUnsavedChanges(at url: URL, identity: String?) -> Bool {
        fileSessions.values.contains { session in
            guard session.isDirty, let selected = session.selection else { return false }
            if selected.standardizedFileURL.path == url.path { return true }
            guard let identity else { return false }
            return PanelFileVersion.read(selected)?.identity == identity
        }
    }

    func accepts(_ caller: ChatSession) -> Bool {
        if caller.role == .research {
            guard let run = caller.researchRunID else { return false }
            return activeScope == .research(run)
        }
        return activeScope == .shared
    }

    private var allScopedTabs: [RightPanelTab] {
        tabs + savedScopes.values.flatMap(\.tabs)
    }

    /// 改了没存的文件标签(退出前要问)
    var unsavedFileSessions: [FileTabSession] {
        allScopedTabs.compactMap { fileSessions[$0.id] }.filter(\.isDirty)
    }

    /// 还有命令在跑的终端标签(退出前要问)
    var busyTerminalSessions: [TerminalSession] {
        allScopedTabs.compactMap { terminalSessions[$0.id] }.filter(\.isBusy)
    }

    /// 退出应用前全量清理残留终端进程组与缓存标签视图。
    func tearDownAllTerminals() {
        tabViewCache.tearDownAll()
        for session in terminalSessions.values {
            session.tearDown(synchronous: true)
        }
        terminalSessions.removeAll()
        terminalInitialCwds.removeAll()
    }

    /// 终端会话:首次显示或 WAI 操作时建;切标签、收起面板都留着。
    func terminalSession(for tab: RightPanelTab, startImmediately: Bool = true) -> TerminalSession {
        if let session = terminalSessions[tab.id] {
            if startImmediately { session.startIfNeeded() }
            return session
        }
        guard case .terminal = tab.kind else {
            preconditionFailure("terminalSession(for:) 只接受终端标签")
        }
        let id = tab.id
        let cwd = terminalInitialCwds[id] ?? FileManager.default.homeDirectoryForCurrentUser
        let label = TerminalTools.label(for: id)
        let session = TerminalSession(tabID: id, sessionLabel: label, cwd: cwd, openedByWAI: tab.openedByWAI)
        session.setSelected(!isCollapsed && selectedID == id)
        let scope = activeScope
        session.onCommandRecord = { [weak self] command in
            guard let self, command.unfinished != true else { return }
            let summary = "\(label) 第 \(command.n) 条命令结束，来源 \(command.by.rawValue)，退出码 \(command.exitCode.map(String.init) ?? "未知")"
            if command.by == .user, let viewer = roll.viewer(in: scope) {
                roll.changed(.terminal(id), tab: id, viewer: viewer, action: .command, summary: summary)
            } else if let viewer = roll.viewer(in: scope) {
                roll.record(summary, tab: id, for: viewer.id, object: .terminal(id),
                            source: command.by == .wai ? .wai : .system, action: .command)
            }
            roll.completed(tab: id, command: command, summary: summary)
        }
        session.onCwdChange = { [weak self] newCwd in
            guard let self, let index = self.tabs.firstIndex(where: { $0.id == id }) else { return }
            let title = Self.terminalTitle(for: newCwd)
            if self.tabs[index].pageTitle != title {
                self.tabs[index].pageTitle = title
            }
        }
        terminalSessions[id] = session
        if startImmediately { session.startIfNeeded() }
        return session
    }

    func terminalCwd(for id: RightPanelTab.ID) -> URL? {
        terminalSessions[id]?.currentCwdResolved() ?? terminalInitialCwds[id]
    }

    private static func terminalTitle(for cwd: URL) -> String {
        let name = cwd.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "终端" : "\(name) 终端"
    }

    private func syncTerminalSelection() {
        for (id, session) in terminalSessions {
            session.setSelected(!isCollapsed && selectedID == id)
        }
    }

    /// 全部存下;有一个存不进去就返回 false(原因挂在那个标签的提示条上)
    func saveAllFiles() -> Bool {
        var allSaved = true
        for session in unsavedFileSessions where !session.save() { allSaved = false }
        return allSaved
    }

    /// 浏览器里点链接、前进后退后,标签跟到当前页,后续去重按新地址算。
    func webTabDidNavigate(_ id: RightPanelTab.ID, to url: URL, title: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              case .web = tabs[index].kind else { return }
        tabs[index].kind = .web(url)
        tabs[index].pageTitle = title
    }

    // MARK: 退出重启后复原标签

    /// 标签存在浏览器资料目录旁边;登录状态本来就在资料目录里,网页标签复原后不用重新登录。
    static var savedTabsFile: URL {
        AppPaths.browserProfileRoot.deletingLastPathComponent().appendingPathComponent("browser-tabs.json")
    }

    private struct SavedTabs: Codable, Sendable {
        struct Tab: Codable, Sendable {
            let id: UUID
            let url: URL
            let title: String?
            /// 站点图标 PNG:复原后还没加载的标签也显示原来的图标
            let favicon: Data?
            let openedByWAI: Bool
        }
        struct FileTab: Codable, Sendable {
            let id: UUID
            let title: String?
            let state: FileTabSession.SavedState
            /// 加固定状态之前存的档没有这一项,当没固定
            var pinned: Bool?
        }
        let tabs: [Tab]
        /// 加文件标签之前存的档没有这一段
        var fileTabs: [FileTab]?
        let selected: UUID?
    }

    private final class TabsDiskWriter: @unchecked Sendable {
        private let queue = DispatchQueue(label: "wai.rightPanel.tabsWriter", qos: .utility)
        private var lastSaved: Data?

        func write(_ payload: SavedTabs, to file: URL, synchronous: Bool) {
            let work: @Sendable () -> Void = {
                guard let data = try? JSONEncoder().encode(payload), data != self.lastSaved else { return }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                if (try? data.write(to: file, options: .atomic)) != nil {
                    self.lastSaved = data
                }
            }
            if synchronous { queue.sync(execute: work) } else { queue.async(execute: work) }
        }
    }

    private var saver: AnyCancellable?
    private let tabsWriter = TabsDiskWriter()
    private var isTerminating = false

    /// 退出前先同步落盘，再冻结自动保存与被动关页回调。
    func prepareForTermination() {
        guard !isTerminating else { return }
        saveTabs(synchronous: true)
        isTerminating = true
        saver?.cancel()
        saver = nil
        for session in browserSessions.values {
            session.prepareForTermination()
        }
    }

    /// 主窗口启动时调一次:按原顺序放回上次的网页与文件标签,之后一变就存。
    /// 网页只记当前网址、标题与图标,文件标签记位置;前进后退历史不留,内容等标签第一次显示时才加载。
    /// 离屏截图不调,不碰真实数据。
    func restoreTabs() {
        if let data = try? Data(contentsOf: Self.savedTabsFile),
           let saved = try? JSONDecoder().decode(SavedTabs.self, from: data) {
            let web = saved.tabs.map { item -> RightPanelTab in
                var tab = RightPanelTab(kind: .web(item.url), id: item.id)
                tab.pageTitle = item.title
                if let png = item.favicon {
                    faviconPNGs[item.id] = png
                    tab.favicon = Self.faviconImage(png)
                }
                tab.openedByWAI = item.openedByWAI
                return tab
            }
            let files = (saved.fileTabs ?? []).map { item -> RightPanelTab in
                restoredFileStates[item.id] = item.state
                var tab = RightPanelTab(kind: .file(item.state.target), id: item.id)
                tab.pageTitle = item.title
                tab.isPinned = item.pinned ?? false
                return tab
            }
            tabs.insert(contentsOf: web, at: tabs.firstIndex(where: \.isFileTab) ?? tabs.count)
            tabs.append(contentsOf: files)
            if selectedID == nil {
                let restored = web + files
                selectedID = restored.first { $0.id == saved.selected }?.id ?? restored.last?.id
            }
        }
        saver = Publishers.Merge(
            Publishers.CombineLatest($tabs, $selectedID).dropFirst().map { _ in () },
            fileStateChanged)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.saveTabs(synchronous: false) } }
    }

    /// 标签变动后异步存盘；退出前同步调用，确保最后半秒的变动落盘。
    func saveTabs(synchronous: Bool = true) {
        guard saver != nil else { return }
        let persistedTabs = activeScope == .shared ? tabs : (savedScopes[.shared]?.tabs ?? [])
        let persistedSelected = activeScope == .shared ? selectedID : savedScopes[.shared]?.selectedID
        let web = persistedTabs.compactMap { tab -> SavedTabs.Tab? in
            guard case .web(let url) = tab.kind else { return nil }
            let png = faviconPNGs[tab.id] ?? tab.favicon.flatMap(Self.faviconPNG)
            return SavedTabs.Tab(id: tab.id, url: url, title: tab.pageTitle,
                                 favicon: png, openedByWAI: tab.openedByWAI)
        }
        let files = persistedTabs.compactMap { tab -> SavedTabs.FileTab? in
            guard case .file(let url) = tab.kind else { return nil }
            let inherited = inheritedFileTrees[tab.id].map { tree in
                FileTabSession.SavedState(folder: tree.folder, selection: url,
                                          expanded: tree.expanded.sorted { $0.path < $1.path },
                                          editing: false, scrollY: 0)
            }
            let state = fileSessions[tab.id]?.savedState ?? restoredFileStates[tab.id] ?? inherited ?? .opened(url)
            return SavedTabs.FileTab(id: tab.id, title: tab.pageTitle, state: state, pinned: tab.isPinned)
        }
        let kept = Set(web.map(\.id) + files.map(\.id))
        let selected = persistedSelected.flatMap { kept.contains($0) ? $0 : nil }
        let payload = SavedTabs(tabs: web, fileTabs: files, selected: selected)
        tabsWriter.write(payload, to: Self.savedTabsFile, synchronous: synchronous)
    }

    private static func faviconPNG(_ image: NSImage) -> Data? {
        let rep = image.representations.first as? NSBitmapImageRep
            ?? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        return rep?.representation(using: .png, properties: [:])
    }

    private static func faviconImage(_ png: Data) -> NSImage? {
        guard let image = NSImage(data: png) else { return nil }
        image.size = NSSize(width: 16, height: 16)   // 与浏览器回填的图标一样,2 倍像素按 16pt 显示
        return image
    }
}
