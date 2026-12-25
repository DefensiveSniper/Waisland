import AppKit
import CEFBridge
import Combine

/// 一个网页标签的浏览器状态,内核是 Chromium(CEF,见 BrowserRuntime)。
/// 登录态存在 ~/.wai/browser,各标签共用、跨启动保留,不与用户自己的浏览器共享。
@MainActor
final class BrowserSession: NSObject, ObservableObject {
    @Published var address = ""
    @Published private(set) var currentURL: URL?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var notice: String?
    /// 地址栏聚焦时不拿当前页覆盖用户正在输入的文字。
    var isEditingAddress = false
    var onNavigate: ((URL, String?) -> Void)?
    var onPopup: ((URL?, Bool) -> WAICEFBrowser?)?
    var onSelfClose: (() -> Void)?
    var openLinkInNewTab: ((URL) -> Void)?
    /// ⌘单击等:链接开到新标签(第二个参数=放后台)。
    var onOpenInNewTab: ((URL, Bool) -> Void)?
    /// 站点图标变了(换到别的网站时先清掉,新图标下载完再给，并附原始 PNG 避免存盘时重编码)。
    var onFavicon: ((NSImage?, Data?) -> Void)?
    private var faviconPNG: Data?
    private var favicon: NSImage? {
        didSet { if favicon !== oldValue { onFavicon?(favicon, faviconPNG) } }
    }
    /// 进程内 DevTools 通道:WAI 的浏览器工具经它读页面、点、填(见 BrowserDriver)。
    let cdp = CDPChannel()
    let control = BrowserControl()
    var onDownloaded: ((String, UUID?) -> Void)?
    var openInFileManager: ((URL) -> Void)?
    var downloadViewer: (() -> UUID?)?
    private var downloadOwners: [UInt32: UUID] = [:]
    var onUserActivity: ((Bool) -> Void)?
    private(set) var title: String?
    /// 右侧面板里这个标签的 id;WAI 的标签号(t1…)按它编,网页「回复」的来源行要用
    var tabID: RightPanelTab.ID?
    /// 网页上选中文字或点选元素后的「回复」
    lazy var reply = PageReply(cdp: cdp)
    /// 右键「回复」发往哪个界面
    weak var replySurface: SurfaceState?
    let isPopup: Bool
    var agentInput = false

    /// 浏览器本体;第一次显示或 WAI 要用时才建(那时才起内核)。建好后视图要挂进面板,所以要发布。
    @Published private(set) var browser: WAICEFBrowser?
    private var initialURL: URL?
    private var requestedURL: URL?
    private var reported: (url: URL, title: String?)?
    private var tornDown = false

    init(url: URL?) {
        isPopup = false
        initialURL = url
        super.init()
        cdp.sendRaw = { [weak self] json in self?.browser?.sendDevTools(json) ?? false }
    }

    init?(popupTargetURL url: URL?) {
        guard BrowserRuntime.ensureStarted() else { return nil }
        isPopup = true
        super.init()
        cdp.sendRaw = { [weak self] json in self?.browser?.sendDevTools(json) ?? false }
        guard let popup = WAICEFBrowser(popupDelegate: self) else { return nil }
        browser = popup
        isLoading = true
        if let url, url != RightPanelTab.blankPage {
            cdp.page.requested(url.absoluteString)
            requestedURL = url
            address = BrowserAddress.displayString(for: url)
        }
    }

    /// 首次显示时才开始加载;放在视图更新之外,导航回调改标签时不撞上 SwiftUI 的重绘。
    func startIfNeeded() {
        guard browser == nil, !tornDown else { return }
        guard BrowserRuntime.ensureStarted() else {
            notice = BrowserRuntime.startError
            return
        }
        browser = WAICEFBrowser(url: "about:blank", delegate: self)
        if let url = initialURL {
            initialURL = nil
            load(url)
        }
    }

    /// 页面已显示或正在加载的地址;本地文件据此显示只读提示。
    var displayedURL: URL? { currentURL ?? requestedURL ?? initialURL }

    func load(_ url: URL) {
        notice = nil
        requestedURL = url
        address = BrowserAddress.displayString(for: url)
        if url.isFileURL {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                notice = "找不到这个文件"
                return
            }
            guard !isDirectory.boolValue else {
                notice = "这是文件夹，请输入其中的某个文件"
                return
            }
        }
        if url != RightPanelTab.blankPage { cdp.page.requested(url.absoluteString) }
        // 先建立事件订阅，再让 CEF 发出首次请求。
        guard let browser, cdp.page.subscribed || cdp.page.startupError != nil else {
            initialURL = url
            return
        }
        initialURL = nil
        browser.loadURL(url.absoluteString)
    }

    func submitAddress() {
        userInput()
        guard let url = BrowserAddress.addressBarURL(address) else {
            notice = "请输入搜索词、有效网址或本地路径"
            return
        }
        load(url)
    }

    func startDownload(_ url: URL) { browser?.startDownload(url.absoluteString) }

    func revealDownload(_ path: String, inFinder: Bool = false) {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            notice = "找不到下载的文件，可能已移动或删除"
            return
        }
        let url = URL(fileURLWithPath: path)
        if inFinder {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            openInFileManager?(url)
        }
    }

    func goBack() {
        guard canGoBack else { return }
        notice = nil
        cdp.page.requested()
        browser?.goBack()
    }

    func goForward() {
        guard canGoForward else { return }
        notice = nil
        cdp.page.requested()
        browser?.goForward()
    }

    func reload() {
        guard currentURL != nil else {
            if let requestedURL { load(requestedURL) }
            else { notice = "当前标签没有可重新加载的网址" }
            return
        }
        notice = nil
        cdp.page.requested(currentURL?.absoluteString)
        browser?.reload()
    }

    func reloadOrStop() {
        userInput()
        if isLoading {
            browser?.stopLoad()
        } else {
            reload()
        }
    }

    func openInDefaultBrowser() {
        guard let url = displayedURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// 面板上不再显示这个标签(切走、收起):视图挪回停放窗口,浏览器留着。
    func park() { browser?.park() }

    /// 标签关闭:关掉浏览器,网页不在后台继续跑。
    func tearDown() {
        tornDown = true
        cdp.failAll("这个标签已经关了")
        browser?.close()
        browser = nil
    }

    /// 退出期由内核统一关页，屏蔽自关回调以免误删标签并拉起下一个标签。
    func prepareForTermination() {
        tornDown = true
        onSelfClose = nil
        cdp.failAll("应用正在退出")
    }

    private func didNavigate(to url: URL) {
        if currentURL != url {
            if currentURL?.host != url.host {
                faviconPNG = nil
                favicon = nil
            }
            if currentURL.map(Self.withoutFragment) != Self.withoutFragment(url) { reply.pageChanged() }
            currentURL = url
            if !isEditingAddress { address = BrowserAddress.displayString(for: url) }
        }
        reportIfChanged()
    }

    /// 页内锚点跳转不算换页
    private static func withoutFragment(_ url: URL) -> String {
        url.absoluteString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url.absoluteString
    }

    private func reportIfChanged() {
        guard let url = currentURL ?? (isPopup && title != nil ? (requestedURL ?? RightPanelTab.blankPage) : nil) else {
            return
        }
        if reported?.url != url || reported?.title != title {
            reported = (url, title)
            BrowserHistory.shared.record(url, title: title)
            onNavigate?(url, title)
        }
    }
}

extension BrowserSession: WAICEFBrowserDelegate {
    nonisolated func cefBrowserDidCreate(_ browser: WAICEFBrowser) {
        MainActor.assumeIsolated {
            cdp.page.didAttach()
            browser.hostView.onUserInput = { [weak self] in self?.userInput() ?? false }
            startFeedback(browser)
        }
    }

    func retryFeedbackIfNeeded() {
        guard let browser, cdp.page.startupError != nil, !tornDown else { return }
        cdp.page.retryStartup()
        startFeedback(browser)
    }

    private func startFeedback(_ browser: WAICEFBrowser) {
        Task { @MainActor in
            do {
                try await cdp.startPage()
                cdp.page.didSubscribe()
            } catch {
                cdp.page.startupFailed(error.localizedDescription)
            }
            guard !tornDown else { return }
            // 自动化订阅失败须唤醒工具，用户仍能通过地址栏浏览网页。
            if let url = initialURL {
                initialURL = nil
                browser.loadURL(url.absoluteString)
            }
            if cdp.page.subscribed { await reply.watcher?.install() }
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, addressChanged url: String) {
        MainActor.assumeIsolated {
            guard let parsed = URL(string: url), parsed != RightPanelTab.blankPage else { return }
            didNavigate(to: parsed)
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, titleChanged title: String) {
        MainActor.assumeIsolated {
            // 没有 <title> 时 Chromium 拿网址当标题,标签上退回主机名更好认
            self.title = (title == currentURL?.absoluteString || title == "about:blank") ? nil : title
            reportIfChanged()
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, faviconChanged png: Data) {
        MainActor.assumeIsolated {
            guard let image = NSImage(data: png) else { return }
            image.size = NSSize(width: 16, height: 16)   // 2 倍像素按 16pt 显示
            faviconPNG = png
            favicon = image
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, loadingChanged isLoading: Bool,
                                canGoBack: Bool, canGoForward: Bool) {
        MainActor.assumeIsolated {
            self.isLoading = isLoading
            self.canGoBack = canGoBack
            self.canGoForward = canGoForward
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, loadFailed url: String, code: Int32, text: String) {
        MainActor.assumeIsolated {
            let error = BrowserSession.describeLoadError(code: Int(code), text: text)
            if cdp.page.failed(url: url, message: error) || cdp.page.startupError != nil { notice = error }
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, devToolsMessage json: Data) {
        MainActor.assumeIsolated {
            let previous = cdp.page.loadError
            cdp.handle(json)
            if let error = cdp.page.loadError, previous != error { notice = error }
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, downloadUpdated download: WAICEFDownload) {
        MainActor.assumeIsolated {
            let id = download.identifier
            let first = !BrowserDownloads.shared.items.contains { $0.identifier == id }
            if first, !agentInput { downloadOwners[id] = downloadViewer?() }
            BrowserDownloads.shared.update(download)
            if download.isComplete || download.isCanceled {
                let owner = downloadOwners.removeValue(forKey: id)
                if download.isComplete, !download.path.isEmpty { onDownloaded?(download.path, owner) }
            }
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, contextMenu menu: WAICEFContextMenu) {
        MainActor.assumeIsolated { showContextMenu(menu) }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, createPopupWithURL targetURL: String,
                                inBackground: Bool) -> WAICEFBrowser? {
        MainActor.assumeIsolated {
            let parsed = targetURL.isEmpty ? nil : URL(string: targetURL)
            return onPopup?(parsed, inBackground)
        }
    }

    nonisolated func cefBrowser(_ browser: WAICEFBrowser, openURLInNewTab url: String, inBackground: Bool) {
        MainActor.assumeIsolated {
            guard let parsed = URL(string: url) else { return }
            onOpenInNewTab?(parsed, inBackground)
        }
    }

    nonisolated func cefBrowserDidClose(_ browser: WAICEFBrowser) {
        MainActor.assumeIsolated {
            cdp.failAll("浏览器已经关了")
            self.browser = nil
            guard !tornDown else { return }
            tornDown = true
            onSelfClose?()
        }
    }

    /// Chromium 的网络错误码(net_error_list.h)里常见的几个说成中文,其余带上原文。
    static func describeLoadError(code: Int, text: String) -> String {
        switch code {
        case -105: return "找不到这个网站"
        case -106: return "没有联网"
        case -102: return "网站拒绝了连接"
        case -118, -7: return "连接超时"
        case -299 ... -200: return "无法安全地连接这个网站"
        default: return "打不开这个网页（\(text)）"
        }
    }
}

/// 纯 AppKit 内置浏览器面板：工具条（后退/前进/刷新/地址栏/默认浏览器/点选元素）+ 直挂 CEF + 回复浮层 + 底栏。
@MainActor
final class BrowserPaneNSView: FlippedNSView, RightPanelTabContentLifecycle, NSTextFieldDelegate {
    let session: BrowserSession
    weak var surface: SurfaceState?

    private let toolbar = FlippedNSView()
    private let backBtn: WaiIconButton
    private let forwardBtn: WaiIconButton
    private let reloadBtn: WaiIconButton
    private let addressContainer = BrowserAddressBoxView()
    private let addressField = BrowserAddressField()
    private let addressIcon = NSImageView()
    private let suggestions = BrowserSuggestionPanel(frame: .zero)
    private var outsideClick: Any?
    private let externalBtn: WaiIconButton
    private let pickBtn: WaiIconButton
    private let historyBtn: WaiIconButton
    private let downloadsBtn: WaiIconButton
    private let toolbarDivider = WaiHairlineView(color: RightPanelNSInk.softHairline)

    private let stageContainer = FlippedNSView()
    private let cefHostContainer = FlippedNSView()
    private lazy var controlOverlay = BrowserControlOverlay(session: session)
    private var replyOverlay: PageReplyOverlayNSView?
    private let blankPlaceholder = BrowserBlankPlaceholderNSView()

    private let footerView = BrowserFooterNSView()
    private var cancellables: Set<AnyCancellable> = []

    init(session: BrowserSession, surface: SurfaceState?) {
        self.session = session
        self.surface = surface
        let side = RightPanelNSView.controlHeight
        backBtn = WaiIconButton(symbol: "chevron.left", help: "后退", pointSize: 15, side: side)
        forwardBtn = WaiIconButton(symbol: "chevron.right", help: "前进", pointSize: 15, side: side)
        reloadBtn = WaiIconButton(symbol: "arrow.clockwise", help: "刷新", pointSize: 15, side: side)
        externalBtn = WaiIconButton(symbol: "arrow.up.right.square", help: "在默认浏览器中打开", pointSize: 15.5, side: side)
        pickBtn = WaiIconButton(symbol: "cursorarrow.rays", help: "点击选取元素或拖动框选区域", pointSize: 16, side: side)
        historyBtn = WaiIconButton(symbol: "clock.arrow.circlepath", help: "历史记录", pointSize: 15, side: side)
        downloadsBtn = WaiIconButton(symbol: "arrow.down.circle", help: "下载", pointSize: 15, side: side)
        super.init(frame: .zero)

        backBtn.action = { [weak session] in
            session?.userInput()
            session?.goBack()
        }
        forwardBtn.action = { [weak session] in
            session?.userInput()
            session?.goForward()
        }
        reloadBtn.action = { [weak session] in session?.reloadOrStop() }
        externalBtn.action = { [weak session] in session?.openInDefaultBrowser() }
        pickBtn.action = { [weak session] in session?.userInput(); session?.reply.togglePicking() }
        pickBtn.isHidden = (surface == nil)
        historyBtn.action = { [weak self] in self?.presentHistoryMenu() }
        downloadsBtn.action = { [weak self] in self?.presentDownloadsMenu() }

        clipsToBounds = true
        addressContainer.wantsLayer = true
        addressContainer.clipsToBounds = true
        addressContainer.layer?.cornerRadius = side / 2
        addressContainer.targetField = addressField
        addressIcon.imageScaling = .scaleProportionallyDown
        addressIcon.contentTintColor = RightPanelNSInk.icon
        addressContainer.addSubview(addressIcon)

        addressField.isEditable = true
        addressField.isSelectable = true
        addressField.isBordered = false
        addressField.drawsBackground = false
        addressField.focusRingType = .none
        addressField.usesSingleLineMode = true
        addressField.maximumNumberOfLines = 1
        addressField.lineBreakMode = .byClipping
        addressField.cell?.isScrollable = true
        addressField.cell?.wraps = false
        addressField.font = .systemFont(ofSize: 13)
        addressField.textColor = RightPanelNSInk.text
        addressField.placeholderString = "Google 搜索或输入网址"
        addressField.setAccessibilityLabel("Google 搜索、网址或本地路径")
        addressField.delegate = self
        addressField.onFocus = { [weak self] in
            self?.session.isEditingAddress = true
            self?.syncAddress()
        }
        suggestions.onLayoutChanged = { [weak self] in self?.needsLayout = true }
        suggestions.onChoose = { [weak self] url in
            guard let self else { return }
            session.userInput()
            session.load(url)
            finishAddressSubmission()
        }
        addressContainer.addSubview(addressField)

        toolbar.addSubview(backBtn)
        toolbar.addSubview(forwardBtn)
        toolbar.addSubview(reloadBtn)
        toolbar.addSubview(addressContainer)
        toolbar.addSubview(externalBtn)
        toolbar.addSubview(pickBtn)
        toolbar.addSubview(historyBtn)
        toolbar.addSubview(downloadsBtn)

        stageContainer.clipsToBounds = true
        cefHostContainer.clipsToBounds = true
        stageContainer.addSubview(cefHostContainer)
        if let surface {
            let overlay = PageReplyOverlayNSView(reply: session.reply,
                                                 source: { [weak session] in session?.replySource ?? "" },
                                                 surface: surface)
            overlay.picker?.webHost = cefHostContainer
            stageContainer.addSubview(overlay)
            replyOverlay = overlay
        }
        stageContainer.addSubview(blankPlaceholder)
        stageContainer.addSubview(controlOverlay)

        addSubview(toolbar)
        addSubview(toolbarDivider)
        addSubview(stageContainer)
        addSubview(footerView)
        addSubview(suggestions)

        session.replySurface = surface
        session.startIfNeeded()
        if !session.isPopup, session.displayedURL == nil {
            addressField.wantsFocus = true
        }

        bindSession()
        syncAddress()
        syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func panelTabWillHide() {
        dismissSuggestions()
        session.reply.viewHidden()
        replyOverlay?.pauseForHide()
        if session.browser?.hostView.superview === cefHostContainer {
            session.park()
        }
    }

    func panelTabWillShow() {
        session.replySurface = surface
        session.startIfNeeded()
        attachCEFHost()
        replyOverlay?.resumeAfterShow()
        syncAll()
    }

    func panelTabWillUnmount() {
        cancellables.removeAll()
        panelTabWillHide()
    }

    deinit {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        let host = cefHostContainer
        let ses = session
        Task { @MainActor in
            if ses.browser?.hostView.superview === host {
                ses.park()
            }
        }
    }

    private func bindSession() {
        session.$address.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.syncAddress()
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .sink { [weak self] note in
                guard let self, note.object as? NSWindow === self.window else { return }
                self.dismissSuggestions()
            }.store(in: &cancellables)

        session.$currentURL.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncAll() }.store(in: &cancellables)
        session.$canGoBack.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncToolbar() }.store(in: &cancellables)
        session.$canGoForward.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncToolbar() }.store(in: &cancellables)
        session.$isLoading.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncAll() }.store(in: &cancellables)
        session.$notice.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncFooter() }.store(in: &cancellables)
        session.$browser.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.attachCEFHost() }.store(in: &cancellables)
        session.reply.$picking.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncToolbar() }.store(in: &cancellables)
    }

    private func syncAll() {
        attachCEFHost()
        syncToolbar()
        blankPlaceholder.isHidden = !(!session.isPopup && session.currentURL == nil && !session.isLoading)
        syncFooter()
    }

    private func attachCEFHost() {
        guard let host = session.browser?.hostView else { return }
        if host.superview !== cefHostContainer {
            host.removeFromSuperview()
            host.frame = cefHostContainer.bounds
            host.autoresizingMask = [.width, .height]
            cefHostContainer.addSubview(host)
        }
    }

    private func syncToolbar() {
        backBtn.isEnabled = session.canGoBack
        forwardBtn.isEnabled = session.canGoForward
        reloadBtn.symbol = session.isLoading ? "xmark" : "arrow.clockwise"
        reloadBtn.pointSize = session.isLoading ? 14 : 15
        reloadBtn.helpText = session.isLoading ? "停止" : "刷新"
        reloadBtn.isEnabled = session.displayedURL != nil
        externalBtn.isEnabled = session.displayedURL != nil
        pickBtn.isEnabled = session.currentURL != nil || session.isPopup
        pickBtn.isActive = session.reply.picking
        pickBtn.helpText = session.reply.picking ? "退出选取" : "点击选取元素或拖动框选区域"
    }

    private func syncFooter() {
        if let notice = session.notice {
            footerView.isHidden = false
            footerView.configure(symbol: "exclamationmark.triangle", tint: WaiNSInk.waiting, text: notice)
        } else if session.displayedURL?.isFileURL == true {
            footerView.isHidden = false
            footerView.configure(symbol: "lock", tint: RightPanelNSInk.tertiaryText, text: "本地文件只读")
        } else {
            footerView.isHidden = true
        }
        needsLayout = true
    }

    private func presentHistoryMenu() {
        BrowserToolbarMenus.present(BrowserToolbarMenus.historyItems(session: session), from: historyBtn)
    }

    private func presentDownloadsMenu() {
        BrowserToolbarMenus.presentDownloads(session: session, from: downloadsBtn)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let tbH = RightPanelNSView.toolbarHeight
        let side = RightPanelNSView.controlHeight
        let gap = RightPanelNSView.buttonSpacing
        let cy = floor((tbH - side) / 2)

        toolbar.frame = NSRect(x: 0, y: 0, width: w, height: tbH)
        var x = RightPanelNSView.leadingInset
        backBtn.frame = NSRect(x: x, y: cy, width: side, height: side); x += side + gap
        forwardBtn.frame = NSRect(x: x, y: cy, width: side, height: side); x += side + gap
        reloadBtn.frame = NSRect(x: x, y: cy, width: side, height: side); x += side + gap

        var rightX = w - RightPanelNSView.trailingInset
        for button in [downloadsBtn, historyBtn] {
            button.frame = NSRect(x: rightX - side, y: cy, width: side, height: side)
            rightX -= side + gap
        }
        if !pickBtn.isHidden {
            pickBtn.frame = NSRect(x: rightX - side, y: cy, width: side, height: side)
            rightX -= side + gap
        }
        externalBtn.frame = NSRect(x: rightX - side, y: cy, width: side, height: side)
        rightX -= side + gap

        let addrW = max(40, rightX - x)
        addressContainer.frame = NSRect(x: x, y: cy, width: addrW, height: side)
        let fieldH = min(side, addressField.fittedHeight)
        addressIcon.isHidden = addrW < 90
        addressIcon.frame = NSRect(x: 10, y: floor((side - 15) / 2), width: 15, height: 15)
        let inset: CGFloat = addressIcon.isHidden ? 10 : 32
        addressField.frame = NSRect(x: inset, y: floor((side - fieldH) / 2), width: max(0, addrW - inset - 11), height: fieldH)
        suggestions.place(below: addressContainer.frame, in: bounds)

        toolbarDivider.frame = NSRect(x: 0, y: tbH, width: w, height: 1)

        let footerH: CGFloat = footerView.isHidden ? 0 : BrowserFooterNSView.height
        let stageY = tbH + 1
        let stageH = max(0, h - stageY - footerH)
        stageContainer.frame = NSRect(x: 0, y: stageY, width: w, height: stageH)
        cefHostContainer.frame = stageContainer.bounds
        if let host = session.browser?.hostView, host.superview === cefHostContainer {
            host.frame = cefHostContainer.bounds
        }
        replyOverlay?.frame = stageContainer.bounds
        blankPlaceholder.frame = stageContainer.bounds
        controlOverlay.frame = stageContainer.bounds

        if !footerView.isHidden {
            footerView.frame = NSRect(x: 0, y: h - footerH, width: w, height: footerH)
        }
    }

    // MARK: 地址栏

    private func syncAddress() {
        let editing = session.isEditingAddress
        let url = session.displayedURL
        let symbol = editing || url == nil ? "magnifyingglass" : (url?.isFileURL == true ? "doc" : "globe")
        addressIcon.image = waiSymbolImage(symbol, pointSize: 13, weight: .medium)
        addressContainer.layer?.backgroundColor = (editing ? DeskNSInk.sidebar : RightPanelNSInk.fieldFill).cgColor
        addressContainer.layer?.borderWidth = editing ? 1.5 : 0
        addressContainer.layer?.borderColor = WaiNSInk.running.cgColor
        guard (addressField.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        var text = session.address
        if !editing, let url, url.absoluteString == text, text.hasPrefix("https://"), url.user == nil {
            text.removeFirst("https://".count)
            if url.path == "/", url.query == nil, url.fragment == nil, text.hasSuffix("/") { text.removeLast() }
        }
        if addressField.stringValue != text { addressField.stringValue = text }
    }

    private func dismissSuggestions() {
        suggestions.dismiss()
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
    }

    func controlTextDidChange(_ obj: Notification) {
        session.address = addressField.stringValue
        guard let editor = addressField.currentEditor() as? NSTextView, !editor.hasMarkedText(),
              !session.address.isEmpty else { dismissSuggestions(); return }
        suggestions.update(session.address, history: BrowserHistory.shared.entries)
        // 工具栏按钮不一定改变第一响应者，点击地址栏与候选框以外的位置也要撤销请求。
        guard outsideClick == nil else { return }
        outsideClick = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            let point = convert(event.locationInWindow, from: nil)
            if event.window !== window || (!addressContainer.frame.contains(point) &&
                (suggestions.isHidden || !suggestions.frame.contains(point))) {
                dismissSuggestions()
            }
            return event
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        dismissSuggestions()
        session.isEditingAddress = false
        syncAddress()
    }

    private func finishAddressSubmission() {
        dismissSuggestions()
        if session.notice == nil {
            session.isEditingAddress = false
            addressField.window?.makeFirstResponder(nil)
        }
        syncAddress()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        if suggestions.handle(selector) {
            if selector == #selector(NSResponder.cancelOperation(_:)) { dismissSuggestions() }
            return true
        }
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        session.submitAddress()
        finishAddressSubmission()
        return true
    }
}

private final class BrowserAddressBoxView: FlippedNSView {
    weak var targetField: NSTextField?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func mouseDown(with event: NSEvent) {
        guard let targetField, let window else { return }
        if targetField.currentEditor() == nil {
            window.makeFirstResponder(targetField)
        }
    }
}

private final class BrowserAddressField: NSTextField {
    var wantsFocus = false
    var onFocus: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsFocus, let window {
            wantsFocus = false
            window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }
}

private final class BrowserBlankPlaceholderNSView: FlippedNSView {
    private let watermarkView = ThemeSlotNSView(slotID: .rightPanelEmptyAndTabs)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "在上方用 Google 搜索，或打开网址和本地文件")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        addSubview(watermarkView)

        icon.image = waiSymbolImage("globe", pointSize: 22, weight: .light)
        icon.contentTintColor = RightPanelNSInk.web.withAlphaComponent(0.8)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.font = .systemFont(ofSize: 12)
        label.textColor = RightPanelNSInk.tertiaryText
        label.alignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        watermarkView.frame = bounds
        let lh = ceil(label.intrinsicContentSize.height)
        let totalH = 26 + 8 + lh
        let y = floor((bounds.height - totalH) / 2)
        icon.frame = NSRect(x: floor((bounds.width - 32) / 2), y: y, width: 32, height: 26)
        label.frame = NSRect(x: 16, y: y + 26 + 8, width: max(0, bounds.width - 32), height: lh)
    }
}

private final class BrowserFooterNSView: FlippedNSView {
    static let height: CGFloat = 29

    private let topLine = WaiHairlineView(color: RightPanelNSInk.softHairline)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.font = .systemFont(ofSize: 11)
        label.textColor = RightPanelNSInk.tertiaryText
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)
        addSubview(topLine)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(symbol: String, tint: NSColor, text: String) {
        icon.image = waiSymbolImage(symbol, pointSize: 10, weight: .semibold)
        icon.contentTintColor = tint
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        topLine.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        let rowY: CGFloat = 1
        let rowH = bounds.height - 1
        icon.frame = NSRect(x: 14, y: rowY + floor((rowH - 14) / 2), width: 14, height: 14)
        let lh = ceil(label.intrinsicContentSize.height)
        let lx: CGFloat = 14 + 14 + 6
        label.frame = NSRect(x: lx, y: rowY + floor((rowH - lh) / 2), width: max(0, bounds.width - lx - 14), height: lh)
    }
}
