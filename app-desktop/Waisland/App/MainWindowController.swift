import AppKit
import Combine
import SwiftUI

/// 主窗口:透明标题栏、内容铺满,交通灯落在侧边栏浮卡的第一行里。
final class MainWindow: NSWindow {
    static let minimumContentSize = NSSize(width: 960, height: 640)
    static let defaultContentSize = NSSize(width: 1280, height: 800)

    static func make(contentViewController: NSViewController) -> MainWindow {
        let window = MainWindow(contentViewController: contentViewController)
        window.title = "WAI"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false   // 否则在输入框里拖选会变成拖窗口
        window.backgroundColor = NSColor(red: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255, alpha: 1)
        window.contentMinSize = minimumContentSize
        window.setContentSize(defaultContentSize)
        window.repositionTrafficLights()
        return window
    }

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        repositionTrafficLights()
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        repositionTrafficLights()
    }

    /// 把系统红绿灯对齐到侧边栏第一行的中线;按钮必须整体留在标题栏视图内,否则下缘收不到鼠标。
    /// 间距取系统新版红绿灯的默认值(按钮宽 + 9pt);全屏时由系统摆在顶端那条标题栏里,不动。
    func repositionTrafficLights() {
        guard !styleMask.contains(.fullScreen) else { return }
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let buttons = types.compactMap { standardWindowButton($0) }
        guard let container = buttons.first?.superview else { return }
        let h = container.bounds.height
        let step = (buttons.first?.frame.width ?? 14) + 9
        for (i, button) in buttons.enumerated() {
            let height = button.frame.height
            let top = min(DesktopSidebar.headerCenterY - height / 2, h - height)
            let origin = NSPoint(x: DesktopSidebar.trafficLeftInset + CGFloat(i) * step,
                                 y: max(0, h - top - height))   // unflipped: high y = visual top
            // 只在确有偏移时移动:每次重设 frame 都会重建按钮的 tracking area,打断 hover。
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }
}

/// 主窗口的控制器:持有主窗口这个界面(`SurfaceState`)与它的页选择;关窗只是隐藏,岛照常运行。
/// 各处的「打开设置」经会话中心汇到这里,打开主窗口并弹出设置。
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let sidebarCollapsedKey = "desktop.sidebar.collapsed"

    let surface: SurfaceState
    let navigation = DesktopNavigation()
    private let island: IslandViewModel
    private let policy: ActivationPolicyCoordinator
    /// 真正开窗、拉到前台的那一步;测试换成记录调用,不在屏幕上开窗。
    private let present: @MainActor (MainWindowController) -> Void
    private var window: MainWindow?
    private var lastSettingsSection: SettingsSection = .general
    /// 会话页上的点击、按键、滚动:当前会话算已读
    private nonisolated(unsafe) var activityMonitor: Any?
    private var settingsMemory: AnyCancellable?
    private var sidebarMemory: AnyCancellable?
    /// 设置、新会话弹窗所在的子窗口
    private lazy var modalHost: DesktopModalHost = {
        let host = DesktopModalHost(navigation: navigation) { [surface, navigation] in
            DesktopModalLayer(surface: surface, navigation: navigation)
                .environmentObject(DesktopServices.shared)
        }
        host.onKeyChange = { [weak self] in self?.refreshFocus() }
        return host
    }()

    init(center: SessionCenter, island: IslandViewModel, policy: ActivationPolicyCoordinator? = nil,
         present: (@MainActor (MainWindowController) -> Void)? = nil) {
        surface = SurfaceState(center: center)
        surface.isOpen = false
        self.island = island
        self.policy = policy ?? .shared
        self.present = present ?? { $0.orderWindowFront() }
        super.init()
        center.presentSettings = { [weak self] section in self?.showSettings(section) }
        navigation.rightPanel.sendToWAI = { [weak self] url in self?.stageFiles([url]) }
        // 首页运行卡片与右侧运行详情的数据:跟着主会话上的定时任务与后台的记忆固结
        RunTracker.shared.attach(center: center) { [weak self] in
            guard let self else { return }
            show()
            navigation.page = .session
            surface.switchTo(center.mainChat)
        }
        settingsMemory = navigation.$settings.compactMap { $0 }
            .sink { [weak self] in self?.lastSettingsSection = $0 }
        // 左侧面板收着还是开着,下次启动照旧
        navigation.sidebarCollapsed = UserDefaults.standard.bool(forKey: Self.sidebarCollapsedKey)
        sidebarMemory = navigation.$sidebarCollapsed.dropFirst()
            .sink { UserDefaults.standard.set($0, forKey: Self.sidebarCollapsedKey) }
        activityMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, self.navigation.imagePreview != nil,
               let panel = self.modalHost.panel, event.window === panel,
               panel.attachedSheet == nil, self.navigation.handleImagePreviewKey(event) {
                return nil
            }
            if event.type == .keyDown,
               self.handlePanelShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                        eventWindow: event.window) {
                return nil
            }
            self.noteActivity(event)
            return event
        }
    }

    deinit {
        if let activityMonitor { NSEvent.removeMonitor(activityMonitor) }
    }

    /// 主窗口内的 ⌘+方向键直接收展左右面板，避免被文本光标跳转吞掉。
    @discardableResult
    func handlePanelShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, eventWindow: NSWindow?) -> Bool {
        guard let window, eventWindow === window, window.attachedSheet == nil else { return false }
        return applyPanelShortcut(keyCode: keyCode, modifiers: modifiers)
    }

    @discardableResult
    func applyPanelShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard ActiveShortcutRecorder.current == nil,
              !navigation.isModalOpen,
              !surface.sessionPickerOpen,
              let direction = ShortcutManager.shared.panelDirection(keyCode: keyCode, modifiers: modifiers)
        else { return false }
        switch direction {
        case .collapseLeft:  navigation.sidebarCollapsed = true
        case .expandLeft:    navigation.sidebarCollapsed = false
        case .expandRight:   navigation.rightPanel.stepExpand()
        case .collapseRight: navigation.rightPanel.stepCollapse()
        }
        return true
    }

    /// 在主窗口的会话页上动了手(输入框打字、滚会话区、点任何地方):正看着的那条会话算已读。
    /// 首页、弹窗里的操作不算,预览放大盖住会话区时也不算。
    private func noteActivity(_ event: NSEvent) {
        guard let window, event.window === window, navigation.page == .session, !navigation.isModalOpen,
              !navigation.rightPanel.isMaximized
        else { return }
        surface.noteActivityInSelected()
    }

    var isVisible: Bool { window?.isVisible == true }

    /// 打开或拉到前台:启动、点 Dock 图标、岛的「/」面板都走这里。
    func show() {
        policy.windowDidOpen(.main)
        surface.isOpen = true
        present(self)
    }

    /// 打开主窗口并弹出设置;不指定分区时停在上次看的那一页。
    func showSettings(_ section: SettingsSection? = nil) {
        navigation.presentSettings(section ?? navigation.settings ?? lastSettingsSection)
        show()
    }

    private func orderWindowFront() {
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.repositionTrafficLights()
        modalHost.attach(to: window)
    }

    /// 弹窗子窗口拿着键盘时也算正看着主窗口
    private func refreshFocus() {
        surface.isFocused = window?.isKeyWindow == true || modalHost.isKey
    }

    private func makeWindow() -> MainWindow {
        let island = self.island
        let controller = DesktopWindowViewController(surface: surface, navigation: navigation,
                                                     services: DesktopServices.shared) { chat in
            island.switchTo(chat)
            island.expand()
        }
        let window = MainWindow.make(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("WAIMainWindow")   // 有存档就恢复上次的位置与大小
        window.delegate = self
        surface.hostWindow = window
        return window
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        modalHost.detach()
        navigation.imagePreview = nil
        surface.isOpen = false
        surface.isFocused = false
        surface.voice.stopListening()
        policy.windowDidClose(.main)
    }

    /// 弹窗开着时主窗口被拉到前台(切窗口、点 Dock),键盘交回弹窗
    func windowDidBecomeKey(_ notification: Notification) {
        refreshFocus()
        guard modalHost.isPresenting else { return }
        DispatchQueue.main.async { [weak self] in self?.modalHost.sync() }
    }

    func windowDidResignKey(_ notification: Notification) {
        refreshFocus()
        // 切到别的窗口:会话行的菜单跟系统菜单一样收起(弹窗子窗口拿走键盘时不算)
        if !modalHost.isKey { navigation.rowMenu = nil }
    }

    // 退出全屏后系统把红绿灯摆回默认位置,再对齐一次;弹窗子窗口的圆角也跟着换回来
    func windowDidExitFullScreen(_ notification: Notification) {
        (notification.object as? MainWindow)?.repositionTrafficLights()
        modalHost.followParentFrame()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        navigation.isFullScreen = false
    }

    /// 全屏没有圆角,弹窗子窗口不再裁角
    func windowDidEnterFullScreen(_ notification: Notification) {
        navigation.isFullScreen = true
        modalHost.followParentFrame()
    }

    func windowDidResize(_ notification: Notification) {
        modalHost.followParentFrame()
    }

    /// 最小化或被别的窗口完全挡住时不算「正看着」:会话完成照常转未读、响后台提示音。
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        surface.isOpen = window.isVisible && window.occlusionState.contains(.visible)
    }
}
