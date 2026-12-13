import AppKit
import Combine

extension Notification.Name {
    /// 别的窗口为让位给岛而被程序化关闭。关窗可能把激活策略退回 `.accessory` 令 app 失活,
    /// 岛据此跳过一次「失焦即收起」判定。
    static let settingsWindowWillCloseForIsland = Notification.Name("wai.settingsWindowWillCloseForIsland")
}

/// Owns the floating panel, hosts the SwiftUI island, and keeps the window
/// sized/positioned to match the view-model state (collapsed ↔ composer ↔ answering).
@MainActor
final class IslandWindowController {
    let viewModel: IslandViewModel

    private let panel: IslandPanel
    private let islandContentView: IslandContentView
    private let transitionCoordinator: IslandTransitionCoordinator
    private var cancellables = Set<AnyCancellable>()
    /// 绑定在**前台会话**上的 sink（isBusy / transcript / pendingUserInput）。
    /// 会话作用域状态住在 ChatSession 里，切换前台会话时整组重挂。
    private var sessionCancellables = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?
    private var settingsClickMonitor: Any?
    private var quitKeyMonitor: Any?
    private var optionHoldMonitor: Any?
    /// 裸 Option 长按计时器。按下即起、到点起麦；期间碰到别的键或修饰键就作废，
    /// 否则用 ⌥ 打特殊字符会误开麦克风。
    private var optionHoldTimer: Timer?
    /// 本次听写是否由长按 ⌥ 起的：只有它为真时松手才停麦，不误停麦克风按钮开的会话。
    private var voiceHeldByOption = false
    private var resignKeyObserver: Any?
    private var layoutScreenOverride: LayoutScreen?
    /// 设置窗为让位给岛而被程序化关闭的有效期。期间的失 key 是我们自己造成的，不算用户走焦；
    /// 判定时用完即清，没等到失 key 也会自然过期。
    private var settingsHandoffUntil: Date?

    /// 只保留窗口布局真正需要的屏幕数据，使 headless 自检可注入确定性几何，
    /// 不依赖当前机器是否存在可枚举的 `NSScreen`。
    private struct LayoutScreen {
        let frame: NSRect
        let notchWidth: CGFloat
    }

    init(viewModel model: IslandViewModel? = nil) {
        viewModel = model ?? IslandViewModel()
        let initialNotchW = NSScreen.main?.notchWidth ?? 221
        panel = IslandPanel(contentRect: NSRect(x: 0, y: 0,
                                                width: Layout.leftWing + initialNotchW + Layout.rightWing,
                                                height: Layout.collapsedHeight))
        islandContentView = IslandContentView(viewModel: viewModel)
        panel.contentView = islandContentView
        transitionCoordinator = IslandTransitionCoordinator(
            panel: panel,
            contentView: islandContentView,
            viewModel: viewModel
        )
        bind()
        applyFullscreenBehavior()
    }

    deinit {
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        // NSEvent monitor 不随对象销毁自动解除。本控制器目前是 app 生命周期单例,此处
        // 属防御:未来一旦出现重建控制器的路径,漏掉会让旧闭包持续被系统回调(泄漏)。
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let settingsClickMonitor { NSEvent.removeMonitor(settingsClickMonitor) }
        if let quitKeyMonitor { NSEvent.removeMonitor(quitKeyMonitor) }
        if let optionHoldMonitor { NSEvent.removeMonitor(optionHoldMonitor) }
        optionHoldTimer?.invalidate()
    }

    /// Bring the island forward, expand it, and focus the composer — the ⌥Space summon.
    /// 不激活 app:非激活面板自己拿 key 就能打字;激活会把主窗口一并带到前台。
    func summon() {
        viewModel.cancelAutoCollapse()
        // Bring the (still-collapsed) bar front + key BEFORE expanding. Expanding in the
        // same turn we activate/order-front lets that work interrupt the in-flight frame
        // animation, so the island snaps straight to the expanded size with no morph —
        // the reported background-summon bug. Ordering front first (nothing animating
        // yet), then expanding on the next runloop tick — once activation has settled and
        // the window is already front — makes it animate exactly like tapping the pill.
        panel.makeKeyAndOrderFront(nil)
        SoundPlayer.shared.play(.summon)
        guard viewModel.mode != .expanded else {
            transitionCoordinator.focusIfExpanded()
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.viewModel.expand()
        }
    }

    func show() {
        // Initial values are valid here (no mutation in flight), so read directly.
        settleLayout(mode: viewModel.mode,
                     busy: viewModel.isBusy,
                     hasResponse: !viewModel.messages.isEmpty,
                     hasAttachments: !viewModel.attachments.isEmpty,
                     composerExtra: viewModel.composerExtraHeight,
                     hasComposerOverlay: viewModel.hasComposerOverlay,
                     hasSessionStrip: viewModel.showsSessionStrip)
        panel.orderFrontRegardless()
        setExpandedMonitors(installed: viewModel.mode == .expanded)
        installResignKeyCollapse()
        installQuitMonitor()
    }

    /// 退出前立刻收走浮窗并解除失焦回调，防止收尾期间被重新拉回前台。
    func hideForTermination() {
        settingsHandoffUntil = nil
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        viewModel.cancelAutoCollapse()
        panel.orderOut(nil)
    }

    // MARK: - 查看窗让位

    /// 开着的查看窗。几扇窗各开各关,岛只在最后一扇关掉时回到展开态。
    private var openViewers = Set<ObjectIdentifier>()
    /// 第一扇查看窗打开那一刻岛是否展开;本来就收着的岛,关窗后不该被撑开。
    private var expandsAfterViewersClose = false

    /// 查看窗打开(同一扇换内容也走这里):第一扇记下岛此刻是否展开,再收回刘海。
    private func viewerWillShow(_ viewer: ObjectIdentifier) {
        if openViewers.isEmpty { expandsAfterViewersClose = viewModel.mode == .expanded }
        openViewers.insert(viewer)
        viewModel.collapse()
    }

    /// 查看窗关闭:回填目标 frame 与展开岛必须同时发生,否则黑壳会缩向一个没展开的岛。
    private func viewerWillClose(_ request: TurnViewerIslandExpansionRequest) {
        guard openViewers.remove(request.viewer) != nil, openViewers.isEmpty,
              expandsAfterViewersClose else { return }
        expandsAfterViewersClose = false
        guard let target = turnViewerExpandedFrame() else { return }
        request.targetFrame = target
        viewModel.expand()
    }

    // MARK: - State → window

    private func bind() {
        // 放大查看接管阅读空间前，先复用岛自身的 collapse 状态机与窗口动画收回刘海；
        // 查看窗口不持有 IslandViewModel，两个窗口只通过这一个明确事件协作。
        NotificationCenter.default.publisher(for: .turnViewerWillShow)
            .sink { [weak self] notification in
                guard let viewer = notification.object as? ViewerWindowController else { return }
                self?.viewerWillShow(ObjectIdentifier(viewer))
            }
            .store(in: &cancellables)

        // 关闭查看窗时先把展开态目标 frame 同步回填给黑壳转场，再启动岛自身展开；
        // 两边共享同一几何终点，0.34 秒结束时可直接交接而不会跳位。
        NotificationCenter.default.publisher(for: .turnViewerWillClose)
            .sink { [weak self] notification in
                guard let request = notification.object as? TurnViewerIslandExpansionRequest else { return }
                self?.viewerWillClose(request)
            }
            .store(in: &cancellables)

        // 设置窗为让位给岛而关闭（设置 ▸ 会话「导入岛」）：随之而来的 `.accessory` 回退会让 app
        // 失活、面板失 key，先标记，别把刚展开的岛当成"用户走焦"收回去。
        NotificationCenter.default.publisher(for: .settingsWindowWillCloseForIsland)
            .sink { [weak self] _ in self?.settingsHandoffUntil = Date().addingTimeInterval(1) }
            .store(in: &cancellables)

        // 会话作用域的布局输入（isBusy / transcript / pendingUserInput）住在 ChatSession 上；
        // 前台会话切换时把这组 sink 整体重挂到新会话，并立即按新会话状态重排一次窗口。
        // `$selectedChat` 首发即当前会话（初始绑定，交给 show() 的 settleLayout，不重排）。
        viewModel.$selectedChat
            .sink { [weak self] chat in self?.bindSession(chat) }
            .store(in: &cancellables)

        // 会话数跨越 1↔多 的边界时会话条出现/消失 → 窗口高度同步增减。用 emitted 数组
        // 现算（willSet 时 viewModel.chatSessions 还是旧值），同步投递保证自检可断言。
        // 关后台会话、空闲会话被回收（两者都不触发 bindSession）就靠这条收回高度。
        viewModel.center.$chatSessions
            .map { $0.count > 1 }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] multi in
                guard let self else { return }
                let strip = multi
                    && UserDefaults.standard.bool(forKey: SettingsKeys.sessionStripEnabled)
                self.relayout(hasSessionStrip: strip)
            }
            .store(in: &cancellables)

        // 输入框换行致内容增高 → 立即(不动画)调整窗口高度，让换行的文字可见而非被裁切。
        // 只在展开态生效；不动画是为了让窗口随键入跨行即时跟手，避免每跨一行都晃 0.34s。
        viewModel.$composerExtraHeight
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] extra in
                guard let self, self.viewModel.mode == .expanded else { return }
                self.applyLayout(mode: .expanded,
                                 busy: self.viewModel.isBusy,
                                 hasResponse: !self.viewModel.messages.isEmpty,
                                 hasAttachments: !self.viewModel.attachments.isEmpty,
                                 composerExtra: extra,
                                 hasComposerOverlay: self.viewModel.hasComposerOverlay,
                                 hasSessionStrip: self.viewModel.showsSessionStrip,
                                 animated: false)
            }
            .store(in: &cancellables)

        // （composerOverlay + pendingUserInput 的“是否占据会话区”布局输入随会话重挂，见 bindSession。）

        // 显示 settings changed → re-layout the collapsed bar immediately (no
        // animation, so dragging a slider tracks live without stutter).
        NotificationCenter.default.publisher(for: .islandGeometryChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyLayout(mode: self.viewModel.mode,
                                 busy: self.viewModel.isBusy,
                                 hasResponse: !self.viewModel.messages.isEmpty,
                                 hasAttachments: !self.viewModel.attachments.isEmpty,
                                 composerExtra: self.viewModel.composerExtraHeight,
                                 hasComposerOverlay: self.viewModel.hasComposerOverlay,
                                 hasSessionStrip: self.viewModel.showsSessionStrip,
                                 animated: false)
            }
            .store(in: &cancellables)

        // 通用 → 全屏时隐藏 toggled → re-apply the panel's space behaviour.
        NotificationCenter.default.publisher(for: .islandBehaviorChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyFullscreenBehavior() }
            .store(in: &cancellables)

        // 插拔外接显示器 / 改分辨率 / 调排列 → 全局坐标系整体变化，收束态的旧
        // frame 会停在过期坐标上（看起来就是"岛偏移了"，以前要等展开才触发重算）。
        // 监听屏幕参数变化，立刻按当前停靠屏重算位置（不动画，原地归位）。
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyLayout(mode: self.viewModel.mode,
                                 busy: self.viewModel.isBusy,
                                 hasResponse: !self.viewModel.messages.isEmpty,
                                 hasAttachments: !self.viewModel.attachments.isEmpty,
                                 composerExtra: self.viewModel.composerExtraHeight,
                                 hasComposerOverlay: self.viewModel.hasComposerOverlay,
                                 hasSessionStrip: self.viewModel.showsSessionStrip,
                                 animated: false)
            }
            .store(in: &cancellables)
    }

    /// 是否已完成首个会话的绑定：首绑不重排（show() 的 settleLayout 负责初值），
    /// 之后每次 = 前台会话切换，需要立即按新会话状态重排窗口。
    private var didBindSession = false

    /// 把会话作用域的布局 sink 挂到指定会话上（前台会话切换时整组重挂）。
    private func bindSession(_ chat: ChatSession) {
        sessionCancellables.removeAll()

        // Window size only depends on mode / busy / whether a response exists —
        // not on every keystroke, so typing doesn't churn the frame.
        //
        // IMPORTANT: @Published emits in `willSet`, so the stored properties are
        // still STALE when this sink fires. Use the emitted tuple values, never
        // `viewModel.mode` etc., or the window lags one transition behind.
        Publishers.CombineLatest4(
            viewModel.$mode,
            chat.$isBusy,
            chat.transcript.$messages.map { !$0.isEmpty }.removeDuplicates(),
            viewModel.$attachments.map { !$0.isEmpty }.removeDuplicates()
        )
        .dropFirst()
        .sink { [weak self] mode, busy, hasResponse, hasAttachments in
            guard let self else { return }
            self.applyLayout(mode: mode, busy: busy, hasResponse: hasResponse,
                             hasAttachments: hasAttachments,
                             composerExtra: self.viewModel.composerExtraHeight,
                             hasComposerOverlay: self.viewModel.hasComposerOverlay,
                             hasSessionStrip: self.viewModel.showsSessionStrip,
                             animated: true)
            // 展开态本地与全局监视器随模式装卸，收束态不拦截无关事件。
            self.setExpandedMonitors(installed: mode == .expanded)
            if mode == .expanded {
                self.panel.makeKeyAndOrderFront(nil)   // focus so the text field takes input
            }
        }
        .store(in: &sessionCancellables)

        // Slash、会话选择器、request_user_input 与审批卡统一映射为一个“是否占据会话区”的布局输入。
        // Slash → 会话选择器是 `.slash → .sessionPicker` 的原子替换，映射后的布尔值始终为 true，
        // 因而不会在同一语义切换中先提交小窗口、再提交大窗口。
        // 两张卡收起后都不再占会话区，故收起态也是这条布局输入的一部分。
        Publishers.CombineLatest(
            Publishers.CombineLatest3(
                viewModel.$composerOverlay.map(\.isPresented),
                chat.$pendingUserInput.map { $0 != nil },
                chat.$pendingUserInputMinimized
            ).map { $0 || ($1 && !$2) },
            Publishers.CombineLatest(
                chat.$pendingApproval.map { $0 != nil },
                chat.$pendingApprovalMinimized
            ).map { $0 && !$1 }
        )
            .map { $0 || $1 }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] hasComposerOverlay in
                guard let self, self.viewModel.mode == .expanded else { return }
                self.applyLayout(mode: .expanded,
                                 busy: self.viewModel.isBusy,
                                 hasResponse: !self.viewModel.messages.isEmpty,
                                 hasAttachments: !self.viewModel.attachments.isEmpty,
                                 composerExtra: self.viewModel.composerExtraHeight,
                                 hasComposerOverlay: hasComposerOverlay,
                                 hasSessionStrip: self.viewModel.showsSessionStrip,
                                 animated: true)
            }
            .store(in: &sessionCancellables)

        // 切换前台会话：立即按新会话的忙闲/消息状态重排（新会话的事件此后才会驱动 sink）。
        // 首绑跳过——show() 的 settleLayout 会用初值铺好。注意 `$selectedChat` 在 willSet 发出，
        // 此刻 viewModel 的会话转发属性仍指旧会话，必须直接读 `chat`。
        if didBindSession {
            applyLayout(mode: viewModel.mode,
                        busy: chat.isBusy,
                        hasResponse: !chat.transcript.messages.isEmpty,
                        hasAttachments: !viewModel.attachments.isEmpty,
                        composerExtra: viewModel.composerExtraHeight,
                        hasComposerOverlay: viewModel.composerOverlay.isPresented
                            || (chat.pendingUserInput != nil && !chat.pendingUserInputMinimized)
                            || (chat.pendingApproval != nil && !chat.pendingApprovalMinimized),
                        hasSessionStrip: viewModel.showsSessionStrip,
                        animated: true)
        }
        didBindSession = true
    }

    /// 岛停靠的目标屏幕：优先带刘海的内建屏（岛的设计就是"包住刘海"，外接屏
    /// 接入后也必须钉在刘海上，而不是跟着 key window / panel 漂到外接屏）；
    /// 合盖等没有刘海屏的场景退回面板当前所在屏或主屏。
    private var dockScreen: NSScreen? {
        NSScreen.screens.first { $0.notchWidth > 0 } ?? panel.screen ?? NSScreen.main
    }

    private var layoutScreen: LayoutScreen? {
        if let layoutScreenOverride { return layoutScreenOverride }
        guard let screen = dockScreen else { return nil }
        return LayoutScreen(frame: screen.frame, notchWidth: screen.notchWidth)
    }

    /// 返回关闭查看窗时岛将展开到的精确 frame，使用与正常布局完全相同的输入与公式。
    private func turnViewerExpandedFrame() -> NSRect? {
        guard let screen = layoutScreen else { return nil }
        return targetFrame(mode: .expanded,
                           busy: viewModel.isBusy,
                           hasResponse: !viewModel.messages.isEmpty,
                           hasAttachments: !viewModel.attachments.isEmpty,
                           composerExtra: viewModel.composerExtraHeight,
                           hasComposerOverlay: viewModel.hasComposerOverlay,
                           hasSessionStrip: viewModel.showsSessionStrip,
                           screen: screen)
    }

    /// When 全屏时隐藏 is on, bind the panel to its origin space so it disappears on
    /// fullscreen (and other) spaces; otherwise let it float over everything.
    private func applyFullscreenBehavior() {
        // `.fullScreenAuxiliary` is what lets the panel overlay another app's
        // fullscreen window. Drop it to hide there, while keeping `.canJoinAllSpaces`
        // so the island still shows on every regular desktop.
        if UserDefaults.standard.bool(forKey: SettingsKeys.hideInFullscreen) {
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        } else {
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        }
    }

    /// Window frame for a state. Collapsed wraps the notch asymmetrically (wider
    /// left wing for content, thin right wing for the eye); expanded is centered
    /// and grows downward, with the window taller by the notch so content clears it.
    private func targetFrame(mode: IslandViewModel.Mode, busy: Bool, hasResponse: Bool,
                             hasAttachments: Bool, composerExtra: CGFloat,
                             hasComposerOverlay: Bool, hasSessionStrip: Bool,
                             screen: LayoutScreen) -> NSRect {
        let notchW = screen.notchWidth
        let notchLeft = screen.frame.midX - notchW / 2
        switch mode {
        case .collapsed:
            // Live, user-tunable wings/height/position (Settings → 显示).
            let leftWing = IslandGeometry.leftWing
            let rightWing = IslandGeometry.rightWing
            let h = IslandGeometry.collapsedHeight
            let w = leftWing + notchW + rightWing
            return NSRect(x: (notchLeft - leftWing).rounded(),
                          y: (screen.frame.maxY - h - IslandGeometry.posY).rounded(),
                          width: w.rounded(), height: h.rounded())
        case .expanded:
            let w = Layout.expandedWidth
            // 「/」指令面板 / 问答卡片 / 会话选择器打开时，会话区让位给它，故以 composer
            // 基准高度为底，再额外让出一块固定高度（钉在输入框正上方）。
            let base = hasComposerOverlay ? Layout.composerHeight
                                          : ((busy || hasResponse) ? Layout.answeringHeight : Layout.composerHeight)
            // 缩略图条 + 输入框换行增高 + 覆盖层（面板/问答卡片）+ 多会话会话条，都叠加到内容高度上。
            // 附件条让位 = 条高 + composer 竖排间距(10)。
            let content = base + (hasAttachments ? Layout.attachmentStripHeight + 10 : 0) + composerExtra
                        + (hasComposerOverlay ? Layout.overlayHeight : 0)
                        + (hasSessionStrip ? Layout.sessionStripHeight : 0)
            // 顶栏高度与视图共用 viewModel.titleBarHeight（= 收束态胶囊高度，且
            // 不小于刘海高度），保证窗口预留的高度和视图实际占用的严格一致。
            let h = content + viewModel.titleBarHeight
            return NSRect(x: (screen.frame.midX - w / 2).rounded(),
                          y: (screen.frame.maxY - h).rounded(), width: w, height: h.rounded())
        }
    }

    /// 把最新布局快照交给唯一转场协调器。协调器会先把展开 Host 跳到最终尺寸，
    /// 再动画窗口裁剪区域，因此正文宽度不会随窗口逐帧变化。
    private func applyLayout(mode: IslandViewModel.Mode, busy: Bool, hasResponse: Bool,
                             hasAttachments: Bool, composerExtra: CGFloat,
                             hasComposerOverlay: Bool, hasSessionStrip: Bool,
                             animated: Bool) {
        guard let screen = layoutScreen else { return }
        let collapsed = targetFrame(mode: .collapsed, busy: busy, hasResponse: hasResponse,
                                    hasAttachments: hasAttachments, composerExtra: composerExtra,
                                    hasComposerOverlay: hasComposerOverlay,
                                    hasSessionStrip: hasSessionStrip, screen: screen)
        let expanded = targetFrame(mode: .expanded, busy: busy, hasResponse: hasResponse,
                                   hasAttachments: hasAttachments, composerExtra: composerExtra,
                                   hasComposerOverlay: hasComposerOverlay,
                                   hasSessionStrip: hasSessionStrip, screen: screen)
        transitionCoordinator.apply(mode: mode,
                                    collapsedFrame: collapsed,
                                    expandedFrame: expanded,
                                    animated: animated)
    }

    /// 只有会话条显隐变化时的重排：其余布局输入都从 viewModel 现读（这条路径上它们都是最新值）。
    private func relayout(hasSessionStrip: Bool) {
        applyLayout(mode: viewModel.mode,
                    busy: viewModel.isBusy,
                    hasResponse: !viewModel.messages.isEmpty,
                    hasAttachments: !viewModel.attachments.isEmpty,
                    composerExtra: viewModel.composerExtraHeight,
                    hasComposerOverlay: viewModel.hasComposerOverlay,
                    hasSessionStrip: hasSessionStrip,
                    animated: true)
    }

    /// 启动展示与无动画自检使用同步稳定布局，调用返回时 frame、Host 显隐和 phase 已一致。
    private func settleLayout(mode: IslandViewModel.Mode, busy: Bool, hasResponse: Bool,
                              hasAttachments: Bool, composerExtra: CGFloat,
                              hasComposerOverlay: Bool, hasSessionStrip: Bool) {
        guard let screen = layoutScreen else { return }
        let collapsed = targetFrame(mode: .collapsed, busy: busy, hasResponse: hasResponse,
                                    hasAttachments: hasAttachments, composerExtra: composerExtra,
                                    hasComposerOverlay: hasComposerOverlay,
                                    hasSessionStrip: hasSessionStrip, screen: screen)
        let expanded = targetFrame(mode: .expanded, busy: busy, hasResponse: hasResponse,
                                   hasAttachments: hasAttachments, composerExtra: composerExtra,
                                   hasComposerOverlay: hasComposerOverlay,
                                   hasSessionStrip: hasSessionStrip, screen: screen)
        transitionCoordinator.settle(mode: mode,
                                     collapsedFrame: collapsed,
                                     expandedFrame: expanded)
    }

    // MARK: - Monitors

    private func setExpandedMonitors(installed: Bool) {
        setOutsideClickMonitor(installed: installed)
        setSettingsClickMonitor(installed: installed)
        setOptionHoldMonitor(installed: installed)
    }

    /// Click anywhere outside the island → collapse it.
    ///
    /// 注意：全局监视器**只能看到投递给其它 app 的事件**，看不到本进程内别的窗口（如设置
    /// 窗口）的点击。"焦点切到设置窗口/⌘Tab 走焦"这两类同 app 或无点击的场景由
    /// `installResignKeyCollapse()` 兜底，二者互补。
    ///
    /// 只在岛展开时安装、收束即卸载(装卸点:show() 与 mode 变化的 sink)——
    /// 收束态并不需要"点外面收起",没必要让系统在每次全局点击时唤醒本进程。
    private func setOutsideClickMonitor(installed: Bool) {
        if installed {
            guard outsideClickMonitor == nil else { return }
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.viewModel.mode == .expanded { self.viewModel.collapse() }
                }
            }
        } else if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    /// 仅在展开态装卸：点击落在主窗口时收束岛，收束态不监听本地点击。
    private func setSettingsClickMonitor(installed: Bool) {
        if installed {
            guard settingsClickMonitor == nil else { return }
            settingsClickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                guard let self else { return event }
                if self.viewModel.mode == .expanded, Self.isAppWindow(event.window) {
                    self.viewModel.collapse()
                }
                return event
            }
        } else if let monitor = settingsClickMonitor {
            NSEvent.removeMonitor(monitor)
            settingsClickMonitor = nil
        }
    }

    /// 岛一旦失去键盘焦点（panel 不再是 key window）就收束——补上全局点击监视器看不到的两类
    /// 场景，落实需求「只要当前不聚焦在岛上，岛就该收回刘海，包括聚焦在设置窗口时」：
    ///  ① 焦点切到**本 app 的设置窗口**：同进程的另一个窗口成为 key，全局监视器收不到其点击；
    ///  ② ⌘Tab / 点其它 app 把焦点整体切走：没有鼠标点击落在岛外，全局监视器也不触发。
    ///
    /// 只在「焦点确实离开了岛」时收，不误伤"仍在岛上操作"：
    ///  · 岛自己弹出的辅助窗口（附件放大 popover）或 +附件的"打开文件"面板成为 key 时，本 app
    ///    仍处激活态且 key 窗口不是设置窗 → 保持展开；
    ///  · 工具栏胶囊（模型/effort/协议/权限）的自绘菜单不成为 key window，故根本不触发本回调。
    /// 延到下一拍判定，跳过窗口切换瞬间 `keyWindow` 短暂为空/在岛与其弹层间跳动的抖动。
    private func installResignKeyCollapse() {
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            // 按「接手焦点的新 key 窗口」判定，而非 NSApp.isActive——岛是 nonactivating 面板，
            // 点收束胶囊展开时本 app 可能并未激活，单看 isActive 会把"在岛上开 popover"误判成失焦。
            DispatchQueue.main.async {
                self?.handleFocusLoss(keyWindow: NSApp.keyWindow, appActive: NSApp.isActive)
            }
        }
    }

    /// 岛失去 key 后的处置（焦点状态由参数注入，自检可直接驱动，不必伪造 AppKit 焦点）。
    /// 只有「设置窗接手焦点」和「焦点整体离开本 app」算走焦；key 窗口非空的其余情形
    /// （岛拿回 key、附件 popover、"打开文件"面板）都视作仍在岛上，保持展开。
    private func handleFocusLoss(keyWindow: NSWindow?, appActive: Bool) {
        guard viewModel.mode == .expanded else { return }
        // 设置窗让位给岛引发的失 key 不是用户走焦：不收岛，反而抢回 key 让用户接着打字。
        if let until = settingsHandoffUntil {
            settingsHandoffUntil = nil
            if Date() < until {
                panel.makeKeyAndOrderFront(nil)
                return
            }
        }
        if Self.isAppWindow(keyWindow) || (keyWindow == nil && !appActive) {
            viewModel.collapse()
        }
    }

    /// 本 app 的普通窗口(主窗口):焦点或点击落到它上就算离开了岛。
    private static func isAppWindow(_ window: NSWindow?) -> Bool {
        window is MainWindow
    }

    /// 长按裸 Option → 按住说话（松手即停）；仅在展开态安装监听。
    private func setOptionHoldMonitor(installed: Bool) {
        if installed {
            guard optionHoldMonitor == nil else { return }
            optionHoldMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) {
                [weak self] event in
                guard let self else { return event }
                // 按住 Option 期间敲了别的键(⌥C 打特殊字符之类) → 本次按住作废，只当修饰键用。
                if event.type == .keyDown {
                    self.cancelOptionHold()
                    return event
                }
                let mods = event.modifierFlags.intersection(KeyCombo.relevantMods)
                // 裸 Option 按下即起计时；松开或与别的修饰键同按(⌥⌘ 等)都作废。
                if mods == .option { self.armOptionHold() } else { self.cancelOptionHold() }
                return event
            }
        } else {
            cancelOptionHold()
            if let monitor = optionHoldMonitor {
                NSEvent.removeMonitor(monitor)
                optionHoldMonitor = nil
            }
        }
    }

    /// 按住到点即起麦（不等松手，麦克风亮起即反馈）。已在听写的会话不抢——那是麦克风
    /// 按钮开的，松手也不该把它停掉。
    private func armOptionHold() {
        // 松手没送达(按住时岛失焦)而听写已结束:标记作废,这次按下照常起计时。
        if voiceHeldByOption, viewModel.voice.state != .listening { voiceHeldByOption = false }
        guard optionHoldTimer == nil, !voiceHeldByOption, viewModel.mode == .expanded else { return }
        optionHoldTimer = Timer.scheduledTimer(withTimeInterval: KeyCombo.voiceHoldDuration,
                                               repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.optionHoldTimer = nil
                guard self.panel.isKeyWindow, self.viewModel.mode == .expanded,
                      self.viewModel.voice.state != .listening else { return }
                self.voiceHeldByOption = true
                self.viewModel.startVoice()
            }
        }
    }

    /// 松手（或按住期间被别的按键打断）：撤掉未到点的计时，并停掉本次长按起的麦。
    private func cancelOptionHold() {
        optionHoldTimer?.invalidate()
        optionHoldTimer = nil
        guard voiceHeldByOption else { return }
        voiceHeldByOption = false
        viewModel.stopVoice()
    }

    /// Quit / collapse shortcuts while the island is focused (accessory apps have no
    /// menu). Combos are read live from `ShortcutManager`, so the 快捷键 page rebinds
    /// them without reinstalling the monitor.
    private func installQuitMonitor() {
        quitKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 收束态只保留非主窗口时的 ⌘Q 兜底，避免主窗口打字经过岛快捷键逻辑。
            if self.viewModel.mode != .expanded {
                guard !(event.window is MainWindow) else { return event }
                if ShortcutManager.shared.quit.matches(event) {
                    NSApp.terminate(nil)
                    return nil
                }
                return event
            }
            // 「/」面板 / 会话选择器开启时，Esc 只关它、不收起整个岛——必须抢在 collapse 快捷键
            // （默认正是 Esc）之前处理，否则按 Esc 会误把岛收回刘海。
            if event.keyCode == 53 {
                if self.viewModel.slashOpen { self.viewModel.slashClose(); return nil }
                if self.viewModel.sessionPickerOpen { self.viewModel.closeSessionPicker(); return nil }
            }
            // 审批卡快捷键（⌘⏎ 允许 / ⌘. 拒绝）：只在岛是 key 窗且展开时接手，
            // 抢在发送/收起语义之前；设置窗等前台时不劫持。
            if self.panel.isKeyWindow, self.viewModel.mode == .expanded,
               self.viewModel.handleApprovalShortcut(event) {
                return nil
            }
            if ShortcutManager.shared.quit.matches(event) {
                NSApp.terminate(nil)
                return nil
            }
            // 会话快捷键只在岛是 key 窗且展开时接手：设置窗等前台时不劫持 ⌘W/⌘T/⌘1。
            if self.panel.isKeyWindow, self.viewModel.mode == .expanded {
                let keys = ShortcutManager.shared
                if keys.newSession.matches(event) { self.viewModel.newConversation(); return nil }
                if keys.closeSession.matches(event) {
                    self.viewModel.center.closeSession(self.viewModel.activeChat)
                    return nil
                }
                if let index = keys.sessionSwitchIndex(for: event) {
                    self.viewModel.switchToSession(at: index)
                    return nil
                }
            }
            if self.viewModel.mode == .expanded {
                if ShortcutManager.shared.collapse.matches(event) {
                    self.viewModel.collapse()
                    return nil
                }
                // Any other keystroke while expanded means the user is typing (incl.
                // IME pinyin, whose pre-edit text never reaches `input`) — keep open.
                self.viewModel.cancelAutoCollapse()
            }
            return event
        }
    }

    // MARK: - Headless self-check (WAI_SELFCHECK)

    /// Drives the real Combine → window-sizing path through every state and asserts
    /// the resulting panel size. Catches the `@Published` staleness regression.
    func runLayoutSelfCheck() -> Bool {
        // 自检会走到 newConversation → 新会话建 AppServerBridge(.devDefault())，其中
        // ProviderSecret.apiKey() 查钥匙串——未签名 debug 二进制读签名版写入的项会弹
        // 授权框、离屏无人点 → 卡死（与 SnapshotRenderer 同款坑，同款豁免）。
        KeychainStore.bypass = true
        transitionCoordinator.animationsEnabled = false
        layoutScreenOverride = LayoutScreen(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            notchWidth: 221
        )
        var allOK = true

        func expect(_ label: String, _ want: CGSize) {
            let got = panel.frame.size
            let ok = abs(got.width - want.width) < 1 && abs(got.height - want.height) < 1
            allOK = allOK && ok
            let line = "[\(ok ? "PASS" : "FAIL")] \(label): got \(Int(got.width))×\(Int(got.height)), " +
                       "want \(Int(want.width))×\(Int(want.height))\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }

        /// 窗口几何与露出的内容必须同态，否则就是"展开黑壳 + 收束胶囊"那类同框错位。
        func expectContent(_ label: String, _ want: IslandViewModel.Mode) {
            let got = islandContentView.visibleStableMode
            let ok = got == want
            allOK = allOK && ok
            let shown = got.map { "\($0)" } ?? "转场中"
            FileHandle.standardError.write(
                "[\(ok ? "PASS" : "FAIL")] \(label): got \(shown), want \(want)\n".data(using: .utf8)!)
        }

        /// 输入框必须真能接到点击:命中测试落在输入框本身(而不是外壳/别的视图)。
        /// Host 摆位与可见外壳脱节时,输入框画得出来却点不中、打不了字。
        func expectComposerHittable(_ label: String) {
            func find(_ v: NSView) -> SubmittableTextView? {
                if let t = v as? SubmittableTextView { return t }
                for c in v.subviews { if let t = find(c) { return t } }
                return nil
            }
            var ok = false
            var detail = "no composer"
            if let content = panel.contentView, let input = find(content) {
                let center = input.convert(NSPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
                let hit = content.superview?.hitTest(center) ?? content.hitTest(center)
                ok = (hit === input || (hit?.isDescendant(of: input) ?? false))
                    && input.isEditable && input.isSelectable
                detail = "editable=\(input.isEditable) hit \(hit.map { String(describing: type(of: $0)) } ?? "nil") at \(center), "
                    + "content=\(content.bounds), host=\(islandContentView.expandedHostFrame)"
            }
            allOK = allOK && ok
            FileHandle.standardError.write("[\(ok ? "PASS" : "FAIL")] \(label): \(detail)\n".data(using: .utf8)!)
        }

        /// 验证同步自检路径不仅尺寸正确，真实呈现阶段也已经落稳。
        func expectPhase(_ label: String, _ want: IslandTransitionPhase) {
            let got = transitionCoordinator.phase
            let ok = got == want
            allOK = allOK && ok
            let line = "[\(ok ? "PASS" : "FAIL")] \(label): got \(got), want \(want)\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }

        let notchW = layoutScreen?.notchWidth ?? 0
        // 期望值与 targetFrame 同源：收束高度走 IslandGeometry（含用户偏移），
        // 展开态顶栏走 viewModel.titleBarHeight。
        let titleBar = viewModel.titleBarHeight
        let collapsed = CGSize(width: (IslandGeometry.leftWing + notchW + IslandGeometry.rightWing).rounded(),
                               height: IslandGeometry.collapsedHeight.rounded())
        let composer = CGSize(width: Layout.expandedWidth, height: (Layout.composerHeight + titleBar).rounded())
        let answering = CGSize(width: Layout.expandedWidth, height: (Layout.answeringHeight + titleBar).rounded())
        let composerOverlay = CGSize(
            width: Layout.expandedWidth,
            height: (Layout.composerHeight + Layout.overlayHeight + titleBar).rounded()
        )

        show()
        expect("launch → collapsed pill", collapsed)
        let fixedWidthAtLaunch = islandContentView.expandedHostSize.width == Layout.expandedWidth
        allOK = allOK && fixedWidthAtLaunch
        let fixedWidthLine = "[\(fixedWidthAtLaunch ? "PASS" : "FAIL")] " +
            "collapsed keeps expanded host at \(Int(islandContentView.expandedHostSize.width))pt\n"
        FileHandle.standardError.write(fixedWidthLine.data(using: .utf8)!)

        viewModel.expand()
        expect("tap pill → composer", composer)
        expectComposerHittable("tap pill → composer editable")
        expectPhase("tap pill → expanded phase", .expanded)

        viewModel.isBusy = true                       // submit() starts streaming
        expect("submit → answering grows", answering)

        viewModel.messages = [ChatMessage(role: .assistant, text: "结果")]
        viewModel.isBusy = false                      // stream finished, answer kept
        expect("done → stays answering", answering)
        expectComposerHittable("answering → composer takes clicks")

        // 回答中发送:等审批时排队;轮结束后排队的消息自动起轮。
        viewModel.isBusy = true
        viewModel.activeChat.pendingApproval = ApprovalRequest(command: "git push", cwd: nil) { _ in }
        viewModel.input = "排队的一句"
        viewModel.submit()
        let queuedOK = viewModel.activeChat.queuedInputs.count == 1 && viewModel.input.isEmpty
        viewModel.activeChat.pendingApproval = nil
        viewModel.isBusy = false
        let dispatched = viewModel.center.dispatchQueuedInput(viewModel.activeChat)
        let dispatchOK = dispatched && viewModel.activeChat.queuedInputs.isEmpty && viewModel.isBusy
            && viewModel.messages.last(where: { $0.role == .user })?.text == "排队的一句"
        viewModel.cancel()
        allOK = allOK && queuedOK && dispatchOK
        FileHandle.standardError.write(("[\(queuedOK ? "PASS" : "FAIL")] busy send while approval pending → queued\n"
            + "[\(dispatchOK ? "PASS" : "FAIL")] idle → queued message starts a turn\n").data(using: .utf8)!)

        viewModel.collapse()
        expect("collapse → pill again", collapsed)
        expectPhase("collapse → collapsed phase", .collapsed)

        viewModel.expand()
        expect("re-expand → keeps conversation (tall)", answering)

        viewModel.newConversation()
        // 多会话语义：newConversation 保留旧会话转后台、切到新会话 → 会话条出现，
        // 此后的展开态高度全部叠加会话条（strip=28）。开关关时验证回落。
        let strip = Layout.sessionStripHeight
        let composerStrip = CGSize(width: composer.width, height: (composer.height + strip).rounded())
        let overlayStrip = CGSize(width: composerOverlay.width,
                                  height: (composerOverlay.height + strip).rounded())
        expect("new conversation → composer + session strip", composerStrip)

        UserDefaults.standard.set(false, forKey: SettingsKeys.sessionStripEnabled)
        applyLayout(mode: .expanded, busy: viewModel.isBusy,
                    hasResponse: !viewModel.messages.isEmpty,
                    hasAttachments: !viewModel.attachments.isEmpty,
                    composerExtra: viewModel.composerExtraHeight,
                    hasComposerOverlay: viewModel.hasComposerOverlay,
                    hasSessionStrip: viewModel.showsSessionStrip, animated: false)
        expect("strip switch off → composer shrinks back", composer)
        UserDefaults.standard.set(true, forKey: SettingsKeys.sessionStripEnabled)
        applyLayout(mode: .expanded, busy: viewModel.isBusy,
                    hasResponse: !viewModel.messages.isEmpty,
                    hasAttachments: !viewModel.attachments.isEmpty,
                    composerExtra: viewModel.composerExtraHeight,
                    hasComposerOverlay: viewModel.hasComposerOverlay,
                    hasSessionStrip: viewModel.showsSessionStrip, animated: false)
        expect("strip switch on → composer + strip again", composerStrip)

        // 真实驱动 ViewModel 发布与 Combine 布局链：完整 `/resume` 回车必须把 Slash 原子替换为
        // Session Picker，窗口全程保持同一覆盖层高度（多会话下叠加会话条），不能先收成
        // 小 composer 再重新展开。
        viewModel.input = "/resume"
        viewModel.slashUpdate(for: viewModel.input)
        expect("/resume typing → slash overlay", overlayStrip)
        _ = viewModel.slashAccept()
        expect("/resume enter → session picker keeps overlay height", overlayStrip)
        viewModel.closeSessionPicker()
        expect("close session picker → composer", composerStrip)

        // 空闲回收只作用于后台侧聊且只转休眠：这里后台是主会话（永不回收），条不收；
        // 关掉前台这条侧聊才回到只有主会话 → 会话条整条收起、窗口高度同步收回。
        viewModel.center.reapIdleSessions(olderThan: 0)
        expect("idle reap never touches main → strip stays", composerStrip)
        viewModel.center.closeSession(viewModel.activeChat)
        expect("close side chat → back to main (has history), strip collapses", answering)
        viewModel.mainChat.transcript.removeAll()
        expect("main transcript cleared → composer", composer)

        // 审批卡：展开的卡最坏 239pt，比会话态的会话区高，窗口必须按覆盖层预留，
        // 否则顶栏与输入框被同时挤出岛外；收成细条即回落。
        viewModel.pendingApproval = ApprovalRequest(command: "git push origin main", cwd: nil) { _ in }
        expect("审批卡展开 → 覆盖层高度", composerOverlay)
        viewModel.approvalMinimized = true
        expect("审批卡收起 → 高度回落", composer)
        viewModel.pendingApproval = nil
        expect("审批卡消解 → 高度不变", composer)

        // 真实动画下的反向打断：展开刚起步就被收回，窗口尺寸与露出的内容必须同为收束态
        // （错位即"展开黑壳 + 收束胶囊"同框）。
        transitionCoordinator.animationsEnabled = true
        viewModel.collapse()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        expect("animated collapse settles", collapsed)
        viewModel.expand()
        // 不放行 runloop：展开动画已启动但 frame 还没推进，正是"瞬时提交抢不过在飞动画"的
        // 临界区（真实触发点 = 关设置窗那一两拍）。等一会儿再收反而测不到。
        viewModel.collapse()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        expect("expand interrupted by collapse → stays collapsed", collapsed)
        expectContent("expand interrupted by collapse → collapsed content", .collapsed)

        // 设置窗让位给岛（「导入岛」）：关窗退回 .accessory → app 失活、面板失 key
        // （keyWindow=nil / isActive=false），这一次不能把刚展开的岛收回去。
        viewModel.expand()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        expect("re-expand for handoff check", composer)
        NotificationCenter.default.post(name: .settingsWindowWillCloseForIsland, object: nil)
        handleFocusLoss(keyWindow: nil, appActive: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        expect("settings handoff → island stays expanded", composer)
        expectContent("settings handoff → expanded content", .expanded)
        // 同样的失焦、没有让位标记 → 照常收起（豁免只挡这一次，没弄坏原判定）。
        handleFocusLoss(keyWindow: nil, appActive: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        expect("plain focus loss → collapses", collapsed)
        transitionCoordinator.animationsEnabled = false

        // 用 24 个同步中间 frame 确定性模拟真实窗口动画：先在最终 680pt 宽度预热
        // 超长 Markdown，再隐藏正文并逐帧改变 Panel。每帧都强制父容器 layout，若窗口
        // 尺寸仍能回流到 TextKit，计数器会稳定捕获，而不是依赖异步动画时序。
        viewModel.collapse()
        viewModel.messages = [
            ChatMessage(role: .user, text: "性能自检"),
            ChatMessage(role: .assistant,
                        text: String(repeating: "**固定宽度** `TextKit` 长正文。\n\n", count: 500),
                        feedbackIntent: "性能自检"),
        ]
        islandContentView.showStable(mode: .expanded)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        islandContentView.layoutSubtreeIfNeeded()
        islandContentView.showChromeOnly()

        guard let screen = layoutScreen else { return false }
        let animationStart = targetFrame(mode: .collapsed, busy: false, hasResponse: true,
                                         hasAttachments: false, composerExtra: 0,
                                         hasComposerOverlay: false,
                                         hasSessionStrip: viewModel.showsSessionStrip, screen: screen)
        let animationEnd = targetFrame(mode: .expanded, busy: false, hasResponse: true,
                                       hasAttachments: false, composerExtra: 0,
                                       hasComposerOverlay: false,
                                       hasSessionStrip: viewModel.showsSessionStrip, screen: screen)
        IslandRenderInstrumentation.beginTransition()
        for step in 0...24 {
            let progress = CGFloat(step) / 24
            let frame = NSRect(
                x: animationStart.minX + (animationEnd.minX - animationStart.minX) * progress,
                y: animationStart.minY + (animationEnd.minY - animationStart.minY) * progress,
                width: animationStart.width + (animationEnd.width - animationStart.width) * progress,
                height: animationStart.height + (animationEnd.height - animationStart.height) * progress
            )
            panel.setFrame(frame, display: true)
            islandContentView.layoutSubtreeIfNeeded()
        }
        let metrics = IslandRenderInstrumentation.endTransition()
        transitionCoordinator.settle(mode: .collapsed,
                                     collapsedFrame: animationStart,
                                     expandedFrame: animationEnd)
        let noTransitionMarkdown = metrics.markdownRenderCount == 0
            && metrics.markdownLayoutCount == 0
        allOK = allOK && noTransitionMarkdown
        let markdownLine = "[\(noTransitionMarkdown ? "PASS" : "FAIL")] " +
            "24-frame markdown work: renders \(metrics.markdownRenderCount), " +
            "layouts \(metrics.markdownLayoutCount)\n"
        FileHandle.standardError.write(markdownLine.data(using: .utf8)!)

        FileHandle.standardError.write((allOK ? "ALL PASS\n" : "SOME FAILED\n").data(using: .utf8)!)
        return allOK
    }
}
