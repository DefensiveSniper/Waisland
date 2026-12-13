import AppKit
import Combine
import QuartzCore

/// 科研工作区主区顶栏三个标签页。
enum ResearchWorkspaceTab: Equatable {
    case overview
    case board
    case members
}

/// 纯 AppKit 科研工作会话主视图：顶栏左三标签、画布与阶段卡、协作流、成员表及底部输入区。
@MainActor
final class ResearchWorkspaceNSView: FlippedNSView {
    let surface: SurfaceState
    let chat: ChatSession
    let rightPanel: RightPanelModel
    let store: ResearchRunStore
    let openInIsland: (ChatSession) -> Void

    private(set) var activeTab: ResearchWorkspaceTab = .overview

    // 顶栏（高度 52pt，与会话页和右侧面板底线像素对齐）
    private let headerView = FlippedNSView()
    private let dragArea = WindowDragNSView()
    private let overviewTab = ResearchHeaderTabNSView(title: "Overview")
    private let boardTab = ResearchHeaderTabNSView(title: "Board", count: 0)
    private let membersTab = ResearchHeaderTabNSView(title: "Members", count: 0)
    private let runTitleLabel = NSTextField(labelWithString: "")
    private let elapsedLabel = NSTextField(labelWithString: "0m")
    private let detailToggleButton: WaiOutlineButton
    private let headerHairline = WaiHairlineView(color: DeskNSInk.hairline)
    private let headerHairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)

    // 中部滚动区
    private let scrollView = NSScrollView()
    private let docView = FlippedNSView()
    private let loadingSkeleton = WaiSkeletonParagraphView(lines: 9, title: true, inset: 20)
    private let canvasView = ResearchLiveCanvasNSView()
    private let stageCardsView = ResearchStageCardsNSView()
    private let boardFeedView = ResearchBoardFeedNSView()
    private let membersTableView = ResearchMembersTableNSView()

    // 底部待确认交互卡（复用原生审批/问答/凭证卡）与轻量插话输入条
    private var pendingCardView: (NSView & SessionPendingCardView)?
    private var pendingCardKey: String?
    private let steeringBar = ResearchSteeringBarNSView()
    private let dropOverlay = ResearchPDFDropOverlayNSView()
    private let toastBanner = ResearchToastBannerNSView()

    // 壳层动画参数（由 DesktopWindowContentView 直推）
    private var shellSidebarProgress: CGFloat = 0
    private var shellSidebarSettled = false
    private var shellSidebarFullScreen = false
    private var shellRightTrailingBleed: CGFloat = 0

    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var elapsedTimer: Timer?
    private nonisolated(unsafe) var toastTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var refreshScheduled = false
    private var lastDocWidth: CGFloat = 0

    init(surface: SurfaceState, chat: ChatSession, rightPanel: RightPanelModel,
         openInIsland: @escaping (ChatSession) -> Void) {
        self.surface = surface
        self.chat = chat
        self.rightPanel = rightPanel
        self.openInIsland = openInIsland
        let runID = chat.researchRunID ?? "research"
        self.store = chat.researchStore ?? surface.center.researchStore(for: runID)
        self.detailToggleButton = WaiOutlineButton(title: rightPanel.isCollapsed ? "查看详情" : "收起详情", height: 30)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false
        layer?.backgroundColor = DeskNSInk.window.cgColor

        setupHeader()
        setupBody()
        setupBottom()
        registerForDraggedTypes([.fileURL])

        observe()
        applyTheme()
        syncAll()
        startElapsedTimerIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        elapsedTimer?.invalidate()
        toastTimer?.invalidate()
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func tearDown() {
        cancellables.removeAll()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
            themeObserver = nil
        }
    }

    func selectTab(_ tab: ResearchWorkspaceTab) {
        guard activeTab != tab else { return }
        activeTab = tab
        syncTabVisibility()
        relayoutDocument()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func applyShellMotion(_ motion: DesktopShellMotionState) {
        let changed = shellSidebarProgress != motion.sidebar.progress
            || shellSidebarSettled != motion.sidebar.settled
            || shellSidebarFullScreen != motion.sidebar.fullScreen
            || shellRightTrailingBleed != motion.rightPanel.trailingBleed
        guard changed else { return }
        shellSidebarProgress = motion.sidebar.progress
        shellSidebarSettled = motion.sidebar.settled
        shellSidebarFullScreen = motion.sidebar.fullScreen
        shellRightTrailingBleed = motion.rightPanel.trailingBleed
        needsLayout = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "i",
           rightPanel.isCollapsed {
            rightPanel.isCollapsed = false
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - 视图搭建

    private func setupHeader() {
        headerView.wantsLayer = true
        headerView.clipsToBounds = true
        headerView.layer?.backgroundColor = DeskNSInk.window.cgColor

        overviewTab.onSelect = { [weak self] in self?.selectTab(.overview) }
        boardTab.onSelect = { [weak self] in self?.selectTab(.board) }
        membersTab.onSelect = { [weak self] in self?.selectTab(.members) }

        runTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        runTitleLabel.textColor = ResearchInk.textSecondary
        runTitleLabel.alignment = .right
        runTitleLabel.configureSingleLine(truncation: .byTruncatingTail)

        elapsedLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        elapsedLabel.textColor = ResearchInk.textMuted
        elapsedLabel.alignment = .right
        elapsedLabel.configureSingleLine()

        detailToggleButton.action = { [weak self] in
            self?.toggleRightDetailPanel()
        }

        headerView.addSubview(dragArea)
        headerView.addSubview(overviewTab)
        headerView.addSubview(boardTab)
        headerView.addSubview(membersTab)
        headerView.addSubview(runTitleLabel)
        headerView.addSubview(elapsedLabel)
        headerView.addSubview(detailToggleButton)

        addSubview(headerView)
        addSubview(headerHairline)
        addSubview(headerHairlineTheme)
    }

    private func setupBody() {
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = docView

        canvasView.onSelectMember = { [weak self] id in self?.openMemberDetail(id) }
        stageCardsView.onOpenArtifact = { [weak self] ref in self?.openArtifact(ref) }
        stageCardsView.onLayoutInvalidated = { [weak self] in self?.relayoutDocument() }
        boardFeedView.onSelectMember = { [weak self] id in self?.openMemberDetail(id) }
        boardFeedView.onOpenArtifact = { [weak self] ref in self?.openArtifact(ref) }
        membersTableView.onSelectMember = { [weak self] id in self?.openMemberDetail(id) }

        docView.addSubview(loadingSkeleton)
        docView.addSubview(canvasView)
        docView.addSubview(stageCardsView)
        docView.addSubview(boardFeedView)
        docView.addSubview(membersTableView)

        addSubview(scrollView)
    }

    private func handleSteeringSend(_ text: String) {
        let shouldRevealBoard = activeTab == .overview && store.board.activeWorkers.isEmpty
        surface.submitResearchMessage(text, on: chat)
        if shouldRevealBoard {
            selectTab(.board)
        }
    }

    private func setupBottom() {
        steeringBar.onSend = { [weak self] text in
            self?.handleSteeringSend(text)
        }
        addSubview(steeringBar)

        dropOverlay.isHidden = true
        addSubview(dropOverlay)

        toastBanner.isHidden = true
        addSubview(toastBanner)
    }

    // MARK: - 订阅与同步

    private func observe() {
        store.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        chat.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        chat.$isBusy
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        chat.$isDormant
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        chat.$backgroundCommands
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        rightPanel.$selectedID
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        rightPanel.$isCollapsed
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        rightPanel.$tabs
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: ThemeStore.shared, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
    }

    private func applyTheme() {
        headerHairlineTheme.applyTheme()
        headerHairline.isHidden = !headerHairlineTheme.isHidden
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.syncAll()
        }
    }

    private func startElapsedTimerIfNeeded() {
        elapsedTimer?.invalidate()
        guard store.board.status == .running, !chat.isDormant, chat.isBusy else {
            elapsedTimer = nil
            return
        }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsedLabel.stringValue = self.store.elapsedText()
                self.needsLayout = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private var activeRightMemberID: String? {
        guard !rightPanel.isCollapsed,
              let tab = rightPanel.selectedTab,
              case .researchMember(let rid, let mid) = tab.kind,
              rid == store.runID else { return nil }
        return mid
    }

    private var hasLiveBackgroundExec: Bool {
        !chat.backgroundCommands.isEmpty || chat.subagents.contains { $0.state.isActive }
    }

    private func liveMembers() -> [ResearchMemberDetail] {
        store.members(isBusy: chat.isBusy, isDormant: chat.isDormant, hasBackgroundExec: hasLiveBackgroundExec)
    }

    private func syncAll() {
        let isBusy = chat.isBusy
        let isDormant = chat.isDormant
        let hasBgExec = hasLiveBackgroundExec
        let members = store.members(isBusy: isBusy, isDormant: isDormant, hasBackgroundExec: hasBgExec)
        let events = store.events
        let selectedMember = activeRightMemberID

        overviewTab.configure(selected: activeTab == .overview)
        boardTab.configure(selected: activeTab == .board, count: events.count)
        membersTab.configure(selected: activeTab == .members, count: members.count)

        let hasDirection = !store.board.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let title = hasDirection ? store.board.direction : chat.displayTitle
        if runTitleLabel.stringValue != title { runTitleLabel.stringValue = title }
        steeringBar.setPlaceholder(hasDirection
            ? "向 @coordinator 或成员发消息，或拖入本地 PDF（L3）…"
            : "先聊聊你想探索的科研方向，或直接拖入本地 PDF（L3）…")
        elapsedLabel.stringValue = store.elapsedText()
        detailToggleButton.title = rightPanel.isCollapsed ? "查看详情" : "收起详情"

        let loading = store.lastLoadedAt == nil
        loadingSkeleton.isHidden = !loading
        if !loading {
            let graph = store.canvasGraph(isBusy: isBusy, isDormant: isDormant, hasBackgroundExec: hasBgExec)
            canvasView.configure(graph: graph, selectedMemberID: selectedMember)
            stageCardsView.update(store: store, isSessionActive: !isDormant && (isBusy || hasBgExec))
            boardFeedView.update(events: events, members: members)
            membersTableView.update(runID: store.runID, members: members, selectedMemberID: selectedMember)
        }
        syncTabVisibility()
        _ = syncPendingCard()
        if store.board.status != .running || isDormant || !isBusy {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
        } else if elapsedTimer == nil {
            startElapsedTimerIfNeeded()
        }
        needsLayout = true
        relayoutDocument()
    }

    private func syncTabVisibility() {
        let loading = store.lastLoadedAt == nil
        overviewTab.configure(selected: activeTab == .overview)
        boardTab.configure(selected: activeTab == .board, count: store.events.count)
        membersTab.configure(selected: activeTab == .members, count: liveMembers().count)

        canvasView.isHidden = loading || activeTab != .overview
        stageCardsView.isHidden = loading || activeTab != .overview
        boardFeedView.isHidden = loading || activeTab != .board
        membersTableView.isHidden = loading || activeTab != .members
    }

    @discardableResult
    private func syncPendingCard() -> Bool {
        let paneH = max(500, bounds.height)
        let maxQ = max(140, paneH * 0.55 - 104)

        let nextKey: String?
        if let ask = chat.pendingUserInput, ask.credential != nil {
            nextKey = "cred:\(ask.id.uuidString)"
        } else if let ask = chat.pendingUserInput {
            nextKey = "ask:\(ask.id.uuidString)"
        } else if let approval = chat.pendingApproval {
            nextKey = "approval:\(approval.id)"
        } else {
            nextKey = nil
        }

        guard let nextKey else {
            if let card = pendingCardView {
                card.removeFromSuperview()
                pendingCardView = nil
                pendingCardKey = nil
                return true
            }
            return false
        }
        if pendingCardKey == nextKey, let card = pendingCardView {
            if let askCard = card as? DesktopAskCardNSView, abs(askCard.maxQuestionsHeight - maxQ) > 0.5 {
                askCard.maxQuestionsHeight = maxQ
                return true
            }
            return false
        }

        pendingCardView?.removeFromSuperview()
        let newCard: NSView & SessionPendingCardView
        if let ask = chat.pendingUserInput, let credential = ask.credential {
            newCard = CredentialCardNSView(prompt: credential, style: .desktop) { [weak surface] ans in
                surface?.resolveUserInput(ans)
            }
        } else if let ask = chat.pendingUserInput {
            newCard = DesktopAskCardNSView(request: ask, maxQuestionsHeight: maxQ) { [weak surface] ans in
                surface?.resolveUserInput(ans)
            }
        } else if let approval = chat.pendingApproval {
            newCard = DesktopApprovalCardNSView(
                request: approval,
                onDeny: { [weak surface] in surface?.resolveApproval(approve: false) },
                onAllow: { [weak surface] in surface?.resolveApproval(approve: true) }
            )
        } else {
            return false
        }
        newCard.onHeightInvalidated = { [weak self] in self?.needsLayout = true }
        addSubview(newCard, positioned: .below, relativeTo: dropOverlay)
        pendingCardView = newCard
        pendingCardKey = nextKey
        return true
    }

    // MARK: - 联动右侧详情面板

    private func openMemberDetail(_ memberID: String) {
        let title = store.memberDetail(
            for: memberID,
            isBusy: chat.isBusy,
            isDormant: chat.isDormant,
            hasBackgroundExec: hasLiveBackgroundExec
        )?.name ?? memberID
        rightPanel.openResearchMember(runID: store.runID, memberID: memberID, title: title)
    }

    private func openArtifact(_ ref: String) {
        guard let url = store.resolveArtifactURL(ref) else { return }
        rightPanel.openResearchFile(runID: store.runID, url: url, pinned: true)
    }

    private func toggleRightDetailPanel() {
        if !rightPanel.isCollapsed {
            rightPanel.isCollapsed = true
            return
        }
        let scope = RightPanelModel.Scope.research(store.runID)
        rightPanel.switchScope(to: scope)
        if rightPanel.tabs.isEmpty {
            let members = liveMembers()
            let focus = members.dropFirst().first ?? members.first
            if let focus {
                rightPanel.openResearchMember(runID: store.runID, memberID: focus.id, title: focus.name)
            } else {
                rightPanel.isCollapsed = false
            }
        } else {
            rightPanel.isCollapsed = false
        }
    }

    // MARK: - 本地 PDF 拖拽导入（L3）

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pdfs = draggedPDFURLs(from: sender)
        guard !pdfs.isEmpty else { return [] }
        dropOverlay.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropOverlay.isHidden = true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        dropOverlay.isHidden = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropOverlay.isHidden = true
        let pdfs = draggedPDFURLs(from: sender)
        guard !pdfs.isEmpty else { return false }
        var imported = 0
        for url in pdfs {
            if (try? surface.ingestResearchPDF(url, into: chat, notifyCoordinator: true)) != nil {
                imported += 1
            }
        }
        if imported > 0 {
            showToast("已导入 \(imported) 份本地 PDF 至 inbox/（L3）")
            return true
        }
        return false
    }

    private func draggedPDFURLs(from info: NSDraggingInfo) -> [URL] {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL] else { return [] }
        return urls.filter { $0.pathExtension.lowercased() == "pdf" }
    }

    private func showToast(_ text: String) {
        toastBanner.setMessage(text)
        toastBanner.isHidden = false
        needsLayout = true
        toastTimer?.invalidate()
        let timer = Timer(timeInterval: 2.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.toastBanner.isHidden = true }
        }
        RunLoop.main.add(timer, forMode: .common)
        toastTimer = timer
    }

    // MARK: - 布局

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let sidebarH = SidebarMotion.horizontal(shellSidebarProgress)
        let leftBleed: CGFloat = shellSidebarSettled ? 0 : -DesktopSidebar.width * sidebarH
        let rightBleed: CGFloat = shellRightTrailingBleed
        let fillW = max(1, w - leftBleed - rightBleed)
        let headerLeading = 24 + (SidebarMotion.clearance(fullScreen: shellSidebarFullScreen) - 24) * sidebarH

        // 1. 顶栏与 1px 底线
        headerView.frame = NSRect(x: leftBleed, y: 0, width: fillW, height: 52)
        dragArea.frame = headerView.bounds
        layoutHeaderControls(leading: headerLeading, width: fillW)

        let hairlineFrame = NSRect(x: leftBleed, y: 52, width: fillW, height: 1)
        headerHairline.frame = hairlineFrame
        if headerHairlineTheme.frame != hairlineFrame {
            headerHairlineTheme.frame = hairlineFrame
            headerHairlineTheme.needsDisplay = true
        }

        // 2. 底部轻量输入条 + 可选审批/问答卡
        let steeringH: CGFloat = 64
        let steeringY = h - steeringH
        steeringBar.frame = NSRect(x: 0, y: steeringY, width: w, height: steeringH)

        var contentBottom = steeringY
        if let card = pendingCardView {
            let padX: CGFloat = 24
            let cardW = min(DesktopSessionPane.contentWidth, max(180, w - padX * 2))
            let cardX = floor((w - cardW) / 2)
            let rawH = card.measureHeight(width: cardW)
            let cardH = max(1, min(rawH, max(80, h - 53 - steeringH - 24)))
            let cardY = contentBottom - 10 - cardH
            card.frame = NSRect(x: cardX, y: cardY, width: cardW, height: cardH)
            contentBottom = cardY - 6
        }

        // 3. 中部滚动内容区
        let bodyY: CGFloat = 53
        let bodyH = max(0, contentBottom - bodyY)
        scrollView.frame = NSRect(x: 0, y: bodyY, width: w, height: bodyH)
        let docW = max(1, scrollView.contentSize.width)
        if abs(docW - lastDocWidth) > 0.5 || docView.frame.height < 1 {
            lastDocWidth = docW
            relayoutDocument()
        }

        dropOverlay.frame = NSRect(x: 16, y: bodyY + 12, width: max(1, w - 32), height: max(1, bodyH - 24))

        if !toastBanner.isHidden {
            let ts = toastBanner.intrinsicContentSize
            toastBanner.frame = NSRect(x: w - 20 - ts.width, y: steeringY - 12 - ts.height,
                                       width: ts.width, height: ts.height)
        }
    }

    private func layoutHeaderControls(leading: CGFloat, width: CGFloat) {
        let h: CGFloat = 52
        var x = leading
        for tab in [overviewTab, boardTab, membersTab] {
            let tw = tab.preferredWidth
            tab.frame = NSRect(x: x, y: 0, width: tw, height: h)
            x += tw + 24
        }

        var rightX = width - 20
        let btnSize = detailToggleButton.intrinsicContentSize
        rightX -= btnSize.width
        detailToggleButton.frame = NSRect(x: rightX, y: floor((h - btnSize.height) / 2),
                                          width: btnSize.width, height: btnSize.height)
        rightX -= 12

        let ew = elapsedLabel.fittedWidth
        let eh = elapsedLabel.fittedHeight
        rightX -= ew
        elapsedLabel.frame = NSRect(x: rightX, y: floor((h - eh) / 2), width: ew, height: eh)
        rightX -= 12

        let availTitleW = max(0, min(240, rightX - x - 14))
        runTitleLabel.isHidden = availTitleW < 48
        if !runTitleLabel.isHidden {
            let tw = min(runTitleLabel.fittedWidth, availTitleW)
            let th = runTitleLabel.fittedHeight
            runTitleLabel.frame = NSRect(x: rightX - tw, y: floor((h - th) / 2), width: tw, height: th)
        }
    }

    private func relayoutDocument() {
        let w = max(1, scrollView.contentSize.width)
        let padX: CGFloat = 24
        let innerW = max(80, w - padX * 2)
        var y: CGFloat = 20

        if store.lastLoadedAt == nil {
            loadingSkeleton.frame = NSRect(x: 0, y: 0, width: w, height: 240)
            y = 240
        } else {
            switch activeTab {
            case .overview:
                let canvasH = canvasView.preferredHeight(width: innerW)
                canvasView.frame = NSRect(x: padX, y: y, width: innerW, height: canvasH)
                y += canvasH + 20

                let cardsH = stageCardsView.preferredHeight(width: innerW)
                stageCardsView.frame = NSRect(x: padX, y: y, width: innerW, height: cardsH)
                y += cardsH + 24

            case .board:
                let feedH = boardFeedView.preferredHeight(width: innerW)
                boardFeedView.frame = NSRect(x: padX, y: y, width: innerW, height: feedH)
                y += feedH + 24

            case .members:
                let tableH = membersTableView.preferredHeight(width: innerW)
                membersTableView.frame = NSRect(x: padX, y: y, width: innerW, height: tableH)
                y += tableH + 24
            }
        }

        let docH = max(scrollView.contentSize.height, ceil(y))
        docView.frame = NSRect(x: 0, y: 0, width: w, height: docH)
    }

    // MARK: - 测试与快照钩子

    var activeTabForTesting: ResearchWorkspaceTab { activeTab }
    var runTitleTextForTesting: String { runTitleLabel.stringValue }
    var steeringPlaceholderForTesting: String { steeringBar.placeholderText }
    var canvasHubStateForTesting: ResearchWorkerState? { canvasView.hubStateForTesting }
    var canvasHubSubtitleForTesting: String? { canvasView.hubSubtitleForTesting }
    var canvasWorkerStatesForTesting: [String: ResearchWorkerState] { canvasView.workerStatesForTesting }
    var canvasIsAnimatingForTesting: Bool { canvasView.isAnimatingForTesting }
    var elapsedTimerActiveForTesting: Bool { elapsedTimer != nil }
    var stageStatesForTesting: [ResearchStageID: ResearchStageState] { stageCardsView.stageStatesForTesting }
    var stageRowsForTesting: [ResearchStageID: [ResearchStageRowItem]] { stageCardsView.stageRowsForTesting }
    var expandedStagesForTesting: Set<ResearchStageID> { stageCardsView.expandedStagesForTesting }
    func submitSteeringForTesting(_ text: String) { handleSteeringSend(text) }
    func setExpandedStagesForTesting(_ stages: Set<ResearchStageID>) {
        stageCardsView.setExpandedStagesForTesting(stages)
    }
}

// MARK: - 底部极简插话输入条

@MainActor
private final class ResearchSteeringBarNSView: FlippedNSView, NSTextFieldDelegate {
    var onSend: ((String) -> Void)?

    private let topHairline = WaiHairlineView(color: ResearchInk.hairline)
    private let fieldBox = FlippedNSView()
    private let textField = NSTextField()
    private let sendButton = WaiOutlineButton(title: "发送", height: 36, cornerRadius: 9, restFillAlpha: 0.04, hoverFillAlpha: 0.09)
    private(set) var placeholderText = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = DeskNSInk.window.cgColor

        fieldBox.wantsLayer = true
        fieldBox.layer?.cornerRadius = 10
        fieldBox.layer?.cornerCurve = .continuous
        fieldBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        fieldBox.layer?.borderColor = ResearchInk.hairlineStrong.cgColor
        fieldBox.layer?.borderWidth = 1

        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: 13.5)
        textField.textColor = ResearchInk.textPrimary
        setPlaceholder("向 @coordinator 或成员发消息，或拖入本地 PDF（L3）…")
        textField.usesSingleLineMode = true
        textField.cell?.wraps = false
        textField.cell?.isScrollable = true
        textField.delegate = self
        fieldBox.addSubview(textField)

        sendButton.action = { [weak self] in self?.submitCurrent() }

        addSubview(topHairline)
        addSubview(fieldBox)
        addSubview(sendButton)
    }

    func setPlaceholder(_ text: String) {
        guard placeholderText != text else { return }
        placeholderText = text
        textField.placeholderAttributedString = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13.5),
                .foregroundColor: ResearchInk.textMuted,
            ]
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        topHairline.frame = NSRect(x: 0, y: 0, width: w, height: 1)

        let btnSize = sendButton.intrinsicContentSize
        let padX: CGFloat = 20
        let boxH: CGFloat = 42
        let boxY = floor((h - boxH) / 2)
        let btnX = w - padX - btnSize.width
        sendButton.frame = NSRect(x: btnX, y: floor((h - btnSize.height) / 2), width: btnSize.width, height: btnSize.height)

        let boxW = max(80, btnX - 12 - padX)
        fieldBox.frame = NSRect(x: padX, y: boxY, width: boxW, height: boxH)
        let fh = textField.fittedHeight
        textField.frame = NSRect(x: 14, y: floor((boxH - fh) / 2), width: max(20, boxW - 28), height: fh)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        fieldBox.layer?.borderColor = ResearchInk.line.cgColor
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        fieldBox.layer?.borderColor = ResearchInk.hairlineStrong.cgColor
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitCurrent()
            return true
        }
        return false
    }

    private func submitCurrent() {
        let trimmed = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        textField.stringValue = ""
        onSend?(trimmed)
    }
}

@MainActor
private final class ResearchPDFDropOverlayNSView: FlippedNSView {
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [6, 4], lineWidth: 1.5)
    private let label = NSTextField(labelWithString: "松开以导入本地 PDF（L3）到课题 inbox/")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ResearchInk.teal323.withAlphaComponent(0.32).cgColor
        layer?.addSublayer(dashedBorder)

        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = ResearchInk.teal318
        label.alignment = .center
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        DashedBorderHelper.sync(dashedBorder, in: bounds, cornerRadius: 12, color: ResearchInk.teal318, visible: true)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 16, y: floor((bounds.height - lh) / 2), width: max(1, bounds.width - 32), height: lh)
    }
}

@MainActor
private final class ResearchToastBannerNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(srgbRed: 0x1B / 255, green: 0x25 / 255, blue: 0x28 / 255, alpha: 0.96).cgColor
        layer?.borderColor = ResearchInk.line.cgColor
        layer?.borderWidth = 1

        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = ResearchInk.teal318
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setMessage(_ text: String) {
        label.stringValue = text
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 28, height: 34)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 12, y: floor((bounds.height - lh) / 2), width: max(1, bounds.width - 24), height: lh)
    }
}
