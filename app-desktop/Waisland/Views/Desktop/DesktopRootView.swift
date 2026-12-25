import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 主窗口的配色:深灰底、侧边栏浮卡与细分隔线;状态色沿用 `WaiInk`。
enum DeskInk {
    /// 会话区与右侧面板的底色 25,25,25;侧边栏浮卡浮在它上面
    static let window = Color(red: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255)
    static let card = Color.white.opacity(0.045)
    /// 左侧面板的实底 38,38,38
    static let sidebar = Color(red: 38 / 255, green: 38 / 255, blue: 38 / 255)
    static let hairline = Color.white.opacity(0.08)
    static let selection = Color.white.opacity(0.10)
    static let hover = Color.white.opacity(0.05)
    static let primary = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.58)
    static let muted = Color.white.opacity(0.64)
    /// 橙底按钮上的字色(Black 6 C)。
    static let onAccent = Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255)
}

/// 主窗口右侧显示哪一页;选中的 WAI 会话本身在界面的 `SurfaceState` 上。
@MainActor
final class DesktopNavigation: ObservableObject {
    enum Page: Equatable {
        case home
        case wiki
        case spaces
        case session
    }

    @Published var page: Page = .session
    /// 首页上在跑的智能体那张图铺满内容区
    @Published var homeCanvasExpanded = false
    /// 非 nil 表示设置弹窗开着,停在这个分区
    @Published var settings: SettingsSection? { didSet { modalDidChange.send(isModalOpen) } }
    /// 非 nil 时弹出会话里某一步的详情(完整输入与输出)
    @Published var stepDetail: AgentStep? { didSet { modalDidChange.send(isModalOpen) } }
    @Published var imagePreview: DesktopImagePreview? { didSet { modalDidChange.send(isModalOpen) } }
    /// 非 nil 时弹出自绘确认框(删除侧聊之类)
    @Published var confirm: ConfirmRequest? { didSet { modalDidChange.send(isModalOpen) } }
    /// 侧边栏会话行的「…」菜单(右键同一个),画在主窗口最上层
    @Published var rowMenu: DeskMenuRequest?
    /// 左侧面板收成了左上角的胶囊
    @Published var sidebarCollapsed = false
    /// 主窗口全屏:系统收走红绿灯
    @Published var isFullScreen = false
    // 赋值后再挂载弹窗，避免 SwiftUI 首次布局读到旧值。
    let modalDidChange = PassthroughSubject<Bool, Never>()
    var isModalOpen: Bool { settings != nil || stepDetail != nil || confirm != nil || imagePreview != nil }
    let rightPanel: RightPanelModel
    /// 首页的盘上数据跟着主窗口常驻:切回首页先显示上一次读到的,再在后台刷新,不等读完才整块出现。
    let homeBoard = HomeBoardModel()
    /// 知识库页同样常驻:切走再回来还停在原来的分类、顺序和那一页
    let wikiLibrary = WikiLibraryModel()
    /// 空间页常驻:打开过的空间网页切走也不卸载
    let spaces = SpacesModel()

    init() {
        rightPanel = RightPanelModel()
        rightPanel.isCollapsed = true
        rightPanel.confirmPresenter = { [weak self] request in self?.confirm = request }
    }

    /// 外部入口打开设置时，先退出当前详情或图片预览。
    func presentSettings(_ section: SettingsSection) {
        if stepDetail != nil { stepDetail = nil }
        if imagePreview != nil { imagePreview = nil }
        settings = section
    }
}

// MARK: - 主窗口三级分栏 AppKit 容器壳

/// 主窗口根控制器：直接挂载纯 AppKit `DesktopWindowContentView`，不再套外层 `NSHostingController`。
@MainActor
final class DesktopWindowViewController: NSViewController {
    let content: DesktopWindowContentView

    init(surface: SurfaceState, navigation: DesktopNavigation, services: DesktopServices? = nil,
         homeBoardSources: HomeBoardModel.Sources = .live, openInIsland: @escaping (ChatSession) -> Void) {
        self.content = DesktopWindowContentView(surface: surface, navigation: navigation,
                                                services: services ?? .shared,
                                                homeBoardSources: homeBoardSources, openInIsland: openInIsland)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        content.frame = NSRect(origin: .zero, size: MainWindow.defaultContentSize)
        content.autoresizingMask = [.width, .height]
        view = content
    }
}

/// 透传点击的全窗容器（用于离场粒子等纯视觉层）。
private final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 可按状态屏蔽命中的翻转容器（中间页面被盖满或右侧面板收起时使用）。
private final class HitControllableFlippedView: FlippedNSView {
    var allowsHitTesting = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard allowsHitTesting else { return nil }
        return super.hitTest(point)
    }
}

/// 主窗口三级分栏纯 AppKit 容器：左侧栏胶囊、中间独立页面容器、右侧面板（含拖拽调宽、放大、回弹与遮罩）
/// 全部在同一 AppKit 父视图内直接计算 `frame` 并通过垂直同步 `CADisplayLink` 驱动插值。
@MainActor
final class DesktopWindowContentView: FlippedNSView {
    let surface: SurfaceState
    let navigation: DesktopNavigation
    var services: DesktopServices
    var homeBoardSources: HomeBoardModel.Sources
    let openInIsland: (ChatSession) -> Void

    private let motionState = DesktopShellMotionState()
    private let centerOriginStore = DesktopRootOriginStore()

    private let centerContainer = HitControllableFlippedView()
    private var centerHostingView: NSView?
    private var mountedPage: DesktopNavigation.Page?
    private var mountedChatID: ObjectIdentifier?
    private var centerRebuildScheduled = false

    private let dimView = RightPanelDimView()
    private let rightPanelContainer = HitControllableFlippedView()
    private var rightPanelView: RightPanelNSView?
    private let resizeEdge = EdgeView()

    private lazy var sidebarView = DesktopSidebarNSView(
        surface: surface,
        navigation: navigation,
        services: services,
        rootView: self,
        openInIsland: openInIsland
    )
    private lazy var sidebarCapsule = SidebarCapsuleNSView(
        sidebarView: sidebarView,
        onToggle: { [weak self] in self?.navigation.sidebarCollapsed.toggle() }
    )

    private let homeEffectsHost: PassThroughHostingView<AnyView>
    private let themeBurstView = ThemeAmbientBurstNSView()
    private var inlineMenuHost: NSHostingView<AnyView>?
    private var sessionPickerHost: NSHostingView<AnyView>?
    private var sessionPickerVisible = false
    private var sessionPickerFadeToken = 0
    private var shownMenuToken: UUID?

    // 镜像 @Published 最新值：Combine 在 willSet 发事件，直接读模型属性会拿到旧值。
    private var currentPage: DesktopNavigation.Page
    private var currentChat: ChatSession
    private var currentSidebarCollapsed: Bool
    private var currentFullScreen: Bool
    private var currentRightCollapsed: Bool
    private var currentMaximized: Bool
    private var currentCoversMain: Bool
    private var currentRowMenu: DeskMenuRequest?

    // 布局与动画状态
    private var storedWidth: CGFloat
    private var writingDefaults = false
    private var dragWidth: CGFloat?
    private var dragStart: CGFloat?
    private var overhang: CGFloat = 0
    private var lift: CGFloat = 1
    private var expansion: CGFloat = 0

    private var sidebarProgress: CGFloat
    private var sidebarSettled: Bool
    private var rightProgress: CGFloat
    private var rightSettled: Bool
    private var rightLockedWidth: CGFloat

    private struct ScalarAnimation {
        let from: CGFloat
        let to: CGFloat
        let startTime: CFTimeInterval
        let duration: Double
        let curve: Curve
        let onComplete: () -> Void

        enum Curve {
            case linear
            case easeOut
            case easeIn
        }

        func value(at now: CFTimeInterval) -> (value: CGFloat, done: Bool) {
            guard duration > 0 else { return (to, true) }
            let raw = min(1, max(0, (now - startTime) / duration))
            let t: CGFloat
            switch curve {
            case .linear:  t = CGFloat(raw)
            case .easeOut: t = 1 - pow(1 - CGFloat(raw), 3)
            case .easeIn:  t = pow(CGFloat(raw), 3)
            }
            return (from + (to - from) * t, raw >= 1)
        }
    }

    private var sidebarAnim: ScalarAnimation?
    private var rightSlideAnim: ScalarAnimation?
    private var expandAnim: ScalarAnimation?
    private var liftAnim: ScalarAnimation?
    private var sidebarTurn = 0
    private var rightTurn = 0
    private var expandTurn = 0
    private var liftTurn = 0
    private var liveResizeHeld = false
    private var hoverSuppressed = false

    private nonisolated(unsafe) var animDisplayLink: CADisplayLink?
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []

    init(surface: SurfaceState, navigation: DesktopNavigation, services: DesktopServices? = nil,
         homeBoardSources: HomeBoardModel.Sources = .live, openInIsland: @escaping (ChatSession) -> Void) {
        self.surface = surface
        self.navigation = navigation
        self.services = services ?? .shared
        self.homeBoardSources = homeBoardSources
        self.openInIsland = openInIsland

        self.currentPage = navigation.page
        self.currentChat = surface.selectedChat
        self.currentSidebarCollapsed = navigation.sidebarCollapsed
        self.currentFullScreen = navigation.isFullScreen
        self.currentRightCollapsed = navigation.rightPanel.isCollapsed
        self.currentMaximized = navigation.rightPanel.isMaximized
        self.currentCoversMain = navigation.rightPanel.coversMain
        self.currentRowMenu = navigation.rowMenu

        let rawWidth = UserDefaults.standard.object(forKey: DesktopRightDock.widthKey) as? Double
            ?? DesktopRightDock.defaultWidth
        self.storedWidth = CGFloat(rawWidth)
        self.sidebarProgress = navigation.sidebarCollapsed ? 1 : 0
        self.sidebarSettled = navigation.sidebarCollapsed
        self.rightProgress = navigation.rightPanel.isCollapsed ? 1 : 0
        self.rightSettled = navigation.rightPanel.isCollapsed
        self.rightLockedWidth = DesktopRightDock.clampedWidth(CGFloat(rawWidth))
        self.expansion = navigation.rightPanel.isMaximized ? 1 : 0

        self.homeEffectsHost = PassThroughHostingView(
            rootView: AnyView(HomeExitEffectsLayer().ignoresSafeArea().environment(\.colorScheme, .dark))
        )
        self.homeEffectsHost.sizingOptions = []
        self.homeEffectsHost.safeAreaRegions = []

        super.init(frame: .zero)

        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = DeskNSInk.window.cgColor

        // 中间容器在收展动画期间允许负边距顶栏与居中位移透出到两侧面板下方。
        centerContainer.clipsToBounds = false
        rightPanelContainer.clipsToBounds = true
        rightPanelContainer.isHidden = rightSettled

        resizeEdge.onBegin = { [weak self] in self?.beginDrag() }
        resizeEdge.onDrag = { [weak self] delta in self?.drag(delta) }
        resizeEdge.onEnd = { [weak self] in self?.endDrag() }
        rightPanelContainer.addSubview(resizeEdge)

        homeEffectsHost.isHidden = HomeExitEffects.shared.effects.isEmpty

        addSubview(centerContainer)
        addSubview(dimView)
        addSubview(rightPanelContainer)
        addSubview(sidebarCapsule)
        addSubview(homeEffectsHost)
        addSubview(themeBurstView)

        syncMotionState()
        centerOriginStore.origin = CGPoint(x: sidebarLayoutLeading, y: 0)
        bindResearchHooks()
        navigation.rightPanel.syncScope(for: currentPage == .session ? currentChat : nil)
        rebuildCenterPage(force: true)
        syncRightPanelMounted()
        syncRowMenu(navigation.rowMenu)
        syncSessionPicker(open: surface.sessionPickerOpen, animated: false)
        subscribe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        animDisplayLink?.invalidate()
        if let observer = defaultsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func updateEnvironment(services: DesktopServices, homeBoardSources: HomeBoardModel.Sources) {
        self.services = services
        self.homeBoardSources = homeBoardSources
        sidebarView.updateServices(services)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            animDisplayLink?.invalidate()
            animDisplayLink = nil
            if let token = shownMenuToken {
                FloatingMenu.dismiss(token: token)
                shownMenuToken = nil
            }
            if hoverSuppressed {
                hoverSuppressed = false
                WaiHoverGate.end()
            }
            if liveResizeHeld {
                liveResizeHeld = false
                MarkdownLiveResize.end()
            }
        }
    }

    override func layout() {
        super.layout()
        applyLayout()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .control],
           event.charactersIgnoringModifiers?.lowercased() == "s",
           ActiveShortcutRecorder.current == nil,
           !navigation.isModalOpen,
           !surface.sessionPickerOpen {
            navigation.sidebarCollapsed.toggle()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - 订阅

    private func subscribe() {
        navigation.$page
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] page in
                guard let self else { return }
                self.currentPage = page
                if self.currentMaximized {
                    self.navigation.rightPanel.isMaximized = false
                }
                self.scheduleCenterRebuild()
            }
            .store(in: &cancellables)

        surface.$selectedChat
            .dropFirst()
            .sink { [weak self] chat in
                guard let self else { return }
                self.currentChat = chat
                let id = ObjectIdentifier(chat)
                guard id != self.mountedChatID else { return }
                if self.currentMaximized {
                    self.navigation.rightPanel.isMaximized = false
                }
                if self.currentPage == .session {
                    self.scheduleCenterRebuild()
                } else {
                    self.mountedChatID = id
                }
            }
            .store(in: &cancellables)

        navigation.$sidebarCollapsed
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] collapsed in
                guard let self else { return }
                self.currentSidebarCollapsed = collapsed
                self.moveSidebar(collapsed: collapsed)
            }
            .store(in: &cancellables)

        navigation.$isFullScreen
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] fullScreen in
                guard let self else { return }
                self.currentFullScreen = fullScreen
                self.syncMotionState()
                self.applyLayout()
            }
            .store(in: &cancellables)

        navigation.rightPanel.$isCollapsed
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] collapsed in
                guard let self else { return }
                self.currentRightCollapsed = collapsed
                if collapsed { self.cancelDrag() }
                self.moveRightPanel(collapsed: collapsed)
            }
            .store(in: &cancellables)

        navigation.rightPanel.$isMaximized
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] maximized in
                guard let self else { return }
                self.currentMaximized = maximized
                self.setPanelMaximized(maximized)
            }
            .store(in: &cancellables)

        navigation.rightPanel.$coversMain
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] covers in
                guard let self else { return }
                self.currentCoversMain = covers
                self.applyLayout()
            }
            .store(in: &cancellables)

        navigation.$rowMenu
            .sink { [weak self] request in
                guard let self else { return }
                self.currentRowMenu = request
                self.syncRowMenu(request)
            }
            .store(in: &cancellables)

        surface.$composerOverlay
            .map { $0 == .sessionPicker }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] open in
                self?.syncSessionPicker(open: open, animated: true)
            }
            .store(in: &cancellables)

        HomeExitEffects.shared.$effects
            .map(\.isEmpty)
            .removeDuplicates()
            .sink { [weak self] empty in
                self?.homeEffectsHost.isHidden = empty
            }
            .store(in: &cancellables)

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.writingDefaults else { return }
                let raw = UserDefaults.standard.object(forKey: DesktopRightDock.widthKey) as? Double
                    ?? DesktopRightDock.defaultWidth
                let width = CGFloat(raw)
                guard abs(width - self.storedWidth) > 0.01 else { return }
                self.storedWidth = width
                self.applyLayout()
            }
        }
    }

    // MARK: - 独立隔离的页面子容器

    // @Published 在 willSet 发事件，延后一拍待 page/selectedChat 写入完成后再建子视图，避免子视图 init 读到旧值。
    private func scheduleCenterRebuild() {
        guard !centerRebuildScheduled else { return }
        centerRebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.centerRebuildScheduled = false
            self.currentPage = self.navigation.page
            self.currentChat = self.surface.selectedChat
            self.rebuildCenterPage(force: false)
        }
    }

    private func rebuildCenterPage(force: Bool) {
        let page = currentPage
        let chat = currentChat
        let chatID = ObjectIdentifier(chat)
        if !force, mountedPage == page, (page != .session || mountedChatID == chatID) {
            return
        }
        mountedPage = page
        mountedChatID = chatID

        if let prevSession = centerHostingView as? DesktopSessionPaneNSView {
            prevSession.tearDown()
        } else if let prevResearch = centerHostingView as? ResearchWorkspaceNSView {
            prevResearch.tearDown()
        }
        centerHostingView?.removeFromSuperview()
        navigation.rightPanel.syncScope(for: page == .session ? chat : nil)
        if page == .session {
            if chat.role == .research {
                let researchView = ResearchWorkspaceNSView(
                    surface: surface,
                    chat: chat,
                    rightPanel: navigation.rightPanel,
                    openInIsland: openInIsland
                )
                researchView.applyShellMotion(motionState)
                researchView.frame = centerContainer.bounds
                centerContainer.addSubview(researchView)
                centerHostingView = researchView
                return
            }
            let sessionView = DesktopSessionPaneNSView(
                surface: surface,
                chat: chat,
                rightPanel: navigation.rightPanel,
                spaces: navigation.spaces,
                stepPresenter: { [weak navigation] step in navigation?.stepDetail = step },
                openInIsland: openInIsland
            )
            sessionView.applyShellMotion(motionState)
            sessionView.frame = centerContainer.bounds
            centerContainer.addSubview(sessionView)
            centerHostingView = sessionView
            return
        }
        let content: AnyView
        switch page {
        case .home:
            content = AnyView(DesktopHomeView(surface: surface, navigation: navigation))
        case .wiki:
            content = AnyView(WikiLibraryView(model: navigation.wikiLibrary, navigation: navigation))
        case .spaces:
            content = AnyView(SpacesView(model: navigation.spaces, navigation: navigation, surface: surface))
        case .session:
            return
        }
        let wrapped = content
            // 页面内容再宽也不把右侧面板挤出窗口，保持左缘对齐，多出的往右侧面板底下伸。
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .coordinateSpace(.named(HomeExitEffects.space))
            .environment(\.desktopShellMotion, motionState)
            .environment(\.desktopRootOriginStore, centerOriginStore)
            .environment(\.desktopStepPresenter) { [weak navigation] step in navigation?.stepDetail = step }
            .environment(\.homeBoardSources, homeBoardSources)
            .environmentObject(services)
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)

        let hosting = NSHostingView(rootView: wrapped)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.clipsToBounds = false
        hosting.frame = centerContainer.bounds
        centerContainer.addSubview(hosting)
        centerHostingView = hosting
    }

    private func bindResearchHooks() {
        surface.center.onResearchSessionCreated = { [weak navigation] chat in
            navigation?.page = .session
            navigation?.rightPanel.syncScope(for: chat)
        }
        surface.center.onResearchSessionClosed = { [weak navigation] runID in
            navigation?.rightPanel.closeResearchScope(runID)
        }
    }

    private func syncRightPanelMounted() {
        if rightSettled {
            if let panel = rightPanelView {
                panel.tearDown()
                panel.removeFromSuperview()
                rightPanelView = nil
            }
            rightPanelContainer.isHidden = true
            return
        }
        rightPanelContainer.isHidden = false
        if rightPanelView == nil {
            let panel = RightPanelNSView(model: navigation.rightPanel, surface: surface)
            rightPanelContainer.addSubview(panel, positioned: .below, relativeTo: resizeEdge)
            rightPanelView = panel
        }
    }

    // MARK: - 布局计算

    private var sidebarLayoutLeading: CGFloat {
        sidebarSettled ? 0 : DesktopSidebar.width
    }

    private func clampedWidth(for proposed: CGFloat, leading: CGFloat? = nil) -> CGFloat {
        DesktopRightDock.clampedWidth(proposed, windowWidth: bounds.width, leading: leading ?? sidebarLayoutLeading)
    }

    private var currentPanelBaseWidth: CGFloat {
        clampedWidth(for: dragWidth ?? storedWidth)
    }

    private func currentSpan() -> RightPanelSpan {
        let baseWidth = currentPanelBaseWidth
        // 侧边栏一展开，布局立刻按窄的排；面板自己随展开慢慢让出来。
        let spread: CGFloat
        if sidebarSettled || dragWidth != nil {
            spread = 0
        } else {
            spread = clampedWidth(for: storedWidth, leading: 0) - baseWidth
        }
        return RightPanelSpan(progress: sidebarProgress, expansion: expansion, lift: lift,
                              width: baseWidth, overhang: overhang, spread: spread, windowWidth: bounds.width)
    }

    private func applyLayout() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let reserved = !rightSettled
        let leading = sidebarLayoutLeading
        let basePanelW = currentPanelBaseWidth
        let span = currentSpan()

        // 1. 中间页面容器：面板盖满时挪出窗口，保持原宽不重排；仅收展动画期间放开裁切供负边距延展。
        let centerW = max(0, w - leading - (reserved ? basePanelW : 0))
        let covers = currentCoversMain
        let sliding = sidebarAnim != nil || rightSlideAnim != nil
            || (!sidebarSettled && sidebarProgress > 0.001)
            || (!rightSettled && rightProgress > 0.001)
        centerContainer.clipsToBounds = !sliding
        let centerFrame = NSRect(x: covers ? -20_000 : leading, y: 0, width: centerW, height: h)
        centerContainer.allowsHitTesting = !covers
        if centerContainer.frame != centerFrame {
            centerContainer.frame = centerFrame
        }
        if let host = centerHostingView, host.frame != centerContainer.bounds {
            host.frame = centerContainer.bounds
        }
        if let sessionView = centerHostingView as? DesktopSessionPaneNSView {
            sessionView.applyShellMotion(motionState)
        } else if let researchView = centerHostingView as? ResearchWorkspaceNSView {
            researchView.applyShellMotion(motionState)
        }
        if centerOriginStore.origin.x != leading {
            centerOriginStore.origin = CGPoint(x: leading, y: 0)
        }

        // 2. 右侧面板与遮罩层
        if reserved {
            let panelW = span.panel
            let slideOffset = rightLockedWidth * RightPanelMotion.eased(rightProgress)
            let panelX = w - panelW + slideOffset
            let panelFrame = NSRect(x: panelX, y: 0, width: panelW, height: h)
            rightPanelContainer.isHidden = false
            rightPanelContainer.allowsHitTesting = !currentRightCollapsed
            if rightPanelContainer.frame != panelFrame {
                rightPanelContainer.frame = panelFrame
            }
            if let panelView = rightPanelView {
                if panelView.frame != rightPanelContainer.bounds {
                    panelView.frame = rightPanelContainer.bounds
                }
                let baseInset = RightPanelNSView.leadingInset
                let clearance = SidebarMotion.clearance(fullScreen: currentFullScreen)
                let sidebarH = SidebarMotion.horizontal(sidebarProgress)
                var tabInset = baseInset + (clearance - baseInset) * sidebarH * expansion
                if sidebarH > 0.01, panelX < clearance {
                    tabInset = max(tabInset, clearance - panelX)
                }
                panelView.tabBarLeadingInset = tabInset
            }
            let edgeHidden = currentMaximized && dragStart == nil
            resizeEdge.isHidden = edgeHidden
            let edgeFrame = NSRect(x: 0, y: 0, width: 6, height: h)
            if resizeEdge.frame != edgeFrame {
                resizeEdge.frame = edgeFrame
            }
            dimView.update(frame: NSRect(x: panelX - span.page, y: 0, width: span.page, height: h),
                           dimming: span.dimming)
        } else {
            rightPanelContainer.isHidden = true
            dimView.update(frame: .zero, dimming: 0)
        }

        // 3. 左侧边栏胶囊
        sidebarCapsule.apply(progress: sidebarProgress, settled: sidebarSettled,
                             fullScreen: currentFullScreen, collapsed: currentSidebarCollapsed,
                             windowHeight: h)

        // 4. 顶层浮层
        if homeEffectsHost.frame != bounds {
            homeEffectsHost.frame = bounds
        }
        if themeBurstView.frame != bounds {
            themeBurstView.frame = bounds
        }
        if let menu = currentRowMenu, DeskMenuLayer.drawsInline, let menuHost = inlineMenuHost {
            let placed = DeskMenuLayer.inlineFrame(menu, in: bounds.size)
            menuHost.frame = NSRect(x: placed.minX, y: h - placed.maxY, width: placed.width, height: placed.height)
        }
        if let picker = sessionPickerHost, picker.frame != bounds {
            picker.frame = bounds
        }
    }

    private func syncMotionState() {
        let nextSidebar = SidebarMotion(progress: sidebarProgress, settled: sidebarSettled,
                                        fullScreen: currentFullScreen,
                                        panelExpanded: currentMaximized)
        if motionState.sidebar != nextSidebar {
            motionState.sidebar = nextSidebar
        }
        let nextRight = RightPanelMotion(progress: rightProgress, settled: rightSettled, width: rightLockedWidth)
        if motionState.rightPanel != nextRight {
            motionState.rightPanel = nextRight
        }
        if let sessionView = centerHostingView as? DesktopSessionPaneNSView {
            sessionView.applyShellMotion(motionState)
        } else if let researchView = centerHostingView as? ResearchWorkspaceNSView {
            researchView.applyShellMotion(motionState)
        }
    }

    private func persistStoredWidth(_ width: CGFloat) {
        storedWidth = width
        writingDefaults = true
        UserDefaults.standard.set(Double(width), forKey: DesktopRightDock.widthKey)
        writingDefaults = false
    }

    // MARK: - 原生动画引擎（垂直同步 CADisplayLink 驱动）

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func ensureAnimDisplayLink() {
        guard animDisplayLink == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(handleAnimDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        animDisplayLink = link
    }

    private func stopAnimDisplayLinkIfIdle() {
        guard sidebarAnim == nil, rightSlideAnim == nil, expandAnim == nil, liftAnim == nil else { return }
        animDisplayLink?.invalidate()
        animDisplayLink = nil
    }

    @objc private func handleAnimDisplayLink(_ link: CADisplayLink) {
        stepAnimations()
    }

    private func stepAnimations() {
        let now = CACurrentMediaTime()
        var completions: [() -> Void] = []

        if let anim = sidebarAnim {
            let (value, done) = anim.value(at: now)
            sidebarProgress = value
            if done {
                sidebarAnim = nil
                completions.append(anim.onComplete)
            }
        }
        if let anim = rightSlideAnim {
            let (value, done) = anim.value(at: now)
            rightProgress = value
            if done {
                rightSlideAnim = nil
                completions.append(anim.onComplete)
            }
        }
        if let anim = expandAnim {
            let (value, done) = anim.value(at: now)
            expansion = value
            if done {
                expandAnim = nil
                completions.append(anim.onComplete)
            }
        }
        if let anim = liftAnim {
            let (value, done) = anim.value(at: now)
            lift = value
            if done {
                liftAnim = nil
                completions.append(anim.onComplete)
            }
        }

        syncMotionState()
        applyLayout()
        completions.forEach { $0() }
        stopAnimDisplayLinkIfIdle()
        syncLiveResize()
    }

    private func syncLiveResize() {
        let sliding = sidebarAnim != nil || rightSlideAnim != nil || expandAnim != nil || liftAnim != nil
        if sliding, !hoverSuppressed {
            hoverSuppressed = true
            WaiHoverGate.begin()
        } else if !sliding, hoverSuppressed {
            hoverSuppressed = false
            WaiHoverGate.end()
        }
        let active = sliding || dragStart != nil
        if active, !liveResizeHeld {
            liveResizeHeld = true
            MarkdownLiveResize.begin()
        } else if !active, liveResizeHeld {
            liveResizeHeld = false
            // 下一拍再收尾：让最终宽度先落到各正文视图上，补组合按它来。
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.liveResizeHeld else { return }
                MarkdownLiveResize.end()
            }
        }
    }

    // MARK: - 左侧栏收展

    private func moveSidebar(collapsed: Bool) {
        sidebarTurn += 1
        let turn = sidebarTurn
        if collapsed {
            navigation.rowMenu = nil
            sidebarView.resignRenameFocusIfNeeded()
        }
        let target: CGFloat = collapsed ? 1 : 0
        if reduceMotion || window == nil {
            sidebarAnim = nil
            sidebarProgress = target
            if collapsed, dragWidth == nil {
                persistStoredWidth(DesktopRightDock.clampedWidth(storedWidth, windowWidth: bounds.width))
            }
            sidebarSettled = collapsed
            syncMotionState()
            applyLayout()
            if !collapsed {
                sidebarView.refreshHistory()
            }
            stopAnimDisplayLinkIfIdle()
            syncLiveResize()
            return
        }
        // 展开：宽度先单独落地，动画只挪位置。
        if !collapsed, sidebarSettled {
            sidebarSettled = false
            syncMotionState()
            applyLayout()
        }
        let baseDuration = collapsed ? SidebarMotion.collapseDuration : SidebarMotion.expandDuration
        let distance = abs(target - sidebarProgress)
        let duration = max(0.01, baseDuration * Double(distance))
        sidebarAnim = ScalarAnimation(
            from: sidebarProgress, to: target, startTime: CACurrentMediaTime(),
            duration: duration, curve: .linear
        ) { [weak self] in
            guard let self, self.sidebarTurn == turn else { return }
            if collapsed {
                // 收起侧边栏后上限变宽：面板停在眼下的宽，不自己跳宽。
                if self.dragWidth == nil {
                    self.persistStoredWidth(DesktopRightDock.clampedWidth(self.storedWidth, windowWidth: self.bounds.width))
                }
                self.sidebarSettled = true
                self.syncMotionState()
                self.applyLayout()
            } else {
                // 展开动画落定后再扫描历史侧聊，避免第 0 帧触盘抖动。
                self.sidebarView.refreshHistory()
            }
        }
        syncLiveResize()
        ensureAnimDisplayLink()
    }

    // MARK: - 右侧面板收展

    private func moveRightPanel(collapsed: Bool) {
        rightTurn += 1
        let turn = rightTurn
        let panelWidth = currentPanelBaseWidth
        let target: CGFloat = collapsed ? 1 : 0
        if reduceMotion || window == nil {
            rightSlideAnim = nil
            rightLockedWidth = panelWidth
            rightProgress = target
            rightSettled = collapsed
            syncRightPanelMounted()
            syncMotionState()
            applyLayout()
            stopAnimDisplayLinkIfIdle()
            syncLiveResize()
            return
        }
        rightLockedWidth = panelWidth
        if !collapsed, rightSettled {
            rightSettled = false
            syncRightPanelMounted()
            syncMotionState()
            applyLayout()
        }
        let distance = abs(target - rightProgress)
        let duration = max(0.01, RightPanelMotion.duration * Double(distance))
        rightSlideAnim = ScalarAnimation(
            from: rightProgress, to: target, startTime: CACurrentMediaTime(),
            duration: duration, curve: .linear
        ) { [weak self] in
            guard let self, self.rightTurn == turn else { return }
            if collapsed {
                self.rightSettled = true
                self.syncRightPanelMounted()
                self.syncMotionState()
                self.applyLayout()
            }
        }
        syncLiveResize()
        ensureAnimDisplayLink()
    }

    // MARK: - 右侧面板放大与还原

    private func setPanelMaximized(_ on: Bool) {
        expandTurn += 1
        let turn = expandTurn
        if on {
            // 输入框要被盖住了，键盘别再打进去。
            window?.makeFirstResponder(nil)
        } else {
            navigation.rightPanel.coversMain = false
            if dragStart == nil { clearDrag() }
        }
        let target: CGFloat = on ? 1 : 0
        if reduceMotion || window == nil {
            expandAnim = nil
            expansion = target
            if on, currentMaximized {
                navigation.rightPanel.coversMain = true
            }
            if dragStart == nil, on { clearDrag() }
            syncMotionState()
            applyLayout()
            stopAnimDisplayLinkIfIdle()
            syncLiveResize()
            return
        }
        let duration = on ? 0.22 : 0.18
        let curve: ScalarAnimation.Curve = (on || dragStart != nil) ? .easeOut : .easeIn
        expandAnim = ScalarAnimation(
            from: expansion, to: target, startTime: CACurrentMediaTime(),
            duration: duration, curve: curve
        ) { [weak self] in
            guard let self, self.expandTurn == turn else { return }
            if on, self.currentMaximized {
                self.navigation.rightPanel.coversMain = true
            }
            if self.dragStart == nil, on {
                self.clearDrag()
            }
            self.syncMotionState()
            self.applyLayout()
        }
        syncMotionState()
        syncLiveResize()
        ensureAnimDisplayLink()
    }

    // MARK: - 右侧面板拖拽调宽

    private func beginDrag() {
        clearDrag()
        dragStart = currentPanelBaseWidth
        syncLiveResize()
    }

    private func drag(_ delta: CGFloat) {
        guard let dragStart else { return }
        let room = bounds.width - sidebarLayoutLeading
        let wanted = min(dragStart - delta, max(room, DesktopRightDock.minWidth))
        dragWidth = wanted
        overhang = max(0, wanted - clampedWidth(for: wanted))
        let page = room - wanted
        if !currentMaximized, page <= DesktopRightDock.maximizeBelow {
            navigation.rightPanel.isMaximized = true
        } else if currentMaximized, page >= DesktopRightDock.restoreAbove {
            navigation.rightPanel.isMaximized = false
        }
        applyLayout()
    }

    private func endDrag() {
        guard dragStart != nil else { return }
        dragStart = nil
        if currentMaximized {
            if currentCoversMain {
                clearDrag()
            }
        } else if let wanted = dragWidth {
            persistStoredWidth(clampedWidth(for: wanted))
            dragWidth = nil
            if overhang > 0 {
                springBack()
                return
            }
        }
        applyLayout()
        syncLiveResize()
    }

    private func springBack() {
        liftTurn += 1
        let turn = liftTurn
        if reduceMotion || window == nil {
            clearDrag()
            applyLayout()
            syncLiveResize()
            return
        }
        liftAnim = ScalarAnimation(
            from: lift, to: 0, startTime: CACurrentMediaTime(),
            duration: DesktopRightDock.snapBack, curve: .easeOut
        ) { [weak self] in
            guard let self, self.liftTurn == turn else { return }
            self.clearDrag()
            self.applyLayout()
        }
        syncLiveResize()
        ensureAnimDisplayLink()
    }

    private func clearDrag() {
        liftTurn += 1
        liftAnim = nil
        dragWidth = nil
        overhang = 0
        lift = 1
        stopAnimDisplayLinkIfIdle()
    }

    private func cancelDrag() {
        guard dragStart != nil else { return }
        dragStart = nil
        clearDrag()
        applyLayout()
        syncLiveResize()
    }

    // MARK: - 浮层（行菜单、恢复会话弹窗）

    private func syncRowMenu(_ request: DeskMenuRequest?) {
        if DeskMenuLayer.drawsInline {
            inlineMenuHost?.removeFromSuperview()
            inlineMenuHost = nil
            guard let menu = request else { return }
            let host = NSHostingView(rootView: AnyView(DeskMenu(items: menu.items).ignoresSafeArea().environment(\.colorScheme, .dark)))
            host.sizingOptions = []
            host.safeAreaRegions = []
            addSubview(host, positioned: .above, relativeTo: homeEffectsHost)
            inlineMenuHost = host
            applyLayout()
            return
        }
        guard request?.token != shownMenuToken else { return }
        if let shown = shownMenuToken {
            FloatingMenu.dismiss(token: shown)
        }
        shownMenuToken = request?.token
        guard let request else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.shownMenuToken == request.token else { return }
            let anchor = window.convertToScreen(self.convert(request.anchor, to: nil))
            FloatingMenu.present(request.items, anchor: anchor, host: window,
                                 placement: FloatingMenu.Placement(align: request.align), token: request.token) {
                if self.navigation.rowMenu?.token == request.token {
                    self.navigation.rowMenu = nil
                }
            }
        }
    }

    private func syncSessionPicker(open: Bool, animated: Bool) {
        guard open != sessionPickerVisible else { return }
        sessionPickerVisible = open
        sessionPickerFadeToken += 1
        let token = sessionPickerFadeToken

        if open {
            if sessionPickerHost == nil {
                let modal = SessionRestoreModal(surface: surface, navigation: navigation)
                    .environmentObject(services)
                    .ignoresSafeArea()
                    .environment(\.colorScheme, .dark)
                let host = NSHostingView(rootView: AnyView(modal))
                host.sizingOptions = []
                host.safeAreaRegions = []
                host.wantsLayer = true
                host.frame = bounds
                addSubview(host)
                sessionPickerHost = host
            }
            guard let host = sessionPickerHost else { return }
            host.frame = bounds
            if animated, !reduceMotion {
                host.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    host.animator().alphaValue = 1
                }
            } else {
                host.alphaValue = 1
            }
        } else {
            guard let host = sessionPickerHost else { return }
            if animated, !reduceMotion {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    host.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.sessionPickerFadeToken == token, !self.sessionPickerVisible else { return }
                        self.sessionPickerHost?.removeFromSuperview()
                        self.sessionPickerHost = nil
                    }
                })
            } else {
                host.removeFromSuperview()
                sessionPickerHost = nil
            }
        }
    }
}

/// 离屏截图与 SwiftUI 组合宿主用的薄包装，底层直接挂载 `DesktopWindowContentView`。
struct DesktopRootView: View {
    let surface: SurfaceState
    let navigation: DesktopNavigation
    /// 「在灵动岛中打开」:岛切到这条会话并展开。
    let openInIsland: (ChatSession) -> Void

    @EnvironmentObject private var services: DesktopServices
    @Environment(\.homeBoardSources) private var homeBoardSources

    var body: some View {
        DesktopRootRepresentable(surface: surface, navigation: navigation, services: services,
                                 homeBoardSources: homeBoardSources, openInIsland: openInIsland)
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)
    }
}

private struct DesktopRootRepresentable: NSViewRepresentable {
    let surface: SurfaceState
    let navigation: DesktopNavigation
    let services: DesktopServices
    let homeBoardSources: HomeBoardModel.Sources
    let openInIsland: (ChatSession) -> Void

    func makeNSView(context: Context) -> DesktopWindowContentView {
        DesktopWindowContentView(surface: surface, navigation: navigation, services: services,
                                 homeBoardSources: homeBoardSources, openInIsland: openInIsland)
    }

    func updateNSView(_ view: DesktopWindowContentView, context: Context) {
        view.updateEnvironment(services: services, homeBoardSources: homeBoardSources)
    }
}
