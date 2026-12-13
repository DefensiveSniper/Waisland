import AppKit
import Combine
import ScreenCaptureKit

/// 输入框里「@」引用的东西:右侧面板的网页、终端与文件标签,空间页面,以及别的应用开着的窗口。
/// 发出去的是一行定位:文件是路径,网页带标签号与网址,终端带编号与目录,空间带编号与目录,应用窗口带应用名与窗口标题(在当前桌面的另附一张截图)。
struct TabMention: Identifiable, Equatable {
    enum Kind: Equatable { case web, terminal, file, space, window }

    /// 空间页面的来历
    struct Space: Equatable, Sendable {
        let id: String
        let folder: URL
        let symbol: String
    }

    /// 应用窗口的来历
    struct Window: Equatable, Sendable {
        let app: String
        let pid: pid_t
        let number: CGWindowID
        /// 在当前桌面上看得见;最小化、在其他桌面的为 false
        let onScreen: Bool
    }

    let id: String
    let kind: Kind
    let title: String
    /// 行右侧的小字:网页是站点,文件是所在文件夹,窗口不在当前桌面时注明
    let detail: String
    let icon: NSImage?
    let url: URL
    var tabID: RightPanelTab.ID?
    var space: Space?
    var window: Window?

    /// 面板上能引用的标签:网页(空白页除外)、终端与文件
    init?(_ tab: RightPanelTab) {
        switch tab.kind {
        case .file(let url):
            kind = .file
            self.url = url
            detail = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        case .web(let url):
            guard !tab.isBlankPage else { return nil }
            kind = .web
            self.url = url
            detail = url.isFileURL ? (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                                   : url.host ?? url.absoluteString
        case .terminal(let sessionID):
            kind = .terminal
            self.url = URL(string: "wai-terminal:\(sessionID.uuidString)")!
            detail = tab.displayName
        case .detail, .researchMember, .backgroundTasks:
            return nil
        }
        id = tab.id.uuidString
        tabID = tab.id
        title = tab.displayName
        icon = tab.favicon
    }

    @MainActor
    init?(_ tab: RightPanelTab, panel: RightPanelModel) {
        self.init(tab)
        if case .terminal = tab.kind, let cwd = panel.terminalCwd(for: tab.id) {
            let folder = (cwd.path as NSString).abbreviatingWithTildeInPath
            // 用 detail 展示目录,title 保持标签名
            self = TabMention(
                id: id, kind: .terminal, title: tab.displayName, detail: folder,
                icon: nil, url: url, tabID: tab.id, space: nil, window: nil
            )
        }
    }

    private init(id: String, kind: Kind, title: String, detail: String, icon: NSImage?, url: URL, tabID: RightPanelTab.ID?, space: Space?, window: Window?) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.icon = icon
        self.url = url
        self.tabID = tabID
        self.space = space
        self.window = window
    }

    @MainActor
    init(space: SpaceInfo) {
        kind = .space
        id = "space-\(space.id)"
        title = space.name
        detail = space.description.isEmpty ? space.id : space.description
        icon = SpaceIconCache.image(for: space)
        url = URL(string: "\(SpaceFiles.scheme)://\(space.id)")!
        self.space = Space(id: space.id, folder: space.folder, symbol: space.icon)
    }

    init(window: Window, title: String, icon: NSImage?) {
        kind = .window
        id = "window-\(window.number)"
        self.title = title
        detail = window.onScreen ? "" : "不在当前桌面"
        self.icon = icon
        url = URL(string: "wai-window:\(window.number)")!
        self.window = window
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query)
            || detail.localizedCaseInsensitiveContains(query)
            || (space?.id.localizedCaseInsensitiveContains(query) ?? false)
            || (window?.app.localizedCaseInsensitiveContains(query) ?? false)
    }
}

/// 别的应用开着的窗口。标题要有屏幕录制权限才读得到,读不到时用应用名
enum AppWindows {
    /// 离屏出图用的固定候选,设了就不读本机窗口
    nonisolated(unsafe) static var fixture: [TabMention]?

    static func list() -> [TabMention] {
        if let fixture { return fixture }
        guard let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        var apps: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != own {
            apps[app.processIdentifier] = app
        }
        var titled: [pid_t: [TabMention]] = [:]
        var untitled: [pid_t: TabMention] = [:]
        for item in info {
            guard (item[kCGWindowLayer as String] as? Int) == 0,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t, let app = apps[pid],
                  let number = item[kCGWindowNumber as String] as? CGWindowID,
                  let boundsInfo = item[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo),
                  bounds.width >= 160, bounds.height >= 100,
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            let name = app.localizedName ?? "应用"
            let window = TabMention.Window(app: name, pid: pid, number: number,
                                           onScreen: item[kCGWindowIsOnscreen as String] as? Bool ?? false)
            let title = (item[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // 有的应用留着看不见的内部面板,标题是视图类名(ConvTabListView 这种),不列
            if !window.onScreen, title.range(of: "^[A-Z][A-Za-z0-9]*(View|Window|Panel|Controller)$",
                                             options: .regularExpression) != nil { continue }
            if title.isEmpty {
                // 没标题的窗口(读不到或本来就没有)每个应用只留一个,用应用名
                if untitled[pid] == nil || (window.onScreen && untitled[pid]?.window?.onScreen == false) {
                    untitled[pid] = TabMention(window: window, title: name, icon: app.icon)
                }
            } else if !(titled[pid] ?? []).contains(where: { $0.title == title }) {
                titled[pid, default: []].append(TabMention(window: window, title: title, icon: app.icon))
            }
        }
        let pids = Set(titled.keys).union(untitled.keys).sorted {
            (apps[$0]?.localizedName ?? "").localizedStandardCompare(apps[$1]?.localizedName ?? "") == .orderedAscending
        }
        return pids.flatMap { pid in titled[pid] ?? untitled[pid].map { [$0] } ?? [] }
    }

    /// 窗口此刻的样子,存成一张图(被别的窗口挡着也截得到;不在当前桌面的截不到)
    static func capture(_ window: TabMention.Window) async -> URL? {
        guard window.onScreen,
              let content = try? await SCShareableContent.excludingDesktopWindows(
                  false, onScreenWindowsOnly: true),
              let scWindow = content.windows.first(where: { $0.windowID == window.number })
        else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(max(1, filter.pointPixelScale))
        cfg.width = max(2, Int((filter.contentRect.width * scale).rounded()))
        cfg.height = max(2, Int((filter.contentRect.height * scale).rounded()))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(
                  contentFilter: filter, configuration: cfg),
              image.width > 1, image.height > 1,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              let file = try? PastedImageStore.newPasteURL(),
              (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        return file
    }
}

/// 引用的文字形式。输入框草稿、气泡和发给模型的都是这一串,所以换会话回来还能还原成小标签。
enum TabReference {
    enum Target: Equatable {
        case web(URL)
        case terminal(session: String)
        case space(id: String)
        case window(app: String)
    }

    struct Match {
        let range: NSRange
        /// 小标签上露出来的那段
        let titleRange: NSRange
        let title: String
        let target: Target
    }

    private static let webPattern = try? NSRegularExpression(pattern: "@浏览器标签 (t\\d+)「([^」\\n]*)」 (\\S+)")
    private static let terminalPattern = try? NSRegularExpression(pattern: "@终端 (s\\d+)「([^」\\n]*)」(?: (\\S+))?")
    private static let spacePattern = try? NSRegularExpression(pattern: "@空间 ([a-z0-9][a-z0-9-]*)「([^」\\n]*)」(?: (\\S+))?")
    private static let windowPattern = try? NSRegularExpression(pattern: "@应用窗口「([^」\\n]+)」「([^」\\n]*)」")

    static func text(tab: String, title: String, url: URL) -> String {
        "@浏览器标签 \(tab)「\(clean(title))」 \(url.absoluteString)"
    }

    static func terminalText(session: String, title: String, cwd: String) -> String {
        let cleanedCwd = cwd.split(whereSeparator: \.isNewline).joined(separator: " ")
        return cleanedCwd.isEmpty
            ? "@终端 \(session)「\(clean(title))」"
            : "@终端 \(session)「\(clean(title))」 \(cleanedCwd)"
    }

    static func spaceText(id: String, title: String, folder: String) -> String {
        let cleanedFolder = folder.split(whereSeparator: \.isNewline).joined(separator: " ")
        return cleanedFolder.isEmpty
            ? "@空间 \(id)「\(clean(title))」"
            : "@空间 \(id)「\(clean(title))」 \(cleanedFolder)"
    }

    static func windowText(app: String, title: String) -> String {
        "@应用窗口「\(clean(app))」「\(clean(title))」"
    }

    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "」", with: "").split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// 文字里所有的引用,按出现先后
    static func matches(in text: String) -> [Match] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        let web: [Match] = (webPattern?.matches(in: text, range: all) ?? []).compactMap { match in
            guard let url = URL(string: ns.substring(with: match.range(at: 3))) else { return nil }
            let titleRange = match.range(at: 2)
            return Match(range: match.range, titleRange: titleRange, title: ns.substring(with: titleRange), target: .web(url))
        }
        let terminals: [Match] = (terminalPattern?.matches(in: text, range: all) ?? []).map { match in
            let session = ns.substring(with: match.range(at: 1))
            let titleRange = match.range(at: 2)
            let title = ns.substring(with: titleRange)
            return Match(range: match.range, titleRange: titleRange, title: title.isEmpty ? session : title,
                         target: .terminal(session: session))
        }
        let spaces: [Match] = (spacePattern?.matches(in: text, range: all) ?? []).map { match in
            let id = ns.substring(with: match.range(at: 1))
            let titleRange = match.range(at: 2)
            let title = ns.substring(with: titleRange)
            return Match(range: match.range,
                         titleRange: titleRange.length > 0 ? titleRange : match.range(at: 1),
                         title: title.isEmpty ? id : title,
                         target: .space(id: id))
        }
        let windows: [Match] = (windowPattern?.matches(in: text, range: all) ?? []).map { match in
            let app = ns.substring(with: match.range(at: 1))
            let titleRange = match.range(at: 2).length > 0 ? match.range(at: 2) : match.range(at: 1)
            return Match(range: match.range, titleRange: titleRange, title: ns.substring(with: titleRange),
                         target: .window(app: app))
        }
        return (web + terminals + spaces + windows).sorted { $0.range.location < $1.range.location }
    }
}

/// 「@」候选的状态。输入框报告光标处的查询词,按键经 `handle` 进来
@MainActor
final class TabMentionPicker: ObservableObject {
    @Published private(set) var items: [TabMention] = []
    @Published var selection = 0

    let panel: RightPanelModel
    let spaces: SpacesModel?
    /// 把选中的写进输入框;输入框接上
    var insert: ((TabMention) -> Void)?
    /// 应用窗口的截图收成附件;会话页接上
    var attach: ((URL) -> Void)?
    private var query: String?
    /// 这一次「@」弹出时取的全部候选,打字筛选时不再重新列窗口
    private var pool: [TabMention] = []
    /// 按过 Esc 的那个「@」:继续打字也不再弹
    private var dismissedAt: Int?

    init(panel: RightPanelModel, spaces: SpacesModel? = nil) {
        self.panel = panel
        self.spaces = spaces
    }

    var isOpen: Bool { !items.isEmpty }

    private func currentSpaces() -> [SpaceInfo] {
        guard let spaces else { return [] }
        if spaces.loaded { return spaces.spaces }
        let order = UserDefaults.standard.stringArray(forKey: SpacesModel.orderKey) ?? []
        return SpaceLibrary.ordered(SpaceLibrary.load(root: spaces.root), by: order)
    }

    /// 光标不在「@词」上时传 nil
    func update(_ found: (location: Int, query: String)?) {
        guard let found else {
            dismissedAt = nil
            close()
            return
        }
        if dismissedAt != found.location { dismissedAt = nil }
        guard dismissedAt == nil else {
            close()
            return
        }
        guard found.query != query || !isOpen else { return }
        let opening = query == nil
        if opening {
            // 顺序：右侧面板标签 → 空间（位于系统应用上一层）→ 系统应用窗口
            let tabItems = panel.tabs.compactMap { TabMention($0, panel: panel) }
            let spaceItems = currentSpaces().map { TabMention(space: $0) }
            pool = tabItems + spaceItems + AppWindows.list()
        }
        let list = pool.filter { $0.matches(found.query) }
        query = found.query
        items = list
        // 刚弹出时停在正看着的标签上,打字筛选后从第一个开始
        selection = opening && found.query.isEmpty
            ? (panel.selectedID.flatMap { id in list.firstIndex { $0.tabID == id } } ?? 0)
            : 0
    }

    func handle(_ nav: SlashNav) -> Bool {
        guard isOpen else { return false }
        switch nav {
        case .up: selection = max(selection - 1, 0)
        case .down: selection = min(selection + 1, items.count - 1)
        case .complete, .accept: commit(selection)
        case .dismiss: dismiss()
        }
        return true
    }

    func commit(_ index: Int) {
        guard items.indices.contains(index) else { return }
        let mention = items[index]
        close()
        insert?(mention)
        if let window = mention.window, window.onScreen {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let shot = await AppWindows.capture(window) else { return }
                await MainActor.run { [weak self] in
                    self?.attach?(shot)
                }
            }
        }
    }

    /// 发出去的那串文字。网页标签这时才编号
    func plainText(of mention: TabMention) -> String {
        switch mention.kind {
        case .file:
            return mention.url.path
        case .web:
            let label = mention.tabID.map(BrowserTools.label(for:)) ?? ""
            return TabReference.text(tab: label, title: mention.title, url: mention.url)
        case .terminal:
            let label = mention.tabID.map(TerminalTools.label(for:)) ?? ""
            let cwd = mention.tabID.flatMap { panel.terminalCwd(for: $0)?.path } ?? mention.detail
            return TabReference.terminalText(session: label, title: mention.title, cwd: cwd)
        case .space:
            guard let space = mention.space else { return mention.title }
            let folder = (space.folder.path as NSString).abbreviatingWithTildeInPath
            return TabReference.spaceText(id: space.id, title: mention.title, folder: folder)
        case .window:
            return TabReference.windowText(app: mention.window?.app ?? "", title: mention.title)
        }
    }

    /// Esc:这个「@」当普通字符
    var dismissLocation: (() -> Int?)?

    private func dismiss() {
        dismissedAt = dismissLocation?()
        close()
    }

    private func close() {
        query = nil
        pool = []
        if !items.isEmpty { items = [] }
        selection = 0
    }
}

// MARK: - 桌面端输入框浮层共用样式（「@」与「/」像素一致，随 .chatSlashAndSkeleton 主题联动）

@MainActor
final class ComposerDroplistSeparatorNSView: FlippedNSView {
    private let line = FlippedNSView()

    init(width: CGFloat, identifier: NSUserInterfaceItemIdentifier) {
        let rowW = max(1, width)
        super.init(frame: NSRect(x: 0, y: 0, width: rowW, height: ComposerDroplistStyle.separatorHeight))
        self.identifier = identifier
        line.wantsLayer = true
        line.autoresizingMask = [.width]
        line.frame = NSRect(x: 6, y: 5, width: max(1, rowW - 12), height: 0.5)
        addSubview(line)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(palette: ComposerDroplistStyle.ResolvedPalette? = nil) {
        let p = palette ?? ComposerDroplistStyle.currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.layer?.backgroundColor = p.separatorColor
        CATransaction.commit()
    }
}

@MainActor
enum ComposerDroplistStyle {
    struct ResolvedPalette {
        let isThemed: Bool
        let panelBackground: CGColor
        let panelBorder: CGColor
        let panelBorderWidth: CGFloat
        let separatorColor: CGColor
        let selectedFill: CGColor
        let selectedBorder: CGColor
        let selectedBorderWidth: CGFloat
        let hoverFill: CGColor
        let selectedIconTint: NSColor
        let windowBarSelected: CGColor
        let windowBarNormal: CGColor
    }

    static let backgroundColor = NSColor(srgbRed: 0x2C / 255, green: 0x2C / 255, blue: 0x2C / 255, alpha: 1)
    static let borderColor = NSColor.white.withAlphaComponent(0.12)
    static let hoverFill = NSColor.white.withAlphaComponent(0.07)
    static let borderWidth: CGFloat = 0.5
    static let cornerRadius: CGFloat = 10
    static let rowCornerRadius: CGFloat = 6
    static let rowHeight: CGFloat = 30
    static let labelHeight: CGFloat = 22
    static let separatorHeight: CGFloat = 11
    static let padding: CGFloat = 5
    static let maxHeight: CGFloat = 320

    static func currentPalette(store: ThemeStore? = nil) -> ResolvedPalette {
        let store = store ?? ThemeStore.shared
        let themed = store.active.slot(.chatSlashAndSkeleton)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false
        guard themed else {
            return ResolvedPalette(
                isThemed: false,
                panelBackground: backgroundColor.cgColor,
                panelBorder: borderColor.cgColor,
                panelBorderWidth: borderWidth,
                separatorColor: borderColor.cgColor,
                selectedFill: DeskNSInk.highlight.cgColor,
                selectedBorder: NSColor.clear.cgColor,
                selectedBorderWidth: 0,
                hoverFill: hoverFill.cgColor,
                selectedIconTint: .white,
                windowBarSelected: NSColor.white.withAlphaComponent(0.5).cgColor,
                windowBarNormal: NSColor.white.withAlphaComponent(0.18).cgColor
            )
        }
        let tokens = store.active.tokens
        // 将主题 composerFill 合成到不透明深灰底，贴合输入卡色调且避免透出背后正文
        let base = Double(0x2C) / 255.0
        let fill = tokens.composerFill
        let bg = NSColor(
            srgbRed: fill.r * fill.a + base * (1 - fill.a),
            green: fill.g * fill.a + base * (1 - fill.a),
            blue: fill.b * fill.a + base * (1 - fill.a),
            alpha: 1
        )
        let sep = tokens.hairlineAccent.withAlpha(min(0.28, tokens.hairlineAccent.a))
        return ResolvedPalette(
            isThemed: true,
            panelBackground: bg.cgColor,
            panelBorder: tokens.userBubbleBorder.cgColor,
            panelBorderWidth: 1,
            separatorColor: sep.cgColor,
            selectedFill: tokens.accent.withAlpha(0.18).cgColor,
            selectedBorder: tokens.accent.withAlpha(0.36).cgColor,
            selectedBorderWidth: 0.5,
            hoverFill: tokens.accent.withAlpha(0.08).cgColor,
            selectedIconTint: tokens.accent.nsColor,
            windowBarSelected: tokens.accent.withAlpha(0.85).cgColor,
            windowBarNormal: tokens.accent.withAlpha(0.28).cgColor
        )
    }

    static func applyPanelChrome(to panelBox: NSView, palette: ResolvedPalette? = nil) {
        let palette = palette ?? currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panelBox.layer?.backgroundColor = palette.panelBackground
        panelBox.layer?.borderColor = palette.panelBorder
        panelBox.layer?.borderWidth = palette.panelBorderWidth
        CATransaction.commit()
    }

    static func configureShell(
        container: NSView,
        panelBox: NSView,
        scrollView: NSScrollView,
        tableView: NSTableView,
        columnID: String
    ) {
        container.wantsLayer = true
        container.clipsToBounds = false
        container.layer?.shadowColor = NSColor.black.cgColor
        container.layer?.shadowOpacity = 0.45
        container.layer?.shadowRadius = 16
        container.layer?.shadowOffset = CGSize(width: 0, height: -6)

        panelBox.wantsLayer = true
        panelBox.clipsToBounds = true
        panelBox.layer?.cornerRadius = cornerRadius
        panelBox.layer?.cornerCurve = .continuous
        applyPanelChrome(to: panelBox)

        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerStyle = .overlay

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(columnID))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.refusesFirstResponder = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        scrollView.documentView = tableView
        panelBox.addSubview(scrollView)
        container.addSubview(panelBox)
    }

    static func makeSeparatorRow(width: CGFloat, identifier: NSUserInterfaceItemIdentifier) -> ComposerDroplistSeparatorNSView {
        ComposerDroplistSeparatorNSView(width: width, identifier: identifier)
    }
}

// MARK: - 纯 AppKit 「@」引用候选面板(NSTableView)

@MainActor
final class TabMentionPanelNSView: FlippedNSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum Entry {
        case separator
        case header(TabMention)
        case item(index: Int, mention: TabMention)
    }

    static let panelWidth: CGFloat = 400
    private static let rowHeight = ComposerDroplistStyle.rowHeight
    private static let labelHeight = ComposerDroplistStyle.labelHeight
    private static let appHeight: CGFloat = 28
    private static let separatorHeight = ComposerDroplistStyle.separatorHeight
    private static let padding = ComposerDroplistStyle.padding
    private static let maxHeight = ComposerDroplistStyle.maxHeight
    private static let separatorID = NSUserInterfaceItemIdentifier("TabMentionSeparator")
    private static let headerID = NSUserInterfaceItemIdentifier("TabMentionHeader")
    private static let itemID = NSUserInterfaceItemIdentifier("TabMentionItem")

    private let panelBox = FlippedNSView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()

    private weak var picker: TabMentionPicker?
    private var cancellables: Set<AnyCancellable> = []
    private var items: [TabMention] = []
    private var selection = 0
    private var hoveredItemIndex: Int?
    private var entries: [Entry] = []
    private var tableRowForItemIndex: [Int: Int] = [:]
    private var pendingScrollToSelection = false
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    var onLayoutChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ComposerDroplistStyle.configureShell(
            container: self,
            panelBox: panelBox,
            scrollView: scrollView,
            tableView: tableView,
            columnID: "mention"
        )
        tableView.dataSource = self
        tableView.delegate = self
        isHidden = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let palette = ComposerDroplistStyle.currentPalette()
        ComposerDroplistStyle.applyPanelChrome(to: panelBox, palette: palette)
        for row in 0..<entries.count {
            if let sep = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ComposerDroplistSeparatorNSView {
                sep.applyTheme(palette: palette)
            }
        }
        refreshRowHighlights()
    }

    var panelBorderColorForTesting: CGColor? { panelBox.layer?.borderColor }
    var panelBackgroundColorForTesting: CGColor? { panelBox.layer?.backgroundColor }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    var preferredSize: NSSize {
        guard !items.isEmpty else { return .zero }
        var contentH = Self.padding * 2
        for e in entries {
            switch e {
            case .separator: contentH += Self.separatorHeight
            case .header(let m): contentH += (m.kind == .window ? Self.appHeight : Self.labelHeight)
            case .item: contentH += Self.rowHeight
            }
        }
        return NSSize(width: Self.panelWidth, height: min(contentH, Self.maxHeight))
    }

    var tableStyleForTesting: NSTableView.Style { tableView.style }
    func itemCellForTesting(itemIndex: Int) -> NSView? {
        guard let row = tableRowForItemIndex[itemIndex] else { return nil }
        return tableView.view(atColumn: 0, row: row, makeIfNecessary: true)
    }

    func bind(picker: TabMentionPicker) {
        guard self.picker !== picker else { return }
        self.picker = picker
        cancellables.removeAll()
        items = picker.items
        selection = picker.selection
        rebuildEntries()

        picker.$items
            .dropFirst()
            .sink { [weak self] next in
                guard let self else { return }
                self.items = next
                self.hoveredItemIndex = nil
                self.rebuildEntries()
            }
            .store(in: &cancellables)

        picker.$selection
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] next in
                guard let self else { return }
                self.selection = next
                self.refreshRowHighlights()
                self.scrollSelectionIntoView()
            }
            .store(in: &cancellables)
    }

    private func rebuildEntries() {
        entries.removeAll(keepingCapacity: true)
        tableRowForItemIndex.removeAll(keepingCapacity: true)
        for (i, item) in items.enumerated() {
            if i > 0, items[i - 1].kind != item.kind {
                entries.append(.separator)
            }
            let startsGroup: Bool = {
                guard i > 0 else { return true }
                let prev = items[i - 1]
                if item.kind == .window { return prev.window?.pid != item.window?.pid }
                return prev.kind != item.kind
            }()
            if startsGroup {
                entries.append(.header(item))
            }
            tableRowForItemIndex[i] = entries.count
            entries.append(.item(index: i, mention: item))
        }
        let wasVisible = !isHidden
        isHidden = items.isEmpty
        if wasVisible, isHidden {
            cancelVisibleTooltips()
        }
        tableView.reloadData()
        if !isHidden {
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            pendingScrollToSelection = true
        }
        needsLayout = true
        onLayoutChanged?()
    }

    private func scrollSelectionIntoView() {
        guard !isHidden, scrollView.contentView.bounds.height > 1 else {
            pendingScrollToSelection = !isHidden
            return
        }
        pendingScrollToSelection = false
        guard selection > 0 else {
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            return
        }
        if let row = tableRowForItemIndex[selection] {
            tableView.scrollRowToVisible(row)
            if row > 0, case .header = entries[row - 1] {
                tableView.scrollRowToVisible(row - 1)
            }
        }
    }

    private func cancelVisibleTooltips() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? TabMentionItemCellNSView {
                cell.cancelTooltip()
            }
        }
    }

    private func refreshRowHighlights() {
        for row in 0..<entries.count {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? TabMentionItemCellNSView {
                cell.setVisualState(selected: cell.itemIndex == selection, hovered: cell.itemIndex == hoveredItemIndex)
            }
        }
    }

    override func layout() {
        super.layout()
        panelBox.frame = bounds
        let p = Self.padding
        let innerW = max(1, bounds.width - p * 2)
        let innerH = max(1, bounds.height - p * 2)
        let scrollFrame = NSRect(x: p, y: p, width: innerW, height: innerH)
        if scrollView.frame != scrollFrame { scrollView.frame = scrollFrame }
        if let col = tableView.tableColumns.first, abs(col.width - innerW) > 0.5 {
            col.width = innerW
        }
        if abs(tableView.frame.width - innerW) > 0.5 {
            tableView.setFrameSize(NSSize(width: innerW, height: tableView.frame.height))
        }
        if pendingScrollToSelection, innerH > 1 {
            scrollSelectionIntoView()
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch entries[row] {
        case .separator: return Self.separatorHeight
        case .header(let m): return m.kind == .window ? Self.appHeight : Self.labelHeight
        case .item: return Self.rowHeight
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch entries[row] {
        case .separator:
            if let reused = tableView.makeView(withIdentifier: Self.separatorID, owner: self) as? ComposerDroplistSeparatorNSView {
                reused.applyTheme()
                return reused
            }
            let rowW = tableView.bounds.width > 0 ? tableView.bounds.width : Self.panelWidth - Self.padding * 2
            return ComposerDroplistStyle.makeSeparatorRow(width: rowW, identifier: Self.separatorID)
        case .header(let item):
            let cell = (tableView.makeView(withIdentifier: Self.headerID, owner: self) as? TabMentionHeaderCellNSView)
                ?? {
                    let v = TabMentionHeaderCellNSView()
                    v.identifier = Self.headerID
                    return v
                }()
            cell.configure(item: item)
            return cell
        case .item(let index, let mention):
            let cell = (tableView.makeView(withIdentifier: Self.itemID, owner: self) as? TabMentionItemCellNSView)
                ?? {
                    let v = TabMentionItemCellNSView()
                    v.identifier = Self.itemID
                    return v
                }()
            cell.configure(
                itemIndex: index,
                mention: mention,
                selected: index == selection,
                hovered: index == hoveredItemIndex,
                onHover: { [weak self] inside in
                    guard let self else { return }
                    self.hoveredItemIndex = inside ? index : (self.hoveredItemIndex == index ? nil : self.hoveredItemIndex)
                    self.refreshRowHighlights()
                },
                onCommit: { [weak self] in self?.picker?.commit(index) }
            )
            return cell
        }
    }
}

@MainActor
private final class TabMentionHeaderCellNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isWindow = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(iconView)
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: TabMention) {
        isWindow = item.kind == .window
        if isWindow {
            iconView.isHidden = false
            iconView.image = item.icon ?? waiSymbolImage("macwindow", pointSize: 13, weight: .regular)
            label.font = .systemFont(ofSize: 12)
            label.stringValue = item.window?.app ?? ""
        } else {
            iconView.isHidden = true
            iconView.image = nil
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.stringValue = switch item.kind {
            case .file: "文件"
            case .terminal: "终端"
            case .space: "空间"
            case .web, .window: "网页"
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        if isWindow {
            iconView.frame = NSRect(x: 7, y: floor((bounds.height - 18) / 2), width: 18, height: 18)
            label.frame = NSRect(x: 7 + 18 + 8, y: floor((bounds.height - lh) / 2),
                                 width: max(1, bounds.width - 40), height: lh)
        } else {
            label.frame = NSRect(x: 8, y: floor((bounds.height - lh) / 2),
                                 width: max(1, bounds.width - 16), height: lh)
        }
    }
}

@MainActor
private final class TabMentionItemCellNSView: FlippedNSView {
    private(set) var itemIndex: Int = 0
    private var mention: TabMention?
    private let bar = FlippedNSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var onHover: ((Bool) -> Void)?
    private var onCommit: (() -> Void)?
    private var isPressed = false
    private var tracking: NSTrackingArea?
    private let tooltipToken = UUID()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        bar.wantsLayer = true
        addSubview(bar)

        iconView.wantsLayer = true
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.alignment = .right
        detailLabel.configureSingleLine(truncation: .byTruncatingHead)

        addSubview(titleLabel)
        addSubview(detailLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        DispatchQueue.main.async { WaiTooltip.shared.cancel(token: token) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func cancelTooltip() {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelTooltip()
        isPressed = false
        onHover = nil
        onCommit = nil
        iconView.layer?.cornerRadius = 0
        iconView.layer?.masksToBounds = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isPressed = false
        cancelTooltip()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isPressed = false
            cancelTooltip()
        }
    }

    func configure(itemIndex: Int, mention: TabMention, selected: Bool, hovered: Bool,
                   onHover: @escaping (Bool) -> Void, onCommit: @escaping () -> Void) {
        cancelTooltip()
        self.itemIndex = itemIndex
        self.mention = mention
        self.onHover = onHover
        self.onCommit = onCommit

        let isWindow = mention.kind == .window
        bar.isHidden = !isWindow
        iconView.isHidden = isWindow
        if !isWindow {
            iconView.imageScaling = mention.icon != nil ? .scaleProportionallyUpOrDown : .scaleNone
            let roundIcon = mention.kind == .space && mention.icon != nil
            iconView.layer?.cornerRadius = roundIcon ? 3.5 : 0
            iconView.layer?.cornerCurve = .continuous
            iconView.layer?.masksToBounds = roundIcon
        }

        titleLabel.stringValue = mention.title
        detailLabel.lineBreakMode = mention.kind == .space ? .byTruncatingTail : .byTruncatingHead
        detailLabel.stringValue = mention.detail
        setVisualState(selected: selected, hovered: hovered)
        needsLayout = true
    }

    func setVisualState(selected: Bool, hovered: Bool) {
        guard let mention else { return }
        let palette = ComposerDroplistStyle.currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if selected {
            layer?.backgroundColor = palette.selectedFill
            layer?.borderColor = palette.selectedBorder
            layer?.borderWidth = palette.selectedBorderWidth
        } else if hovered {
            layer?.backgroundColor = palette.hoverFill
            layer?.borderColor = nil
            layer?.borderWidth = 0
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderColor = nil
            layer?.borderWidth = 0
        }
        CATransaction.commit()

        titleLabel.textColor = selected ? .white : NSColor.white.withAlphaComponent(0.9)
        detailLabel.textColor = NSColor.white.withAlphaComponent(selected ? 0.78 : 0.45)

        if mention.kind == .window {
            bar.layer?.backgroundColor = selected ? palette.windowBarSelected : palette.windowBarNormal
        } else if let favicon = mention.icon {
            iconView.image = favicon
            iconView.contentTintColor = nil
        } else {
            let symbol = switch mention.kind {
            case .file: "folder"
            case .terminal: "apple.terminal"
            case .space: mention.space?.symbol ?? SpaceLibrary.defaultIcon
            case .web, .window: "globe"
            }
            let tint = switch mention.kind {
            case .file: RightPanelNSInk.code
            case .terminal, .space: RightPanelNSInk.text
            case .web, .window: RightPanelNSInk.web
            }
            iconView.image = waiSymbolImage(symbol, pointSize: 12, weight: .medium)
            iconView.contentTintColor = selected ? palette.selectedIconTint : tint
        }
    }

    override func layout() {
        super.layout()
        guard let mention else { return }
        let w = bounds.width
        let h = bounds.height
        var x: CGFloat = 8
        if mention.kind == .window {
            bar.frame = NSRect(x: x + 8, y: floor((h - 18) / 2), width: 1, height: 18)
            x += 16 + 8
        } else {
            let side: CGFloat = mention.icon != nil ? 14 : 16
            iconView.frame = NSRect(x: x + floor((16 - side) / 2), y: floor((h - side) / 2), width: side, height: side)
            x += 16 + 8
        }
        let avail = max(1, w - x - 8)
        let titleNat = ceil(titleLabel.fittedWidth)
        let detailNat = detailLabel.stringValue.isEmpty ? 0 : ceil(detailLabel.fittedWidth)
        let titleW: CGFloat
        let detailW: CGFloat
        if detailNat == 0 {
            titleW = min(titleNat, avail)
            detailW = 0
        } else if titleNat + 8 + detailNat <= avail {
            titleW = titleNat
            detailW = detailNat
        } else {
            titleW = min(titleNat, max(avail * 0.55, avail - detailNat - 8))
            detailW = max(0, avail - titleW - 8)
        }
        let th = titleLabel.fittedHeight
        let dh = detailLabel.fittedHeight
        titleLabel.frame = NSRect(x: x, y: floor((h - th) / 2), width: titleW, height: th)
        detailLabel.isHidden = detailW < 4
        detailLabel.frame = NSRect(x: w - 8 - detailW, y: floor((h - dh) / 2), width: detailW, height: dh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard let mention else { return }
        onHover?(true)
        let helpText: String = switch mention.kind {
        case .window: (mention.window?.app ?? "") + "「" + mention.title + "」"
        case .terminal: "\(mention.title)（\(mention.detail)）"
        case .space: mention.detail.isEmpty ? mention.title : "\(mention.title)（\(mention.detail)）"
        case .file: mention.url.path
        case .web: mention.url.isFileURL ? mention.url.path : mention.url.absoluteString
        }
        WaiTooltip.shared.schedule(token: tooltipToken, text: helpText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
        cancelTooltip()
    }

    // 截住 mouseDown 防止 NSTableView 追踪循环吞掉 mouseUp，且避免抢走输入框焦点。
    override func mouseDown(with event: NSEvent) {
        cancelTooltip()
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        cancelTooltip()
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldCommit = isPressed && inside
        isPressed = false
        if shouldCommit { onCommit?() }
    }
}
