import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 主窗口侧边栏常量与布局尺寸。
enum DesktopSidebar {
    static let width: CGFloat = 268
    static let margin: CGFloat = 8
    static let rowHeight: CGFloat = 36
    static let childHeight: CGFloat = 32
    static let rowFont: CGFloat = 14
    static let childFont: CGFloat = 13
    /// 一级行图标中线离行左缘的距离，二级工单行挂在这条竖线上。
    static let guideX: CGFloat = 18
    /// 红绿灯一行的中线与首灯左缘，主窗口按此摆放系统按钮。
    static let headerCenterY: CGFloat = 25
    static let trafficLeftInset: CGFloat = 26
    /// 最后一颗红绿灯的右缘（三颗 14pt 宽、间距 9pt）。
    static let trafficRight: CGFloat = trafficLeftInset + 14 * 3 + 9 * 2
}

/// 一行侧聊要用到的展示与操作信息（开着与已关闭共用）。
struct SideChatItem {
    let key: String
    let title: String
    let time: Date
    let light: SessionDotState?
    let threadID: String?
    let chat: ChatSession?
    var isIncognito: Bool = false
}

/// 供 SwiftUI 页面顶栏共用的方形图标按钮。
struct DeskIconButton: View {
    let system: String
    let help: String
    var size: CGFloat = 28
    var glyph: CGFloat = 14
    var corner: CGFloat = 7
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: glyph, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.7))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label.background(RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(phase.pressed ? DeskInk.selection : phase.hovering ? DeskInk.hover : .clear))
        })
        .waiTooltip(help)
    }
}

// MARK: - 颜色令牌

private enum SidebarInk {
    static let primary = NSColor.white.withAlphaComponent(0.92)
    static let secondary = NSColor.white.withAlphaComponent(0.58)
    static let ticketTitle = NSColor.white.withAlphaComponent(0.78)
    static let footer = NSColor.white.withAlphaComponent(0.86)
    static let guideLine = NSColor.white.withAlphaComponent(0.10)
    static let moreRest = NSColor.white.withAlphaComponent(0.75)
    static let moreHot = NSColor.white.withAlphaComponent(0.92)
    static let renameFill = NSColor.white.withAlphaComponent(0.06)
}

// MARK: - 主窗口原生 AppKit 侧边栏

/// 主窗口左侧导航与会话列表：按最小切片订阅并去重，屏蔽输入框按键与流式正文刷新。
@MainActor
final class DesktopSidebarNSView: FlippedNSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let horizontalInset: CGFloat = 8
    private static let bottomInset: CGFloat = 8
    private static let headerHeight: CGFloat = 48
    private static let rowSpacing: CGFloat = 2
    private static let sectionHeaderHeight: CGFloat = 30
    private static let minSideChatScrollHeight: CGFloat = 100
    private static let footerTopGap: CGFloat = 6
    private static let sideChatPageSize = 20

    private static let sideChatCellID = NSUserInterfaceItemIdentifier("sidebar.sidechat")
    private static let showMoreCellID = NSUserInterfaceItemIdentifier("sidebar.showmore")

    let surface: SurfaceState
    let navigation: DesktopNavigation
    private var services: DesktopServices
    private let pins: SideChatPins
    private let archive: SideChatArchive
    private weak var rootCoordinateView: NSView?
    private let openInIsland: (ChatSession) -> Void

    private var center: SessionCenter { surface.center }
    private var cluster: BotCluster { surface.center.botCluster }

    // 固定顶栏、工单、置顶区与底栏视图（仅「侧聊」列表进入 scrollView 滚动）
    private let homeRow = SidebarNavRowNSView(symbol: "square.grid.2x2", title: "首页", showsBadge: true)
    private let newChatRow = SidebarNavRowNSView(symbol: "square.and.pencil", title: "新会话")
    private let searchRow = SidebarNavRowNSView(symbol: "magnifyingglass", title: "搜索")
    private let wikiRow = SidebarNavRowNSView(symbol: "books.vertical", title: "知识库")
    private let spacesRow = SidebarNavRowNSView(symbol: SpaceLibrary.defaultIcon, title: "空间")
    private let mainRow = MainSessionRowNSView(frame: .zero)

    private let ticketsContainer = SidebarTicketsContainerNSView(frame: .zero)
    private let researchHeaderView = SectionHeaderCellView(frame: .zero)
    private let researchScrollView = SidebarPinnedScrollView(frame: .zero)
    private let researchDocView = FlippedNSView(frame: .zero)
    private let pinnedHeaderView = SectionHeaderCellView(frame: .zero)
    private let pinnedScrollView = SidebarPinnedScrollView(frame: .zero)
    private let pinnedDocView = FlippedNSView(frame: .zero)
    private let sideChatHeaderView = SectionHeaderCellView(frame: .zero)

    private let scrollView = NSScrollView(frame: .zero)
    private let tableView = SidebarTableView(frame: .zero)
    private let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar.col"))

    private let footerWatermarkView = ThemeSlotNSView(slotID: .sidebarSelectionAndFooter)
    private let footerHairline = WaiHairlineView(color: DeskNSInk.hairline)
    private let footerHairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let settingsRow = SidebarNavRowNSView(symbol: "gearshape", title: "设置",
                                                  tint: SidebarInk.footer)
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    // 列表与快照状态
    private struct OpenSide: Equatable {
        let id: String?
        let title: String
        let lastActivityAt: Date
        let memoryEnabled: Bool
    }

    private struct TicketRowModel: Equatable {
        let id: String
        let title: String
        let stage: TicketStage
        let selected: Bool
        let menuOpen: Bool
    }

    private struct ResearchRowModel: Equatable {
        let key: String
        let title: String
        let stageTag: String
        let dotState: SessionDotState
        let time: Date
        let light: SessionDotState?
        let selected: Bool
        let menuOpen: Bool
    }

    private struct SideChatRowModel: Equatable {
        let key: String
        let title: String
        let time: Date
        let light: SessionDotState?
        let threadID: String?
        let isOpen: Bool
        let isIncognito: Bool
        let selected: Bool
        let menuOpen: Bool
        let renaming: Bool
    }

    private enum ScrollRow: Equatable {
        case sideChat(SideChatRowModel)
        case showMore(count: Int)

        var rowID: String {
            switch self {
            case .sideChat(let model): return model.key
            case .showMore: return "show-more"
            }
        }
    }

    private struct SidebarSnapshot: Equatable {
        let page: DesktopNavigation.Page
        let homeWaitingCount: Int
        let mainSelected: Bool
        let mainDotState: SessionDotState
        let tickets: [TicketRowModel]
        let research: [ResearchRowModel]
        let pinned: [SideChatRowModel]
        let pinsCollapsed: Bool
        let scrollRows: [ScrollRow]
    }

    private var snapshot: SidebarSnapshot?
    private var fixedTickets: [TicketRowModel] = []
    private var fixedResearch: [ResearchRowModel] = []
    private var fixedPinned: [SideChatRowModel] = []
    private var pinsCollapsed = false
    private var scrollRows: [ScrollRow] = []
    private var ticketRowViews: [String: TicketRowCellView] = [:]
    private var researchRowViews: [String: ResearchRowCellView] = [:]
    private var researchChatByKey: [String: ChatSession] = [:]
    private var pinnedRowViews: [String: SideChatRowCellView] = [:]
    private var openChatByKey: [String: ChatSession] = [:]
    private var closedEntryByKey: [String: SideChatHistory.Entry] = [:]
    private var lastOpenSides: [OpenSide] = []
    private var sideChatLimit = sideChatPageSize
    private var lastShownSideChatCount = 0
    private var renamingKey: String?
    private var collapsedForReporting = false
    private var initialHistoryRefreshed = false
    private var needsHistoryRefreshOnExpand = false
    private var syncScheduled = false

    private var rootCancellables: Set<AnyCancellable> = []
    private var serviceCancellables: Set<AnyCancellable> = []
    private var chatCancellables: Set<AnyCancellable> = []
    private var auxCardCancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var clockTimer: Timer?
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

    init(surface: SurfaceState, navigation: DesktopNavigation, services: DesktopServices,
         rootView: NSView?, pins: SideChatPins? = nil, archive: SideChatArchive? = nil,
         openInIsland: @escaping (ChatSession) -> Void) {
        self.surface = surface
        self.navigation = navigation
        self.services = services
        self.pins = pins ?? .shared
        self.archive = archive ?? .shared
        self.rootCoordinateView = rootView
        self.openInIsland = openInIsland
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false
        setupViews()
        lastOpenSides = computeOpenSides()
        bindRootSubscriptions()
        bindServiceSubscriptions()
        rebindChatSubscriptions()
        rebindAuxCardSubscriptions()
        syncNow(checkClosedSides: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        clockTimer?.invalidate()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func tearDown() {
        clockTimer?.invalidate()
        clockTimer = nil
        rootCancellables.removeAll()
        serviceCancellables.removeAll()
        chatCancellables.removeAll()
        auxCardCancellables.removeAll()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
            themeObserver = nil
        }
        HomeExitEffects.shared.mainSessionFrame = .zero
    }

    func updateServices(_ next: DesktopServices) {
        guard services !== next else { return }
        services = next
        bindServiceSubscriptions()
        syncNow(checkClosedSides: false)
    }

    /// 展开落定或会话关闭后重扫已关闭的侧聊记录。
    func refreshHistory() {
        needsHistoryRefreshOnExpand = false
        services.sideChats.refresh(excluding: notSideChats())
    }

    func refreshHistoryIfNeeded() {
        if needsHistoryRefreshOnExpand || !initialHistoryRefreshed {
            initialHistoryRefreshed = true
            refreshHistory()
        }
    }

    /// 侧边栏收起时停报飞入坐标并清掉改名焦点；展开后恢复上报。
    func setCollapsedReporting(_ collapsed: Bool) {
        collapsedForReporting = collapsed
        if collapsed {
            resignRenameFocusIfNeeded()
            HomeExitEffects.shared.mainSessionFrame = .zero
        } else {
            reportMainSessionFrame()
        }
    }

    func reportMainSessionFrame() {
        guard !collapsedForReporting, !isHiddenOrHasHiddenAncestor,
              let root = rootCoordinateView ?? superview?.superview else {
            HomeExitEffects.shared.mainSessionFrame = .zero
            return
        }
        let rect = mainRow.convert(mainRow.bounds, to: root)
        if rect.width > 1, rect.height > 1 {
            if HomeExitEffects.shared.mainSessionFrame != rect {
                HomeExitEffects.shared.mainSessionFrame = rect
            }
        }
    }

    /// 收起前仅释放侧边栏内部改名框的焦点，不动会话输入框焦点。
    func resignRenameFocusIfNeeded() {
        guard let window else {
            renamingKey = nil
            return
        }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSView, field.isDescendant(of: self) {
            window.makeFirstResponder(nil)
        } else if let view = window.firstResponder as? NSView, view.isDescendant(of: self) {
            window.makeFirstResponder(nil)
        }
    }

    // MARK: - 视图搭建与布局

    private func setupViews() {
        homeRow.onSelect = { [weak self] in self?.navigation.page = .home }
        newChatRow.onSelect = { [weak self] in self?.newSideChat() }
        searchRow.onSelect = { [weak self] in self?.surface.openSessionPicker() }
        wikiRow.onSelect = { [weak self] in self?.navigation.page = .wiki }
        spacesRow.onSelect = { [weak self] in self?.navigation.page = .spaces }

        mainRow.onSelect = { [weak self] in
            guard let self else { return }
            self.selectChat(self.center.mainChat)
        }
        mainRow.menuProvider = { [weak self] in
            guard let self else { return [] }
            return [
                DeskMenuItem(title: "在灵动岛中打开", icon: "rectangle.topthird.inset.filled") { [weak self] in
                    guard let self else { return }
                    self.openInIsland(self.center.mainChat)
                },
                DeskMenuItem(title: "重置主会话…", icon: "arrow.counterclockwise", destructive: true,
                             separatorBefore: true) { [weak self] in
                    self?.confirmResetMain()
                },
            ]
        }

        settingsRow.onSelect = { [weak self] in self?.surface.openSettings() }

        ticketsContainer.isHidden = true
        researchHeaderView.isHidden = true
        researchHeaderView.configure(title: "科研", collapsed: nil, onToggle: {})
        researchScrollView.documentView = researchDocView
        researchScrollView.isHidden = true
        pinnedHeaderView.isHidden = true
        pinnedScrollView.documentView = pinnedDocView
        pinnedScrollView.isHidden = true
        sideChatHeaderView.isHidden = true
        sideChatHeaderView.configure(title: "侧聊", collapsed: nil, onToggle: {})

        tableColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(tableColumn)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.intercellSpacing = .zero
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerStyle = .overlay

        for view: NSView in [footerWatermarkView, homeRow, newChatRow, searchRow, wikiRow, spacesRow, mainRow,
                             ticketsContainer, researchHeaderView, researchScrollView,
                             pinnedHeaderView, pinnedScrollView, sideChatHeaderView,
                             scrollView, footerHairline, footerHairlineTheme, settingsRow] {
            addSubview(view)
        }
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
    }

    private func applyTheme() {
        let isDefault = ThemeStore.shared.active.isDefault
        footerHairline.isHidden = !isDefault
        footerHairlineTheme.needsDisplay = true
    }

    override func layout() {
        super.layout()
        let innerX = Self.horizontalInset
        let innerW = max(0, bounds.width - Self.horizontalInset * 2)
        let spacing = Self.rowSpacing
        let rowH = DesktopSidebar.rowHeight
        let childH = DesktopSidebar.childHeight
        var y = Self.headerHeight + spacing

        for row in [homeRow, newChatRow, searchRow, wikiRow, spacesRow, mainRow] as [NSView] {
            let target = NSRect(x: innerX, y: y, width: innerW, height: rowH)
            if row.frame != target { row.frame = target }
            y += rowH + spacing
        }

        let footerH = 1 + Self.footerTopGap + rowH
        let footerTop = max(y, bounds.height - Self.bottomInset - footerH)

        // 活跃工单紧贴主会话下方固定展示
        if fixedTickets.isEmpty {
            ticketsContainer.isHidden = true
        } else {
            ticketsContainer.isHidden = false
            let ticketsH = CGFloat(fixedTickets.count) * childH + CGFloat(max(0, fixedTickets.count - 1)) * spacing
            let target = NSRect(x: innerX, y: y, width: innerW, height: ticketsH)
            if ticketsContainer.frame != target { ticketsContainer.frame = target }
            for (idx, model) in fixedTickets.enumerated() {
                guard let view = ticketRowViews[model.id] else { continue }
                let rowFrame = NSRect(x: 0, y: CGFloat(idx) * (childH + spacing), width: innerW, height: childH)
                if view.frame != rowFrame { view.frame = rowFrame }
            }
            y += ticketsH + spacing
        }

        // 科研会话固定排在主会话及工单区下方
        if fixedResearch.isEmpty {
            researchHeaderView.isHidden = true
            researchScrollView.isHidden = true
        } else {
            researchHeaderView.isHidden = false
            let resHeaderFrame = NSRect(x: innerX, y: y, width: innerW, height: Self.sectionHeaderHeight)
            if researchHeaderView.frame != resHeaderFrame { researchHeaderView.frame = resHeaderFrame }
            y += Self.sectionHeaderHeight + spacing

            researchScrollView.isHidden = false
            let resContentH = CGFloat(fixedResearch.count) * childH
                + CGFloat(max(0, fixedResearch.count - 1)) * spacing
            let maxResearchH = min(resContentH, max(childH, min(childH * 4 + spacing * 3, max(childH, footerTop - y - Self.minSideChatScrollHeight))))
            let resFrame = NSRect(x: innerX, y: y, width: innerW, height: maxResearchH)
            if researchScrollView.frame != resFrame { researchScrollView.frame = resFrame }
            let docFrame = NSRect(x: 0, y: 0, width: innerW, height: resContentH)
            if researchDocView.frame != docFrame { researchDocView.frame = docFrame }
            for (idx, model) in fixedResearch.enumerated() {
                guard let view = researchRowViews[model.key] else { continue }
                let rowFrame = NSRect(x: 0, y: CGFloat(idx) * (childH + spacing), width: innerW, height: childH)
                if view.frame != rowFrame { view.frame = rowFrame }
            }
            if resContentH <= maxResearchH + 0.5,
               researchScrollView.contentView.bounds.origin.y != 0 {
                researchScrollView.contentView.scroll(to: .zero)
                researchScrollView.reflectScrolledClipView(researchScrollView.contentView)
            }
            y += maxResearchH + spacing
        }

        // 置顶区与「侧聊」标题固定在滚动区上方，仅「侧聊」列表进入 scrollView 滚动
        if fixedPinned.isEmpty {
            pinnedHeaderView.isHidden = true
            pinnedScrollView.isHidden = true
            if !fixedResearch.isEmpty, !scrollRows.isEmpty {
                sideChatHeaderView.isHidden = false
                let sideHeaderFrame = NSRect(x: innerX, y: y, width: innerW, height: Self.sectionHeaderHeight)
                if sideChatHeaderView.frame != sideHeaderFrame { sideChatHeaderView.frame = sideHeaderFrame }
                y += Self.sectionHeaderHeight + spacing
            } else {
                sideChatHeaderView.isHidden = true
            }
        } else {
            pinnedHeaderView.isHidden = false
            let pinnedHeaderFrame = NSRect(x: innerX, y: y, width: innerW, height: Self.sectionHeaderHeight)
            if pinnedHeaderView.frame != pinnedHeaderFrame { pinnedHeaderView.frame = pinnedHeaderFrame }
            y += Self.sectionHeaderHeight + spacing

            if pinsCollapsed {
                pinnedScrollView.isHidden = true
            } else {
                pinnedScrollView.isHidden = false
                let pinnedContentH = CGFloat(fixedPinned.count) * childH
                    + CGFloat(max(0, fixedPinned.count - 1)) * spacing
                let sideHeaderBlock = spacing + Self.sectionHeaderHeight + spacing
                let roomForLists = max(0, footerTop - y - sideHeaderBlock)
                let maxPinnedH = roomForLists > Self.minSideChatScrollHeight
                    ? max(childH, roomForLists - Self.minSideChatScrollHeight)
                    : roomForLists
                let pinnedVisibleH = min(pinnedContentH, maxPinnedH)

                let pinnedFrame = NSRect(x: innerX, y: y, width: innerW, height: pinnedVisibleH)
                if pinnedScrollView.frame != pinnedFrame { pinnedScrollView.frame = pinnedFrame }
                let docFrame = NSRect(x: 0, y: 0, width: innerW, height: pinnedContentH)
                if pinnedDocView.frame != docFrame { pinnedDocView.frame = docFrame }
                for (idx, model) in fixedPinned.enumerated() {
                    guard let view = pinnedRowViews[model.key] else { continue }
                    let rowFrame = NSRect(x: 0, y: CGFloat(idx) * (childH + spacing), width: innerW, height: childH)
                    if view.frame != rowFrame { view.frame = rowFrame }
                }
                if pinnedContentH <= pinnedVisibleH + 0.5,
                   pinnedScrollView.contentView.bounds.origin.y != 0 {
                    pinnedScrollView.contentView.scroll(to: .zero)
                    pinnedScrollView.reflectScrolledClipView(pinnedScrollView.contentView)
                }
                y += pinnedVisibleH + spacing
            }

            sideChatHeaderView.isHidden = false
            let sideHeaderFrame = NSRect(x: innerX, y: y, width: innerW, height: Self.sectionHeaderHeight)
            if sideChatHeaderView.frame != sideHeaderFrame { sideChatHeaderView.frame = sideHeaderFrame }
            y += Self.sectionHeaderHeight + spacing
        }

        let scrollH = max(0, footerTop - spacing - y)
        let scrollFrame = NSRect(x: innerX, y: y, width: innerW, height: scrollH)
        if scrollView.frame != scrollFrame { scrollView.frame = scrollFrame }
        if abs(tableColumn.width - innerW) > 0.5 {
            tableColumn.width = innerW
        }
        if abs(tableView.frame.width - innerW) > 0.5 {
            tableView.setFrameSize(NSSize(width: innerW, height: tableView.frame.height))
        }

        if footerWatermarkView.frame != bounds { footerWatermarkView.frame = bounds }
        let hairlineFrame = NSRect(x: innerX, y: footerTop, width: innerW, height: 1)
        if footerHairline.frame != hairlineFrame { footerHairline.frame = hairlineFrame }
        if footerHairlineTheme.frame != hairlineFrame {
            footerHairlineTheme.frame = hairlineFrame
            footerHairlineTheme.needsDisplay = true
        }
        let settingsFrame = NSRect(x: innerX, y: footerTop + 1 + Self.footerTopGap, width: innerW, height: rowH)
        if settingsRow.frame != settingsFrame { settingsRow.frame = settingsFrame }

        reportMainSessionFrame()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncClockTimer() }
            }
            if !initialHistoryRefreshed {
                initialHistoryRefreshed = true
                if collapsedForReporting {
                    needsHistoryRefreshOnExpand = true
                } else {
                    refreshHistory()
                }
            }
        } else {
            HomeExitEffects.shared.mainSessionFrame = .zero
        }
        syncClockTimer()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncClockTimer()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncClockTimer()
        reportMainSessionFrame()
    }

    private func syncClockTimer() {
        let visible = window != nil && !isHiddenOrHasHiddenAncestor
            && (window?.occlusionState.contains(.visible) ?? false)
        if visible {
            guard clockTimer == nil else { return }
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVisibleRelativeTimes() }
            }
            RunLoop.main.add(timer, forMode: .common)
            clockTimer = timer
        } else {
            clockTimer?.invalidate()
            clockTimer = nil
        }
    }

    private func refreshVisibleRelativeTimes() {
        let now = Date()
        for model in fixedPinned where model.light == nil && !model.renaming {
            pinnedRowViews[model.key]?.updateRelativeTime(model.time, now: now)
        }
        for model in fixedResearch where model.light == nil {
            researchRowViews[model.key]?.updateRelativeTime(model.time, now: now)
        }
        tableView.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self, row >= 0, row < self.scrollRows.count,
                  case .sideChat(let model) = self.scrollRows[row],
                  model.light == nil, !model.renaming,
                  let cell = rowView.view(atColumn: 0) as? SideChatRowCellView else { return }
            cell.updateRelativeTime(model.time, now: now)
        }
    }

    // MARK: - 精确 Combine 订阅

    private func bindRootSubscriptions() {
        navigation.$page
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        navigation.$rowMenu
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        surface.$selectedChat
            .map { ObjectIdentifier($0) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        center.$chatSessions
            .dropFirst()
            .sink { [weak self] _ in
                // @Published 在 willSet 发事件，延后一拍读取新列表再重挂单会话订阅。
                self?.scheduleSync(rebindChats: true)
            }
            .store(in: &rootCancellables)

        center.$jobRuns
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync(rebindAuxCards: true) }
            .store(in: &rootCancellables)

        cluster.$revision
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync(rebindAuxCards: true) }
            .store(in: &rootCancellables)

        archive.$ids
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        pins.$ids
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        pins.$collapsed
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &rootCancellables)

        HomeExitEffects.shared.$absorbCount
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.mainRow.playAbsorbPulse() }
            .store(in: &rootCancellables)
    }

    private func bindServiceSubscriptions() {
        serviceCancellables.removeAll()
        services.sideChats.$closed
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &serviceCancellables)

        services.liveAgents.$sessions
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &serviceCancellables)

        services.wikiHeld.$items
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &serviceCancellables)

        services.wikiHeld.$deferred
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &serviceCancellables)
    }

    private func rebindChatSubscriptions() {
        chatCancellables.removeAll()
        for chat in center.chatSessions {
            chat.$isBusy.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$isReconfiguring.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$pendingApproval.map { $0?.id }.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$pendingUserInput.map { $0?.id }.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$unread.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$isDormant.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$customTitle.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$memoryEnabled.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            chat.$backgroundCommands.map(\.isEmpty).removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &chatCancellables)
            if let store = chat.researchStore {
                store.objectWillChange
                    .sink { [weak self] _ in self?.scheduleSync() }
                    .store(in: &chatCancellables)
            }
        }
    }

    private func rebindAuxCardSubscriptions() {
        auxCardCancellables.removeAll()
        let auxChats = Array(center.jobRuns.values) + Array(cluster.chats.values)
        for chat in auxChats {
            chat.$pendingApproval.map { $0?.id }.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &auxCardCancellables)
            chat.$pendingUserInput.map { $0?.id }.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.scheduleSync() }
                .store(in: &auxCardCancellables)
        }
    }

    private var pendingRebindChats = false
    private var pendingRebindAuxCards = false

    private func scheduleSync(rebindChats: Bool = false, rebindAuxCards: Bool = false) {
        if rebindChats { pendingRebindChats = true }
        if rebindAuxCards { pendingRebindAuxCards = true }
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            let needChats = self.pendingRebindChats
            let needAux = self.pendingRebindAuxCards
            self.pendingRebindChats = false
            self.pendingRebindAuxCards = false
            if needChats { self.rebindChatSubscriptions() }
            if needAux { self.rebindAuxCardSubscriptions() }
            self.syncNow(checkClosedSides: true)
        }
    }

    // MARK: - 数据快照与差异应用

    private func computeOpenSides() -> [OpenSide] {
        center.chatSessions.filter { $0.role == .side }.map {
            OpenSide(id: $0.threadID, title: $0.displayTitle, lastActivityAt: $0.lastInteractionAt,
                     memoryEnabled: $0.memoryEnabled)
        }
    }

    private func notSideChats() -> Set<String> {
        _ = cluster.revision
        return center.nonSideChatThreadIDs()
    }

    private func syncNow(checkClosedSides: Bool) {
        if checkClosedSides {
            let nextOpen = computeOpenSides()
            let before = Set(lastOpenSides.compactMap(\.id))
            let after = Set(nextOpen.compactMap(\.id))
            if before != after {
                services.sideChats.noteClosed(lastOpenSides.compactMap { side in
                    guard let id = side.id, !after.contains(id) else { return nil }
                    return SideChatHistory.Entry(id: id, title: side.title, lastActivityAt: side.lastActivityAt,
                                                 isIncognito: !side.memoryEnabled)
                })
                if collapsedForReporting {
                    needsHistoryRefreshOnExpand = true
                } else {
                    refreshHistory()
                }
            }
            lastOpenSides = nextOpen
        }

        let next = buildSnapshot()
        if next == snapshot { return }
        let previous = snapshot
        snapshot = next

        if previous?.page != next.page || previous?.homeWaitingCount != next.homeWaitingCount {
            homeRow.configure(selected: next.page == .home,
                              badgeText: next.homeWaitingCount > 0 ? "\(next.homeWaitingCount) 项等你" : nil)
        }
        if previous?.page != next.page {
            wikiRow.configure(selected: next.page == .wiki, badgeText: nil)
            spacesRow.configure(selected: next.page == .spaces, badgeText: nil)
        }
        if previous?.mainSelected != next.mainSelected || previous?.mainDotState != next.mainDotState {
            mainRow.configure(selected: next.mainSelected, dotState: next.mainDotState)
        }

        applySectionsDiff(previous: previous, next: next)
    }

    private func buildSnapshot() -> SidebarSnapshot {
        let page = navigation.page
        let onSession = page == .session
        let selectedChat = surface.selectedChat
        let menuKey = navigation.rowMenu?.id

        let waitingCount = NeedsYou.collect(
            chats: NeedsYou.chatCards(center: center),
            stuck: NeedsYou.stuckTickets(center: center),
            held: services.wikiHeld.items,
            deferred: services.wikiHeld.deferred,
            waiting: services.liveAgents.waiting
        ).count

        let openTickets = cluster.tickets.values
            .filter { $0.ended == nil }
            .sorted { $0.createdAt < $1.createdAt }

        let tickets: [TicketRowModel] = openTickets.map { ticket in
            TicketRowModel(
                id: ticket.id,
                title: ticket.title,
                stage: cluster.stage(ticket.id),
                selected: onSession && selectedChat.ticketID == ticket.id,
                menuOpen: menuKey == "ticket:" + ticket.id
            )
        }

        var nextResearchMap: [String: ChatSession] = [:]
        let researchModels: [ResearchRowModel] = center.researchSessions
            .sorted { $0.lastInteractionAt > $1.lastInteractionAt }
            .map { chat in
                let key = "research:" + (chat.researchRunID ?? chat.id.uuidString)
                nextResearchMap[key] = chat
                let state = chat.dotState
                return ResearchRowModel(
                    key: key,
                    title: chat.displayTitle,
                    stageTag: chat.researchStageTag ?? ResearchStageID.stage0.shortTag,
                    dotState: state,
                    time: chat.lastInteractionAt,
                    light: (state == .running || state == .waiting || state == .unreadDone) ? state : nil,
                    selected: onSession && selectedChat === chat,
                    menuOpen: menuKey == key
                )
            }
        researchChatByKey = nextResearchMap

        // 组装侧聊列表（开着 + 已关闭，排除主会话/工单/归档）
        let openChats = center.chatSessions.filter { $0.role == .side }
        let openThreads = Set(openChats.compactMap(\.threadID))
        let excluded = notSideChats()
        let archived = archive.ids

        enum SideSource {
            case open(ChatSession)
            case closed(SideChatHistory.Entry)

            var key: String {
                switch self {
                case .open(let chat): return "open:" + chat.id.uuidString
                case .closed(let entry): return "closed:" + entry.id
                }
            }

            @MainActor var threadID: String? {
                switch self {
                case .open(let chat): return chat.threadID
                case .closed(let entry): return entry.id
                }
            }
        }

        var nextOpenMap: [String: ChatSession] = [:]
        var nextClosedMap: [String: SideChatHistory.Entry] = [:]

        let live: [(SideSource, Date)] = openChats
            .filter { $0.threadID.map { !archived.contains($0) } ?? true }
            .map { chat in
                let src = SideSource.open(chat)
                nextOpenMap[src.key] = chat
                return (src, chat.lastInteractionAt)
            }

        let closed: [(SideSource, Date)] = services.sideChats.closed
            .filter { !openThreads.contains($0.id) && !excluded.contains($0.id) && !archived.contains($0.id) }
            .map { entry in
                let src = SideSource.closed(entry)
                nextClosedMap[src.key] = entry
                return (src, entry.lastActivityAt)
            }

        openChatByKey = nextOpenMap
        closedEntryByKey = nextClosedMap

        let every = (live + closed).sorted { $0.1 > $1.1 }.map(\.0)
        let pinOrder = Dictionary(pins.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let pinned = every
            .filter { $0.threadID.map { pinOrder[$0] != nil } ?? false }
            .sorted { pinOrder[$0.threadID!]! < pinOrder[$1.threadID!]! }
        let unpinned = every.filter { $0.threadID.map { pinOrder[$0] == nil } ?? true }

        let picked = unpinned.lastIndex { src in
            if case .open(let chat) = src { return onSession && selectedChat === chat }
            return false
        }
        let shown = min(unpinned.count, max(sideChatLimit, (picked ?? -1) + 1))
        lastShownSideChatCount = shown

        func makeSideModel(_ src: SideSource) -> SideChatRowModel {
            switch src {
            case .open(let chat):
                let state = chat.dotState
                let light: SessionDotState? = (state == .running || state == .waiting || state == .unreadDone) ? state : nil
                return SideChatRowModel(
                    key: src.key,
                    title: chat.displayTitle,
                    time: chat.lastInteractionAt,
                    light: light,
                    threadID: chat.threadID,
                    isOpen: true,
                    isIncognito: !chat.memoryEnabled,
                    selected: onSession && selectedChat === chat,
                    menuOpen: menuKey == src.key,
                    renaming: renamingKey == src.key
                )
            case .closed(let entry):
                return SideChatRowModel(
                    key: src.key,
                    title: entry.title,
                    time: entry.lastActivityAt,
                    light: nil,
                    threadID: entry.id,
                    isOpen: false,
                    isIncognito: entry.isIncognito,
                    selected: false,
                    menuOpen: menuKey == src.key,
                    renaming: renamingKey == src.key
                )
            }
        }

        let pinnedModels = pinned.map(makeSideModel)
        var scrollable: [ScrollRow] = unpinned.prefix(shown).map { .sideChat(makeSideModel($0)) }
        if shown < unpinned.count {
            scrollable.append(.showMore(count: min(Self.sideChatPageSize, unpinned.count - shown)))
        }

        return SidebarSnapshot(
            page: page,
            homeWaitingCount: waitingCount,
            mainSelected: onSession && selectedChat === center.mainChat,
            mainDotState: center.mainChat.dotState,
            tickets: tickets,
            research: researchModels,
            pinned: pinnedModels,
            pinsCollapsed: pins.collapsed,
            scrollRows: scrollable
        )
    }

    private func applySectionsDiff(previous: SidebarSnapshot?, next: SidebarSnapshot) {
        let oldTickets = previous?.tickets ?? []
        let oldResearch = previous?.research ?? []
        let oldPinned = previous?.pinned ?? []
        let oldCollapsed = previous?.pinsCollapsed ?? false
        let oldScrollRows = previous?.scrollRows ?? []

        // 若改名中的行正准备重排或跨区迁移，先捕获当前编辑草稿。
        var preservedRename: (key: String, text: String, selection: NSRange)?
        var renameWasInPinned = false
        if let activeKey = renamingKey {
            if let pinnedCell = pinnedRowViews[activeKey], let draft = pinnedCell.activeRenameDraft() {
                preservedRename = (activeKey, draft.text, draft.selection)
                renameWasInPinned = true
            } else if let oldIdx = oldScrollRows.firstIndex(where: { $0.rowID == activeKey }),
                      let oldCell = tableView.view(atColumn: 0, row: oldIdx, makeIfNecessary: false) as? SideChatRowCellView,
                      let draft = oldCell.activeRenameDraft() {
                preservedRename = (activeKey, draft.text, draft.selection)
            }
        }

        let stillVisibleForRename: Bool = {
            guard let activeKey = renamingKey else { return false }
            if !next.pinsCollapsed, next.pinned.contains(where: { $0.key == activeKey }) { return true }
            return next.scrollRows.contains(where: { $0.rowID == activeKey })
        }()
        if renamingKey != nil && !stillVisibleForRename {
            renamingKey = nil
            preservedRename = nil
        }

        let layoutAffected = previous == nil
            || oldTickets.count != next.tickets.count
            || oldResearch.count != next.research.count
            || oldPinned.count != next.pinned.count
            || oldCollapsed != next.pinsCollapsed
            || oldTickets.map(\.id) != next.tickets.map(\.id)
            || oldResearch.map(\.key) != next.research.map(\.key)
            || oldPinned.map(\.key) != next.pinned.map(\.key)
            || (oldScrollRows.isEmpty != next.scrollRows.isEmpty && !next.research.isEmpty)

        fixedTickets = next.tickets
        fixedResearch = next.research
        fixedPinned = next.pinned
        pinsCollapsed = next.pinsCollapsed

        // 更新固定工单行
        if previous == nil || oldTickets != next.tickets {
            let nextTicketIDs = Set(next.tickets.map(\.id))
            for (id, view) in ticketRowViews where !nextTicketIDs.contains(id) {
                view.removeFromSuperview()
                ticketRowViews.removeValue(forKey: id)
            }
            for model in next.tickets {
                let view = ticketRowViews[model.id] ?? {
                    let cell = TicketRowCellView(frame: .zero)
                    ticketsContainer.addSubview(cell)
                    ticketRowViews[model.id] = cell
                    return cell
                }()
                configureTicketCell(view, for: model)
            }
            ticketsContainer.rowCount = next.tickets.count
        }

        // 更新科研会话行
        if previous == nil || oldResearch != next.research {
            let nextResearchKeys = Set(next.research.map(\.key))
            for (key, view) in researchRowViews where !nextResearchKeys.contains(key) {
                view.removeFromSuperview()
                researchRowViews.removeValue(forKey: key)
            }
            for model in next.research {
                let view = researchRowViews[model.key] ?? {
                    let cell = ResearchRowCellView(frame: .zero)
                    researchDocView.addSubview(cell)
                    researchRowViews[model.key] = cell
                    return cell
                }()
                configureResearchCell(view, for: model)
            }
        }

        // 更新固定置顶头与置顶行
        if previous == nil || oldPinned.isEmpty != next.pinned.isEmpty || oldCollapsed != next.pinsCollapsed {
            pinnedHeaderView.configure(title: "置顶", collapsed: next.pinsCollapsed) { [weak self] in
                self?.pins.collapsed.toggle()
            }
        }
        if previous == nil || oldPinned != next.pinned || oldCollapsed != next.pinsCollapsed {
            let nextPinnedKeys = Set(next.pinned.map(\.key))
            for (key, view) in pinnedRowViews where !nextPinnedKeys.contains(key) {
                view.removeFromSuperview()
                pinnedRowViews.removeValue(forKey: key)
            }
            for model in next.pinned {
                let view = pinnedRowViews[model.key] ?? {
                    let cell = SideChatRowCellView(frame: .zero)
                    pinnedDocView.addSubview(cell)
                    pinnedRowViews[model.key] = cell
                    return cell
                }()
                configureSideChatCell(view, for: model)
            }
        }

        // 更新可滚动「侧聊」列表
        let sameScrollStructure = oldScrollRows.count == next.scrollRows.count
            && zip(oldScrollRows, next.scrollRows).allSatisfy { $0.rowID == $1.rowID }
        scrollRows = next.scrollRows

        if sameScrollStructure {
            for idx in next.scrollRows.indices where oldScrollRows[idx] != next.scrollRows[idx] {
                if let cell = tableView.view(atColumn: 0, row: idx, makeIfNecessary: false) {
                    configureScrollCell(cell, for: next.scrollRows[idx])
                }
            }
        } else {
            tableView.reloadData()
        }

        if layoutAffected {
            needsLayout = true
        }

        // 若改名行跨区迁移或触发了 reloadData，恢复编辑文本与选区。
        if let saved = preservedRename {
            let nowInPinned = !next.pinsCollapsed && next.pinned.contains(where: { $0.key == saved.key })
            if nowInPinned, !renameWasInPinned, let cell = pinnedRowViews[saved.key] {
                cell.restoreRenameDraft(text: saved.text, selection: saved.selection)
            } else if !nowInPinned, (!sameScrollStructure || renameWasInPinned),
                      let newIdx = next.scrollRows.firstIndex(where: { $0.rowID == saved.key }),
                      let cell = tableView.view(atColumn: 0, row: newIdx, makeIfNecessary: false) as? SideChatRowCellView {
                cell.restoreRenameDraft(text: saved.text, selection: saved.selection)
            }
        }
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        scrollRows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row >= 0, row < scrollRows.count else { return DesktopSidebar.childHeight }
        let trailingGap: CGFloat = row + 1 < scrollRows.count ? Self.rowSpacing : 0
        return DesktopSidebar.childHeight + trailingGap
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < scrollRows.count else { return nil }
        let model = scrollRows[row]
        let view: NSView
        switch model {
        case .sideChat:
            let cell = (tableView.makeView(withIdentifier: Self.sideChatCellID, owner: self) as? SideChatRowCellView)
                ?? {
                    let v = SideChatRowCellView(frame: .zero)
                    v.identifier = Self.sideChatCellID
                    return v
                }()
            view = cell
        case .showMore:
            let cell = (tableView.makeView(withIdentifier: Self.showMoreCellID, owner: self) as? ShowMoreCellView)
                ?? {
                    let v = ShowMoreCellView(frame: .zero)
                    v.identifier = Self.showMoreCellID
                    return v
                }()
            view = cell
        }
        configureScrollCell(view, for: model)
        return view
    }

    private func configureTicketCell(_ cell: TicketRowCellView, for model: TicketRowModel) {
        cell.configure(
            title: model.title,
            stage: model.stage,
            selected: model.selected,
            menuOpen: model.menuOpen,
            onSelect: { [weak self] in
                guard let self else { return }
                self.navigation.page = .session
                self.surface.showTicket(model.id)
            },
            onMenu: { [weak self] anchor in
                self?.presentTicketMenu(ticketID: model.id, at: anchor)
            },
            rootCoordinateView: rootCoordinateView ?? superview?.superview
        )
    }

    private func configureResearchCell(_ cell: ResearchRowCellView, for model: ResearchRowModel) {
        cell.configure(
            title: model.title,
            stageTag: model.stageTag,
            dotState: model.dotState,
            time: model.time,
            light: model.light,
            selected: model.selected,
            menuOpen: model.menuOpen,
            onSelect: { [weak self] in
                guard let self, let chat = self.researchChatByKey[model.key] else { return }
                self.selectChat(chat)
            },
            onMenu: { [weak self] anchor in
                self?.presentResearchMenu(key: model.key, at: anchor)
            },
            rootCoordinateView: rootCoordinateView ?? superview?.superview
        )
    }

    private func configureSideChatCell(_ cell: SideChatRowCellView, for model: SideChatRowModel) {
        let chat = model.isOpen ? openChatByKey[model.key] : nil
        let entry = model.isOpen ? nil : closedEntryByKey[model.key]
        let item = SideChatItem(key: model.key, title: model.title, time: model.time, light: model.light,
                                threadID: model.threadID, chat: chat, isIncognito: model.isIncognito)
        cell.configure(
            item: item,
            selected: model.selected,
            menuOpen: model.menuOpen,
            renaming: model.renaming,
            onSelect: { [weak self] in
                guard let self else { return }
                if let chat {
                    self.selectChat(chat)
                } else if let entry {
                    self.navigation.page = .session
                    self.surface.revealSession(threadID: entry.id)
                }
            },
            onMenu: { [weak self] anchor in
                self?.presentSideChatMenu(item, at: anchor)
            },
            onRenameCommit: { [weak self] raw in
                guard let self else { return }
                if self.renamingKey == model.key { self.renamingKey = nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed != model.title {
                    self.center.renameSideChat(threadID: item.threadID, open: item.chat, to: trimmed)
                    if let tid = item.threadID { self.services.sideChats.retitle(tid, trimmed) }
                }
                self.syncNow(checkClosedSides: false)
            },
            onRenameCancel: { [weak self] in
                guard let self else { return }
                if self.renamingKey == model.key {
                    self.renamingKey = nil
                    self.syncNow(checkClosedSides: false)
                }
            },
            rootCoordinateView: rootCoordinateView ?? superview?.superview
        )
    }

    private func configureScrollCell(_ view: NSView, for model: ScrollRow) {
        switch model {
        case .sideChat(let sideModel):
            guard let cell = view as? SideChatRowCellView else { return }
            configureSideChatCell(cell, for: sideModel)

        case .showMore(let count):
            guard let cell = view as? ShowMoreCellView else { return }
            cell.configure(count: count) { [weak self] in
                guard let self else { return }
                self.sideChatLimit = self.lastShownSideChatCount + Self.sideChatPageSize
                self.syncNow(checkClosedSides: false)
            }
        }
    }

    // MARK: - 动作与菜单

    private func selectChat(_ chat: ChatSession) {
        navigation.page = .session
        surface.switchTo(chat)
        // 从首页点回本来就选中的那条：切换不发生，也算看过。
        surface.noteActivityInSelected()
    }

    private func newSideChat() {
        navigation.page = .session
        surface.newConversation()
    }

    private func confirmResetMain() {
        navigation.confirm = ConfirmRequest(
            title: "重置主会话？",
            message: "主会话会清空，从下一条消息重新开始。旧对话仍能在搜索里找到并恢复。",
            confirmTitle: "重置") { [center] in center.resetMainSession() }
    }

    private func confirmDelete(_ item: SideChatItem) {
        navigation.rowMenu = nil
        navigation.confirm = ConfirmRequest(
            title: "删除这个侧聊？",
            message: "「\(item.title)」的会话记录会从磁盘删掉，删了不能恢复。只想让它不在列表里，用归档。",
            confirmTitle: "删除") { [weak self] in
                guard let self else { return }
                if let id = item.threadID { self.services.sideChats.remove(id) }
                self.center.deleteSideChat(threadID: item.threadID, open: item.chat)
            }
    }

    private func presentTicketMenu(ticketID: String, at anchor: CGRect) {
        let items = [
            DeskMenuItem(title: "在灵动岛中打开", icon: "rectangle.topthird.inset.filled") { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    if let chat = await self.center.ensureBotChat(ticketID) {
                        self.openInIsland(chat)
                    }
                }
            },
            DeskMenuItem(title: "结束这张工单", icon: "checkmark.circle", destructive: true,
                         separatorBefore: true) { [weak self] in
                guard let self else { return }
                let stop = { self.center.endTicket(ticketID, outcome: .stopped, by: .person) }
                if let chat = self.center.botCluster.chat(ticketID) {
                    self.center.confirmStoppingBackground(chat, verb: "叫停工单", then: stop)
                } else {
                    stop()
                }
            },
        ]
        navigation.rowMenu = DeskMenuRequest(id: "ticket:" + ticketID, anchor: anchor, items: items, align: .trailing)
    }

    private func presentResearchMenu(key: String, at anchor: CGRect) {
        guard let chat = researchChatByKey[key] else { return }
        let items = [
            DeskMenuItem(title: "在灵动岛中打开", icon: "rectangle.topthird.inset.filled") { [weak self] in
                self?.openInIsland(chat)
            },
            DeskMenuItem(title: "关闭科研会话", icon: "xmark.circle", destructive: true,
                         separatorBefore: true) { [weak self] in
                guard let self else { return }
                self.center.confirmStoppingBackground(chat, verb: "关闭科研会话") { [weak self] in
                    self?.center.closeSession(chat)
                }
            },
        ]
        navigation.rowMenu = DeskMenuRequest(id: key, anchor: anchor, items: items, align: .trailing)
    }

    private func presentSideChatMenu(_ item: SideChatItem, at anchor: CGRect) {
        var items = [DeskMenuItem(title: "重命名", icon: "pencil") { [weak self] in
            guard let self else { return }
            self.renamingKey = item.key
            self.syncNow(checkClosedSides: false)
        }]
        if let id = item.threadID {
            items.append(pins.contains(id)
                ? DeskMenuItem(title: "取消置顶", icon: "pin.slash") { [weak self] in self?.pins.unpin(id) }
                : DeskMenuItem(title: "置顶", icon: "pin") { [weak self] in self?.pins.pin(id) })
        }
        items += [
            DeskMenuItem(title: "归档", icon: "archivebox", separatorBefore: true) { [weak self] in
                self?.center.archiveSideChat(threadID: item.threadID, open: item.chat)
            },
            DeskMenuItem(title: "删除", icon: "trash", destructive: true) { [weak self] in
                self?.confirmDelete(item)
            },
        ]
        navigation.rowMenu = DeskMenuRequest(id: item.key, anchor: anchor, items: items, align: .trailing)
    }

    static func relativeTime(_ date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "\(Int(seconds / 3600)) 小时" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    static func ticketDot(_ stage: TicketStage) -> SessionDotState {
        switch stage {
        case .working, .queued: return .running
        case .needsAnswer, .needsBlocked, .needsFailed: return .waiting
        case .idle, .ended: return .idle
        }
    }

    /// 供测试验证主会话置顶、科研区位置、置顶区与侧聊滚动区的几何隔离及单行标题对齐。
    var mainRowFrameForTesting: NSRect { mainRow.frame }
    var researchHeaderFrameForTesting: NSRect { researchHeaderView.isHidden ? .zero : researchHeaderView.frame }
    var researchAreaFrameForTesting: NSRect { researchScrollView.isHidden ? .zero : researchScrollView.frame }
    var researchRowFramesForTesting: [String: NSRect] {
        researchRowViews.mapValues { $0.convert($0.bounds, to: self) }
    }
    var researchRowStatesForTesting: [String: (stageTag: String, dotState: SessionDotState)] {
        Dictionary(uniqueKeysWithValues: fixedResearch.map { ($0.key, ($0.stageTag, $0.dotState)) })
    }
    var scrollAreaFrameForTesting: NSRect { scrollView.frame }
    var pinnedHeaderFrameForTesting: NSRect { pinnedHeaderView.isHidden ? .zero : pinnedHeaderView.frame }
    var pinnedAreaFrameForTesting: NSRect { pinnedScrollView.isHidden ? .zero : pinnedScrollView.frame }
    var sideChatHeaderFrameForTesting: NSRect { sideChatHeaderView.isHidden ? .zero : sideChatHeaderView.frame }
    var scrollableRowCountForTesting: Int { scrollRows.count }
    var pinnedRowCountForTesting: Int { fixedPinned.count }
    var pinnedRowFramesForTesting: [String: NSRect] {
        pinnedRowViews.mapValues { $0.convert($0.bounds, to: self) }
    }
    func scrollableTitleFramesForTesting() -> [(key: String, titleFrame: NSRect, timeFrame: NSRect)] {
        var result: [(String, NSRect, NSRect)] = []
        for idx in scrollRows.indices {
            guard case .sideChat(let model) = scrollRows[idx],
                  let cell = tableView.view(atColumn: 0, row: idx, makeIfNecessary: true) as? SideChatRowCellView else {
                continue
            }
            cell.layoutSubtreeIfNeeded()
            result.append((model.key, cell.titleFrameForTesting, cell.timeFrameForTesting))
        }
        return result
    }
    func scrollableIncognitoKeysForTesting() -> Set<String> {
        var keys: Set<String> = []
        for idx in scrollRows.indices {
            guard case .sideChat(let model) = scrollRows[idx],
                  let cell = tableView.view(atColumn: 0, row: idx, makeIfNecessary: true) as? SideChatRowCellView else {
                continue
            }
            if cell.isIncognitoBadgeVisibleForTesting { keys.insert(model.key) }
        }
        return keys
    }

    /// 将含换行的原始标题压平为单行，避免多行高度撑歪或提前截断。
    static func singleLineTitle(_ raw: String) -> String {
        guard raw.rangeOfCharacter(from: .newlines) != nil else { return raw }
        return raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - 固定工单容器、置顶容器与侧聊列表容器

@MainActor
private final class SidebarTicketsContainerNSView: FlippedNSView {
    var rowCount = 0 {
        didSet { if rowCount != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard rowCount > 0, bounds.height > 4 else { return }
        SidebarInk.guideLine.setFill()
        NSRect(x: DesktopSidebar.guideX, y: 2, width: 1, height: bounds.height - 4).fill()
    }
}

@MainActor
private final class SidebarPinnedScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        backgroundColor = .clear
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = false
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func scrollWheel(with event: NSEvent) {
        guard let doc = documentView, doc.frame.height > contentView.bounds.height + 0.5 else { return }
        super.scrollWheel(with: event)
    }
}

private final class SidebarTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

// MARK: - 原生状态点（GPU CALayer 呼吸与慢闪，隐藏即停）

@MainActor
private final class SidebarDotNSView: WaiAnimatedNSView {
    private var state: SessionDotState
    private var dotSize: CGFloat
    private let dotLayer = CALayer()
    private var activeAnimState: SessionDotState?

    init(state: SessionDotState = .idle, size: CGFloat = 7) {
        self.state = state
        self.dotSize = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        dotLayer.masksToBounds = false
        dotLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        dotLayer.position = CGPoint(x: size / 2, y: size / 2)
        layer?.addSublayer(dotLayer)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(state: SessionDotState, size: CGFloat) {
        guard state != self.state || size != self.dotSize else { return }
        self.state = state
        self.dotSize = size
        applyAppearance()
        syncAnimation()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.bounds = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.cornerRadius = dotSize / 2
        if state != .idle && state != .dormant {
            dotLayer.shadowPath = CGPath(ellipseIn: dotLayer.bounds, transform: nil)
        }
        CATransaction.commit()
    }

    override func visibilityDidChange() {
        syncAnimation()
    }

    private func applyAppearance() {
        let quiet = state == .idle || state == .dormant
        let color = quiet ? WaiNSInk.mute.withAlphaComponent(0.34) : WaiNSInk.of(state)
        let rect = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.bounds = rect
        dotLayer.cornerRadius = dotSize / 2
        if state == .dormant {
            dotLayer.backgroundColor = NSColor.clear.cgColor
            dotLayer.borderColor = color.cgColor
            dotLayer.borderWidth = 1
        } else {
            dotLayer.backgroundColor = color.cgColor
            dotLayer.borderColor = nil
            dotLayer.borderWidth = 0
        }
        if quiet {
            dotLayer.shadowOpacity = 0
            dotLayer.shadowPath = nil
        } else {
            dotLayer.shadowColor = color.cgColor
            dotLayer.shadowOpacity = 0.7
            dotLayer.shadowRadius = dotSize * 0.45
            dotLayer.shadowOffset = .zero
            dotLayer.shadowPath = CGPath(ellipseIn: rect, transform: nil)
        }
        CATransaction.commit()
    }

    private func syncAnimation() {
        let shouldAnimate = (state == .running || state == .waiting)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && isEffectivelyVisible
        guard shouldAnimate else {
            if activeAnimState != nil {
                dotLayer.removeAnimation(forKey: "pulse")
                activeAnimState = nil
            }
            return
        }
        if activeAnimState == state, dotLayer.animation(forKey: "pulse") != nil { return }
        dotLayer.removeAnimation(forKey: "pulse")
        activeAnimState = state

        if state == .running {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.72
            scale.toValue = 1.0
            scale.duration = 0.9

            let alpha = CABasicAnimation(keyPath: "opacity")
            alpha.fromValue = 0.55
            alpha.toValue = 1.0
            alpha.duration = 0.9

            let group = CAAnimationGroup()
            group.animations = [scale, alpha]
            group.duration = 0.9
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.isRemovedOnCompletion = false
            dotLayer.add(group, forKey: "pulse")
        } else {
            let alpha = CABasicAnimation(keyPath: "opacity")
            alpha.fromValue = 0.3
            alpha.toValue = 1.0
            alpha.duration = 0.6
            alpha.autoreverses = true
            alpha.repeatCount = .infinity
            alpha.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            alpha.isRemovedOnCompletion = false
            dotLayer.add(alpha, forKey: "pulse")
        }
    }
}

// MARK: - 通用交互行基类

@MainActor
private class SidebarInteractiveRowNSView: FlippedNSView {
    let pillLayer = CALayer()
    private let accentBarLayer = CALayer()
    var onSelect: (() -> Void)?
    var isRowSelected = false {
        didSet { if isRowSelected != oldValue { updatePillFill() } }
    }
    var isHovering = false {
        didSet { if isHovering != oldValue { hoverDidChange() } }
    }
    var isPressed = false
    var helpText: String? {
        didSet {
            guard helpText != oldValue else { return }
            if let text = helpText, !text.isEmpty {
                WaiTooltip.shared.updateText(token: tooltipToken, text: text)
            } else {
                WaiTooltip.shared.cancel(token: tooltipToken)
            }
        }
    }

    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        pillLayer.cornerRadius = 8
        pillLayer.cornerCurve = .continuous
        layer?.addSublayer(pillLayer)
        accentBarLayer.cornerRadius = 1
        accentBarLayer.isHidden = true
        layer?.addSublayer(accentBarLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePillFill() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 供子类覆写悬停底与命中区矩形。
    var pillFrame: NSRect { bounds }
    var interactiveEnabled: Bool { true }

    func hoverDidChange() {
        updatePillFill()
    }

    func themedSelectionColor() -> NSColor {
        let theme = ThemeStore.shared.active
        return theme.isDefault ? DeskNSInk.selection : theme.tokens.sidebarSelection.nsColor
    }

    func syncSelectionAccentBar(active: Bool) {
        let theme = ThemeStore.shared.active
        let show = active && !theme.isDefault
        accentBarLayer.isHidden = !show
        if show {
            accentBarLayer.backgroundColor = theme.tokens.accent.cgColor
        }
    }

    func updatePillFill() {
        let color: NSColor = isRowSelected ? themedSelectionColor() : (isHovering ? DeskNSInk.hover : .clear)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.backgroundColor = color.cgColor
        syncSelectionAccentBar(active: isRowSelected)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let pill = pillFrame
        let barH: CGFloat = min(18, max(8, pill.height - 10))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.frame = pill
        accentBarLayer.frame = NSRect(x: pill.minX + 2, y: pill.midY - barH / 2, width: 2, height: barH)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if isHovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            isHovering = false
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard interactiveEnabled, !WaiHoverGate.isSuppressed else { return }
        isHovering = true
        if let text = helpText, !text.isEmpty {
            WaiTooltip.shared.schedule(token: tooltipToken, text: text) { [weak self] in
                guard let self else { return nil }
                return WaiTooltipAnchorView.screenAnchor(for: self)
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    private func reconcileHover() {
        let inside = interactiveEnabled && !WaiHoverGate.isSuppressed && isPointerInsideHit
        if isHovering != inside { isHovering = inside }
        if !inside { WaiTooltip.shared.cancel(token: tooltipToken) }
    }

    override func mouseDown(with event: NSEvent) {
        guard interactiveEnabled else { return }
        WaiTooltip.shared.cancel(token: tooltipToken)
        let local = convert(event.locationInWindow, from: nil)
        guard pillFrame.contains(local) else { return }
        isPressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard interactiveEnabled, isPressed else { return }
        let local = convert(event.locationInWindow, from: nil)
        isPressed = pillFrame.contains(local)
    }

    override func mouseUp(with event: NSEvent) {
        guard interactiveEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        let inside = pillFrame.contains(local)
        let shouldFire = isPressed && inside
        isPressed = false
        isHovering = inside && !WaiHoverGate.isSuppressed
        if shouldFire { onSelect?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            isHovering = false
            isPressed = false
            WaiTooltip.shared.cancel(token: tooltipToken)
        } else {
            WaiHoverGate.register(self) { [weak self] in self?.reconcileHover() }
        }
    }

    func resetForReuse() {
        isHovering = false
        isPressed = false
        WaiTooltip.shared.cancel(token: tooltipToken)
    }
}

// MARK: - 一级导航行与底栏设置行

@MainActor
private final class SidebarNavRowNSView: SidebarInteractiveRowNSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badgeLabel: NSTextField?

    init(symbol: String, title: String, tint: NSColor = SidebarInk.primary, showsBadge: Bool = false) {
        self.badgeLabel = showsBadge ? NSTextField(labelWithString: "") : nil
        super.init(frame: .zero)

        iconView.image = waiSymbolImage(symbol, pointSize: 15, weight: .regular)
        iconView.contentTintColor = tint
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: DesktopSidebar.rowFont)
        titleLabel.textColor = tint
        titleLabel.configureSingleLine()
        addSubview(titleLabel)

        if let badgeLabel {
            badgeLabel.font = .systemFont(ofSize: 11)
            badgeLabel.textColor = WaiNSInk.waiting
            badgeLabel.alignment = .right
            badgeLabel.configureSingleLine()
            badgeLabel.isHidden = true
            addSubview(badgeLabel)
        }

        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(selected: Bool, badgeText: String?) {
        isRowSelected = selected
        guard let badgeLabel else { return }
        let next = badgeText ?? ""
        let hidden = next.isEmpty
        if badgeLabel.stringValue != next || badgeLabel.isHidden != hidden {
            badgeLabel.stringValue = next
            badgeLabel.isHidden = hidden
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let leading: CGFloat = 10
        let trailing: CGFloat = 10
        let iconW: CGFloat = 18
        iconView.frame = NSRect(x: leading, y: 0, width: iconW, height: h)

        var rightEdge = bounds.width - trailing
        if let badgeLabel, !badgeLabel.isHidden {
            let bw = badgeLabel.fittedWidth
            let bh = badgeLabel.fittedHeight
            badgeLabel.frame = NSRect(x: max(leading + iconW + 12, rightEdge - bw),
                                      y: floor((h - bh) / 2), width: bw, height: bh)
            rightEdge = badgeLabel.frame.minX - 4
        }

        let titleX = leading + iconW + 8
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - th) / 2),
                                  width: max(0, rightEdge - titleX), height: th)
    }
}

// MARK: - 主会话行（像素精灵 + 状态点 + 吸收闪光 + 右键菜单）

@MainActor
private final class MainSessionRowNSView: SidebarInteractiveRowNSView, ContextMenuHandling {
    private let glowLayer = CALayer()
    private let logoView = PixelLogoNSView(state: .idle, size: 17)
    private let titleLabel = NSTextField(labelWithString: "主会话")
    private let dotView = SidebarDotNSView(state: .idle, size: 7)
    var menuProvider: (() -> [DeskMenuItem])?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        glowLayer.cornerRadius = 9
        glowLayer.cornerCurve = .continuous
        glowLayer.backgroundColor = WaiNSInk.waiting.cgColor
        glowLayer.opacity = 0
        layer?.insertSublayer(glowLayer, below: pillLayer)

        titleLabel.font = .systemFont(ofSize: DesktopSidebar.rowFont, weight: .semibold)
        titleLabel.textColor = SidebarInk.primary
        titleLabel.configureSingleLine()

        addSubview(logoView)
        addSubview(titleLabel)
        addSubview(dotView)
        setAccessibilityLabel("主会话")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(selected: Bool, dotState: SessionDotState) {
        isRowSelected = selected
        logoView.state = dotState
        dotView.configure(state: dotState, size: 7)
    }

    /// 首页条目飞入主会话时闪亮并轻弹回。
    func playAbsorbPulse() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              window != nil, !isHiddenOrHasHiddenAncestor else { return }

        glowLayer.removeAnimation(forKey: "absorbGlow")
        let glow = CAKeyframeAnimation(keyPath: "opacity")
        glow.values = [0.0, 0.32, 0.0]
        glow.keyTimes = [0.0, 0.167, 1.0]
        glow.timingFunctions = [
            CAMediaTimingFunction(name: .linear),
            CAMediaTimingFunction(name: .easeOut),
        ]
        glow.duration = 0.72
        glowLayer.add(glow, forKey: "absorbGlow")

        guard let hostLayer = layer else { return }
        hostLayer.removeAnimation(forKey: "absorbScale")
        let cx = bounds.midX
        let cy = bounds.midY
        func centeredScale(_ s: CGFloat) -> CATransform3D {
            var t = CATransform3DMakeTranslation(cx, cy, 0)
            t = CATransform3DScale(t, s, s, 1)
            return CATransform3DTranslate(t, -cx, -cy, 0)
        }
        let scale = CAKeyframeAnimation(keyPath: "transform")
        scale.values = [
            NSValue(caTransform3D: CATransform3DIdentity),
            NSValue(caTransform3D: centeredScale(1.06)),
            NSValue(caTransform3D: centeredScale(0.992)),
            NSValue(caTransform3D: CATransform3DIdentity),
        ]
        scale.keyTimes = [0.0, 0.30, 0.75, 1.0]
        scale.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeOut),
        ]
        scale.duration = 0.54
        hostLayer.add(scale, forKey: "absorbScale")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.frame = bounds
        CATransaction.commit()

        let h = bounds.height
        let leading: CGFloat = 10
        let trailing: CGFloat = 10
        let logoSlotW: CGFloat = 18
        let logoSize: CGFloat = 17
        logoView.frame = NSRect(x: leading + floor((logoSlotW - logoSize) / 2),
                                y: floor((h - logoSize) / 2), width: logoSize, height: logoSize)

        let dotSize: CGFloat = 7
        let dotX = bounds.width - trailing - dotSize
        dotView.frame = NSRect(x: dotX, y: floor((h - dotSize) / 2), width: dotSize, height: dotSize)

        let titleX = leading + logoSlotW + 8
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - th) / 2),
                                  width: max(0, dotX - 4 - titleX), height: th)
    }

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        let items = menuProvider?() ?? []
        guard !items.isEmpty else { return false }
        let screen = window.convertPoint(toScreen: locationInWindow)
        FloatingMenu.present(items, anchor: NSRect(origin: screen, size: .zero), host: window,
                             placement: FloatingMenu.Placement(align: .trailing))
        return true
    }
}

// MARK: - 行右侧「…」按钮

@MainActor
private final class SidebarMoreButtonNSView: FlippedNSView {
    static let side: CGFloat = 22

    var isMenuOpen = false {
        didSet { if isMenuOpen != oldValue { updateAppearance() } }
    }
    var onClick: (() -> Void)?

    private let iconView = NSImageView()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        iconView.image = waiSymbolImage("ellipsis", pointSize: 12, weight: .semibold)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("更多操作")
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        iconView.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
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

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside {
            pressed = inside
            updateAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if fire { onClick?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
            pressed = false
            updateAppearance()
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

    func resetForReuse() {
        hovering = false
        pressed = false
        updateAppearance()
    }

    private func updateAppearance() {
        let hot = hovering || isMenuOpen || pressed
        iconView.contentTintColor = hot ? SidebarInk.moreHot : SidebarInk.moreRest
        layer?.backgroundColor = (hot ? DeskNSInk.selection : NSColor.clear).cgColor
    }
}

// MARK: - 工单行（缩进挂在引导线右侧）

@MainActor
private final class TicketRowCellView: SidebarInteractiveRowNSView, ContextMenuHandling {
    private static let indent = DesktopSidebar.guideX + 6

    private let dotView = SidebarDotNSView(state: .idle, size: 6)
    private let titleLabel = NSTextField(labelWithString: "")
    private let stageLabel = NSTextField(labelWithString: "")
    private let moreButton = SidebarMoreButtonNSView(frame: .zero)
    private var menuOpen = false
    private var stageNeedsYou = false
    private var onMenu: ((CGRect) -> Void)?
    private weak var rootCoordinateView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.font = .systemFont(ofSize: DesktopSidebar.childFont)
        titleLabel.textColor = SidebarInk.ticketTitle
        titleLabel.configureSingleLine()

        stageLabel.font = .systemFont(ofSize: 11)
        stageLabel.textColor = WaiNSInk.waiting
        stageLabel.alignment = .right
        stageLabel.configureSingleLine()
        stageLabel.isHidden = true

        moreButton.isHidden = true
        moreButton.onClick = { [weak self] in
            guard let self, let root = self.rootCoordinateView else { return }
            let anchor = self.moreButton.convert(self.moreButton.bounds, to: root)
            self.onMenu?(anchor)
        }

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(stageLabel)
        addSubview(moreButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var pillFrame: NSRect {
        NSRect(x: Self.indent, y: 0, width: max(0, bounds.width - Self.indent), height: DesktopSidebar.childHeight)
    }

    private var showsMore: Bool { isHovering || menuOpen }

    func configure(title: String, stage: TicketStage, selected: Bool, menuOpen: Bool,
                   onSelect: @escaping () -> Void, onMenu: @escaping (CGRect) -> Void,
                   rootCoordinateView: NSView?) {
        self.onSelect = onSelect
        self.onMenu = onMenu
        self.rootCoordinateView = rootCoordinateView
        self.menuOpen = menuOpen
        self.stageNeedsYou = stage.needsYou
        self.isRowSelected = selected

        dotView.configure(state: DesktopSidebarNSView.ticketDot(stage), size: 6)
        let displayTitle = DesktopSidebarNSView.singleLineTitle(title)
        if titleLabel.stringValue != displayTitle { titleLabel.stringValue = displayTitle }
        let stageText = stage.needsYou ? stage.label : ""
        if stageLabel.stringValue != stageText { stageLabel.stringValue = stageText }
        helpText = "工单「\(displayTitle)」，\(stage.label)"
        setAccessibilityLabel(displayTitle)
        syncTrailingVisibility()
        updatePillFill()
        needsLayout = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetForReuse()
        moreButton.resetForReuse()
        menuOpen = false
    }

    override func hoverDidChange() {
        syncTrailingVisibility()
        updatePillFill()
        needsLayout = true
    }

    override func updatePillFill() {
        let color: NSColor = isRowSelected ? themedSelectionColor() : (showsMore ? DeskNSInk.hover : .clear)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.backgroundColor = color.cgColor
        syncSelectionAccentBar(active: isRowSelected)
        CATransaction.commit()
    }

    private func syncTrailingVisibility() {
        let show = showsMore
        moreButton.isHidden = !show
        moreButton.isMenuOpen = menuOpen
        stageLabel.isHidden = show || !stageNeedsYou
    }

    override func layout() {
        super.layout()
        let pill = pillFrame
        let h = pill.height
        let dotSize: CGFloat = 6
        let dotX = pill.minX + 10
        dotView.frame = NSRect(x: dotX, y: floor((h - dotSize) / 2), width: dotSize, height: dotSize)

        var rightEdge = pill.maxX - 10
        if showsMore {
            let side = SidebarMoreButtonNSView.side
            let bx = pill.maxX - 6 - side
            moreButton.frame = NSRect(x: bx, y: floor((h - side) / 2), width: side, height: side)
            rightEdge = bx - 4
        } else if !stageLabel.isHidden {
            let sw = stageLabel.fittedWidth
            let sh = stageLabel.fittedHeight
            stageLabel.frame = NSRect(x: max(dotX + dotSize + 12, rightEdge - sw),
                                      y: floor((h - sh) / 2), width: sw, height: sh)
            rightEdge = stageLabel.frame.minX - 4
        }

        let titleX = dotX + dotSize + 8
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - th) / 2),
                                  width: max(0, rightEdge - titleX), height: th)
    }

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        guard let root = rootCoordinateView else { return false }
        let pt = root.convert(locationInWindow, from: nil)
        onMenu?(CGRect(origin: pt, size: .zero))
        return true
    }
}

// MARK: - 科研会话行（Pantone 321 C / 318 C 图标 + 阶段标签 + 状态点）

@MainActor
private final class ResearchRowCellView: SidebarInteractiveRowNSView, ContextMenuHandling {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let dotView = SidebarDotNSView(state: .idle, size: 7)
    private var light: SessionDotState?
    private let moreButton = SidebarMoreButtonNSView(frame: .zero)
    private let researchAccentBar = CALayer()
    private var menuOpen = false
    private var onMenu: ((CGRect) -> Void)?
    private weak var rootCoordinateView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        researchAccentBar.cornerRadius = 1
        researchAccentBar.backgroundColor = ResearchInk.teal318.cgColor
        researchAccentBar.isHidden = true
        layer?.addSublayer(researchAccentBar)

        iconView.image = waiSymbolImage("flask", pointSize: 12.5, weight: .medium)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        titleLabel.font = .systemFont(ofSize: 13.5)
        titleLabel.textColor = SidebarInk.primary
        titleLabel.configureSingleLine()

        timeLabel.font = .systemFont(ofSize: 11)
        timeLabel.textColor = SidebarInk.secondary
        timeLabel.alignment = .right
        timeLabel.configureSingleLine()

        moreButton.isHidden = true
        moreButton.onClick = { [weak self] in
            guard let self, let root = self.rootCoordinateView else { return }
            let anchor = self.moreButton.convert(self.moreButton.bounds, to: root)
            self.onMenu?(anchor)
        }

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(timeLabel)
        addSubview(dotView)
        addSubview(moreButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var pillFrame: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width, height: DesktopSidebar.childHeight)
    }

    private var showsMore: Bool { isHovering || menuOpen }

    func configure(title: String, stageTag: String, dotState: SessionDotState, time: Date,
                   light: SessionDotState?, selected: Bool,
                   menuOpen: Bool, onSelect: @escaping () -> Void, onMenu: @escaping (CGRect) -> Void,
                   rootCoordinateView: NSView?) {
        self.onSelect = onSelect
        self.onMenu = onMenu
        self.rootCoordinateView = rootCoordinateView
        self.menuOpen = menuOpen
        self.isRowSelected = selected

        let displayTitle = DesktopSidebarNSView.singleLineTitle(title)
        if titleLabel.stringValue != displayTitle { titleLabel.stringValue = displayTitle }
        // 与侧聊同规则：运行、待处理、未读亮点，其余显示最近时间
        self.light = light
        if let light {
            dotView.configure(state: light, size: 7)
        } else {
            let rel = DesktopSidebarNSView.relativeTime(time)
            if timeLabel.stringValue != rel { timeLabel.stringValue = rel }
        }

        let isDormant = dotState == .dormant
        iconView.contentTintColor = selected
            ? ResearchInk.teal318
            : (isDormant ? ResearchInk.teal321.withAlphaComponent(0.65) : ResearchInk.teal321)
        titleLabel.textColor = (selected || !isDormant) ? SidebarInk.primary : SidebarInk.primary.withAlphaComponent(0.84)
        helpText = isDormant
            ? "科研会话「\(displayTitle)」· \(stageTag)（休眠，发消息后自动续跑）"
            : "科研会话「\(displayTitle)」· \(stageTag)"
        setAccessibilityLabel(displayTitle)
        syncTrailingVisibility()
        updatePillFill()
        needsLayout = true
    }

    func updateRelativeTime(_ date: Date, now: Date) {
        guard light == nil else { return }
        let next = DesktopSidebarNSView.relativeTime(date, now: now)
        if timeLabel.stringValue != next {
            timeLabel.stringValue = next
            needsLayout = true
        }
    }

    override func hoverDidChange() {
        syncTrailingVisibility()
        updatePillFill()
        needsLayout = true
    }

    override func updatePillFill() {
        let color: NSColor = isRowSelected ? ResearchInk.tint : (showsMore ? DeskNSInk.hover : .clear)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.backgroundColor = color.cgColor
        syncSelectionAccentBar(active: false)
        researchAccentBar.isHidden = !isRowSelected
        CATransaction.commit()
    }

    private func syncTrailingVisibility() {
        let show = showsMore
        moreButton.isHidden = !show
        moreButton.isMenuOpen = menuOpen
        dotView.isHidden = show || light == nil
        timeLabel.isHidden = show || light != nil
    }

    override func layout() {
        super.layout()
        let h = DesktopSidebar.childHeight
        let pill = pillFrame
        let barH: CGFloat = min(18, max(8, pill.height - 10))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        researchAccentBar.frame = NSRect(x: pill.minX + 2, y: pill.midY - barH / 2, width: 2, height: barH)
        CATransaction.commit()

        let iconX: CGFloat = 11
        let iconW: CGFloat = 16
        iconView.frame = NSRect(x: iconX, y: floor((h - 16) / 2), width: iconW, height: 16)

        var rightEdge = bounds.width - 8
        if showsMore {
            let side = SidebarMoreButtonNSView.side
            let bx = bounds.width - 6 - side
            moreButton.frame = NSRect(x: bx, y: floor((h - side) / 2), width: side, height: side)
            rightEdge = bx - 6
        } else if light != nil {
            let slot = SidebarMoreButtonNSView.side
            let dotSize: CGFloat = 7
            let slotX = bounds.width - 6 - slot
            dotView.frame = NSRect(x: slotX + floor((slot - dotSize) / 2),
                                   y: floor((h - dotSize) / 2), width: dotSize, height: dotSize)
            rightEdge = slotX - 8
        } else {
            let slot = SidebarMoreButtonNSView.side
            let tw = max(slot, timeLabel.fittedWidth)
            let th = timeLabel.fittedHeight
            let tx = max(iconX + iconW + 24, bounds.width - 6 - tw)
            timeLabel.frame = NSRect(x: tx, y: floor((h - th) / 2), width: tw, height: th)
            rightEdge = tx - 8
        }

        let titleX = iconX + iconW + 7
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - th) / 2),
                                  width: max(0, rightEdge - titleX), height: th)
    }

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        guard let root = rootCoordinateView else { return false }
        let pt = root.convert(locationInWindow, from: nil)
        onMenu?(CGRect(origin: pt, size: .zero))
        return true
    }
}

// MARK: - 侧聊行内重命名输入框（IME 安全、回车/失焦提交、Esc 取消）

@MainActor
private final class SideChatRenameFieldNSView: FlippedNSView, NSTextFieldDelegate {
    private let boxLayer = CALayer()
    private let textField = NSTextField()
    private var finished = false
    private var onCommit: ((String) -> Void)?
    private var onCancel: (() -> Void)?
    private nonisolated(unsafe) var outsideClickMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        boxLayer.cornerRadius = 6
        boxLayer.cornerCurve = .continuous
        boxLayer.backgroundColor = SidebarInk.renameFill.cgColor
        boxLayer.borderColor = WaiNSInk.running.cgColor
        boxLayer.borderWidth = 1.5
        layer?.addSublayer(boxLayer)

        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: 13.5)
        textField.textColor = SidebarInk.primary
        textField.usesSingleLineMode = true
        textField.cell?.wraps = false
        textField.cell?.isScrollable = true
        textField.delegate = self
        addSubview(textField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func begin(initial: String, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        finished = false
        self.onCommit = onCommit
        self.onCancel = onCancel
        textField.stringValue = initial
        installOutsideClickMonitor()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished, !self.isHidden, let window = self.window else { return }
            window.makeFirstResponder(self.textField)
            self.textField.currentEditor()?.selectAll(nil)
        }
    }

    func currentDraft() -> (text: String, selection: NSRange)? {
        guard !finished, !isHidden else { return nil }
        let range = textField.currentEditor()?.selectedRange ?? NSRange(location: textField.stringValue.utf16.count, length: 0)
        return (textField.stringValue, range)
    }

    func restoreDraft(text: String, selection: NSRange) {
        textField.stringValue = text
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished, !self.isHidden, let window = self.window else { return }
            window.makeFirstResponder(self.textField)
            self.textField.currentEditor()?.selectedRange = selection
        }
    }

    func endSilently() {
        finished = true
        removeOutsideClickMonitor()
    }

    override func layout() {
        super.layout()
        let boxRect = NSRect(x: 8, y: floor((DesktopSidebar.childHeight - 26) / 2),
                             width: max(0, bounds.width - 14), height: 26)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        boxLayer.frame = boxRect
        CATransaction.commit()

        let fh = textField.fittedHeight
        textField.frame = NSRect(x: boxRect.minX + 6, y: boxRect.minY + floor((boxRect.height - fh) / 2),
                                 width: max(0, boxRect.width - 12), height: fh)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeOutsideClickMonitor()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // 正在输入法组字时放行回车与 Esc，交由输入法处理。
        if textView.hasMarkedText() { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finish(commit: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finish(commit: false)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        finish(commit: true)
    }

    private func finish(commit: Bool) {
        guard !finished else { return }
        finished = true
        removeOutsideClickMonitor()
        let text = textField.stringValue
        if let window, let editor = window.firstResponder as? NSTextView, editor.delegate as AnyObject? === textField {
            window.makeFirstResponder(nil)
        }
        if commit {
            onCommit?(text)
        } else {
            onCancel?()
        }
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, !self.finished, !self.isHidden, let window = self.window, event.window === window else {
                return event
            }
            let pt = self.convert(event.locationInWindow, from: nil)
            if !self.boxLayer.frame.contains(pt) {
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }
}

// MARK: - 侧聊行

@MainActor
private final class SideChatRowCellView: SidebarInteractiveRowNSView, ContextMenuHandling {
    private let incognitoBadge = IncognitoHatBadgeNSView(size: 12)
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [4, 3], lineWidth: 1)
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let dotView = SidebarDotNSView(state: .idle, size: 7)
    private let moreButton = SidebarMoreButtonNSView(frame: .zero)
    private var renameField: SideChatRenameFieldNSView?

    private var itemKey = ""
    private var light: SessionDotState?
    private var isIncognito = false
    private var menuOpen = false
    private var renaming = false
    private var onMenu: ((CGRect) -> Void)?
    private weak var rootCoordinateView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        pillLayer.addSublayer(dashedBorder)

        titleLabel.font = .systemFont(ofSize: 13.5)
        titleLabel.textColor = SidebarInk.primary
        titleLabel.configureSingleLine()

        timeLabel.font = .systemFont(ofSize: 11)
        timeLabel.textColor = SidebarInk.secondary
        timeLabel.alignment = .right
        timeLabel.configureSingleLine()

        incognitoBadge.isHidden = true
        dotView.isHidden = true
        moreButton.isHidden = true
        moreButton.onClick = { [weak self] in
            guard let self, let root = self.rootCoordinateView else { return }
            let anchor = self.moreButton.convert(self.moreButton.bounds, to: root)
            self.onMenu?(anchor)
        }

        addSubview(incognitoBadge)
        addSubview(titleLabel)
        addSubview(timeLabel)
        addSubview(dotView)
        addSubview(moreButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var pillFrame: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width, height: DesktopSidebar.childHeight)
    }

    override var interactiveEnabled: Bool { !renaming }
    private var showsMore: Bool { !renaming && (isHovering || menuOpen) }

    func configure(item: SideChatItem, selected: Bool, menuOpen: Bool, renaming: Bool,
                   onSelect: @escaping () -> Void, onMenu: @escaping (CGRect) -> Void,
                   onRenameCommit: @escaping (String) -> Void, onRenameCancel: @escaping () -> Void,
                   rootCoordinateView: NSView?) {
        let keyChanged = itemKey != item.key
        let wasRenaming = self.renaming
        self.itemKey = item.key
        self.light = item.light
        self.isIncognito = item.isIncognito
        self.menuOpen = menuOpen
        self.renaming = renaming
        self.onSelect = onSelect
        self.onMenu = onMenu
        self.rootCoordinateView = rootCoordinateView
        self.isRowSelected = selected

        let displayTitle = DesktopSidebarNSView.singleLineTitle(item.title)
        if titleLabel.stringValue != displayTitle { titleLabel.stringValue = displayTitle }
        if let light = item.light {
            dotView.configure(state: light, size: 7)
        } else {
            let rel = DesktopSidebarNSView.relativeTime(item.time)
            if timeLabel.stringValue != rel { timeLabel.stringValue = rel }
        }
        setAccessibilityLabel(displayTitle)

        if renaming {
            let field = renameField ?? {
                let f = SideChatRenameFieldNSView(frame: .zero)
                addSubview(f)
                renameField = f
                return f
            }()
            field.isHidden = false
            if !wasRenaming || keyChanged {
                field.begin(initial: displayTitle, onCommit: onRenameCommit, onCancel: onRenameCancel)
            }
        } else if let field = renameField, !field.isHidden {
            field.endSilently()
            field.isHidden = true
        }

        syncSubtreeVisibility()
        updatePillFill()
        needsLayout = true
    }

    func updateRelativeTime(_ date: Date, now: Date) {
        guard !renaming, light == nil else { return }
        let next = DesktopSidebarNSView.relativeTime(date, now: now)
        if timeLabel.stringValue != next {
            timeLabel.stringValue = next
            needsLayout = true
        }
    }

    func activeRenameDraft() -> (text: String, selection: NSRange)? {
        renameField?.currentDraft()
    }

    func restoreRenameDraft(text: String, selection: NSRange) {
        renameField?.restoreDraft(text: text, selection: selection)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetForReuse()
        moreButton.resetForReuse()
        renameField?.endSilently()
        renameField?.isHidden = true
        isIncognito = false
        renaming = false
        menuOpen = false
        itemKey = ""
    }

    override func hoverDidChange() {
        syncSubtreeVisibility()
        updatePillFill()
        needsLayout = true
    }

    override func updatePillFill() {
        let color: NSColor
        if renaming {
            color = .clear
        } else if isIncognito {
            color = isRowSelected ? IncognitoInk.sidebarSelectedFill : (showsMore ? DeskNSInk.hover : .clear)
        } else if isRowSelected {
            color = themedSelectionColor()
        } else if showsMore {
            color = DeskNSInk.hover
        } else {
            color = .clear
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.backgroundColor = color.cgColor
        syncSelectionAccentBar(active: isRowSelected && !renaming && !isIncognito)
        CATransaction.commit()
        DashedBorderHelper.sync(
            dashedBorder, in: pillLayer.bounds, cornerRadius: 8,
            color: isRowSelected ? IncognitoInk.sidebarSelectedBorder : IncognitoInk.sidebarIdleBorder,
            visible: isIncognito && !renaming
        )
    }

    private func syncSubtreeVisibility() {
        if renaming {
            incognitoBadge.isHidden = true
            titleLabel.isHidden = true
            timeLabel.isHidden = true
            dotView.isHidden = true
            moreButton.isHidden = true
            return
        }
        incognitoBadge.isHidden = !isIncognito
        titleLabel.isHidden = false
        let showMore = showsMore
        moreButton.isHidden = !showMore
        moreButton.isMenuOpen = menuOpen
        dotView.isHidden = showMore || light == nil
        timeLabel.isHidden = showMore || light != nil
    }

    override func layout() {
        super.layout()
        let h = DesktopSidebar.childHeight
        DashedBorderHelper.sync(
            dashedBorder, in: pillLayer.bounds, cornerRadius: 8,
            color: isRowSelected ? IncognitoInk.sidebarSelectedBorder : IncognitoInk.sidebarIdleBorder,
            visible: isIncognito && !renaming
        )
        if let field = renameField, !field.isHidden {
            field.frame = NSRect(x: 0, y: 0, width: bounds.width, height: h)
        }
        guard !renaming else { return }

        let titleLeading: CGFloat
        if isIncognito {
            incognitoBadge.frame = NSRect(x: 12, y: floor((h - 12) / 2), width: 12, height: 12)
            titleLeading = 12 + 12 + 7
        } else {
            titleLeading = 14
        }
        let trailing: CGFloat = 6
        let slot = SidebarMoreButtonNSView.side
        var rightEdge = bounds.width - trailing

        if showsMore {
            let bx = rightEdge - slot
            moreButton.frame = NSRect(x: bx, y: floor((h - slot) / 2), width: slot, height: slot)
            rightEdge = bx - 8
        } else if light != nil {
            let dotSize: CGFloat = 7
            let slotX = rightEdge - slot
            dotView.frame = NSRect(x: slotX + floor((slot - dotSize) / 2),
                                   y: floor((h - dotSize) / 2), width: dotSize, height: dotSize)
            rightEdge = slotX - 8
        } else {
            let tw = max(slot, timeLabel.fittedWidth)
            let th = timeLabel.fittedHeight
            let tx = max(titleLeading + 24, rightEdge - tw)
            timeLabel.frame = NSRect(x: tx, y: floor((h - th) / 2), width: tw, height: th)
            rightEdge = tx - 8
        }

        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleLeading, y: floor((h - th) / 2),
                                  width: max(0, rightEdge - titleLeading), height: th)
    }

    var titleFrameForTesting: NSRect { titleLabel.frame }
    var timeFrameForTesting: NSRect { timeLabel.frame }
    var isIncognitoBadgeVisibleForTesting: Bool { !incognitoBadge.isHidden }

    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool {
        guard !renaming, let root = rootCoordinateView else { return false }
        let pt = root.convert(locationInWindow, from: nil)
        onMenu?(CGRect(origin: pt, size: .zero))
        return true
    }
}

// MARK: - 分组标题行（置顶 / 侧聊）

@MainActor
private final class SectionHeaderCellView: SidebarInteractiveRowNSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var collapsible = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.font = .systemFont(ofSize: 11.5)
        titleLabel.textColor = SidebarInk.secondary
        titleLabel.configureSingleLine()

        chevronView.contentTintColor = SidebarInk.secondary
        chevronView.imageScaling = .scaleNone
        chevronView.imageAlignment = .alignCenter
        chevronView.isHidden = true

        addSubview(titleLabel)
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var pillFrame: NSRect {
        NSRect(x: 0, y: 4, width: bounds.width, height: 26)
    }

    override var interactiveEnabled: Bool { collapsible }

    func configure(title: String, collapsed: Bool?, onToggle: @escaping () -> Void) {
        collapsible = collapsed != nil
        onSelect = collapsible ? onToggle : nil
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        if let collapsed {
            chevronView.isHidden = false
            chevronView.image = waiSymbolImage(collapsed ? "chevron.right" : "chevron.down",
                                               pointSize: 9, weight: .semibold)
            setAccessibilityRole(.button)
        } else {
            chevronView.isHidden = true
            setAccessibilityRole(.staticText)
        }
        setAccessibilityLabel(title)
        updatePillFill()
        needsLayout = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetForReuse()
    }

    override func layout() {
        super.layout()
        let rect = pillFrame
        let leading: CGFloat = 14
        let trailing: CGFloat = 10
        var rightEdge = rect.maxX - trailing
        if !chevronView.isHidden {
            let cw: CGFloat = 12
            chevronView.frame = NSRect(x: rightEdge - cw, y: rect.minY, width: cw, height: rect.height)
            rightEdge = chevronView.frame.minX - 6
        }
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: leading, y: rect.minY + floor((rect.height - th) / 2),
                                  width: max(0, rightEdge - leading), height: th)
    }
}

// MARK: - 「再显示 N 个」行

@MainActor
private final class ShowMoreCellView: SidebarInteractiveRowNSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.image = waiSymbolImage("chevron.down", pointSize: 9, weight: .semibold)
        iconView.contentTintColor = SidebarInk.secondary
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = SidebarInk.secondary
        titleLabel.configureSingleLine()

        addSubview(iconView)
        addSubview(titleLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var pillFrame: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width, height: DesktopSidebar.childHeight)
    }

    func configure(count: Int, onClick: @escaping () -> Void) {
        let text = "再显示 \(count) 个"
        if titleLabel.stringValue != text { titleLabel.stringValue = text }
        onSelect = onClick
        setAccessibilityLabel(text)
        needsLayout = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetForReuse()
    }

    override func layout() {
        super.layout()
        let h = DesktopSidebar.childHeight
        let leading: CGFloat = 14
        let iconW: CGFloat = 7
        iconView.frame = NSRect(x: leading, y: 0, width: iconW, height: h)
        let titleX = leading + iconW + 8
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - th) / 2),
                                  width: max(0, bounds.width - 10 - titleX), height: th)
    }
}
