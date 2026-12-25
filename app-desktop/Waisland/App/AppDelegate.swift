import AppKit
import CEFBridge
import Carbon.HIToolbox

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var island: IslandWindowController?
    /// 主窗口:与岛共用一个会话中心,关掉只是隐藏。
    private var mainWindow: MainWindowController?
    /// 无界面冒烟模式下的视图模型(没有窗口)。
    private var headlessViewModel: IslandViewModel?
    /// 空闲会话回收的驱动定时器（每分钟扫一遍,后台闲置超时的会话整个关掉释放内存）。
    private var idleReaperTimer: Timer?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let relayURL = ProcessInfo.processInfo.environment["WAI_MOBILE_BRIDGE_E2E"], !relayURL.isEmpty {
            let code = ProcessInfo.processInfo.environment["WAI_MOBILE_BRIDGE_CODE"] ?? "ABCDE23456FGHIJ78923"
            Task { @MainActor in
                let ok = await MobileBridgeService.runHeadlessE2E(relayURL: relayURL, pairingCode: code)
                exit(ok ? 0 : 1)
            }
            return
        }
        // Headless self-test of the app-server bridge: `WAI_APPSERVER_TEST=1 …/Waisland`.
        if ProcessInfo.processInfo.environment["WAI_APPSERVER_TEST"] != nil {
            runAppServerSelfTest()
            return
        }
        // 只起回环 HTTP+MCP 服务、不开岛界面的无头模式:从 shell 直接测岛内工具,
        // 例如 `WAI_EVOLVE_SERVER_TEST=1 …/Waisland & curl :8731/health`。
        if ProcessInfo.processInfo.environment["WAI_EVOLVE_SERVER_TEST"] != nil {
            EventKitHTTPServer.shared.start()
            // 工单冒烟测试用:再挂一个没有窗口的视图模型,bot 由它起进程、跑轮次。
            if ProcessInfo.processInfo.environment["WAI_TICKETS_DIR"] != nil {
                let vm = IslandViewModel()
                vm.mainChat.permissionMode = .auto
                headlessViewModel = vm
                EventKitHTTPServer.shared.island = vm
            }
            AppDelegate.logEK("WAI_EVOLVE_SERVER_TEST: server-only mode (no UI)")
            return
        }

        DataLayout.migrateAtLaunch()              // 学到的数据搬进 ~/.wai/evolve,要赶在任何内核与脚本之前
        GeminiWireRetirement.run()                // 已存的 gemini 协议改成 chat(内核已删 gemini)
        ModelProviderMigration.run()              // 旧版三块模型配置折成提供商列表(只跑一次)
        NotificationManager.shared.configure()   // delegate + (re)request auth if enabled
        EventKitHTTPServer.shared.start()         // loopback bridge: native Reminders/Calendar for the model
        EvolveAutomationScheduler.shared.migrateLegacyLaunchAgentIfNeeded()
        kickoffEvolvePipeline()
        EvolveAutomationScheduler.shared.startIfEnabled() // App 存活期间每 6 小时固结
        WikiTickScheduler.shared.start()                  // 知识库每 30 分钟轻量消费收件箱(没活不调模型)
        WikiInboxWatcher.shared.start()                   // 每分钟列一次收件箱目录,有新文件就提前处理
        kickoffSkillScore()                       // Computer Playbook 成效校验:据 computer-events 实战 ok 率升/降级
        ActivityObserver.shared.startIfEnabled()  // L3 被动活动记忆:观察前台 app/标题(默认关,设置里开)
        if #available(macOS 14.4, *) {
            AudioTranscriber.shared.startIfEnabled()  // P0-A 声音传感器:系统音频→设备端转写(默认关)
        }
        EmbeddingService.shared.autoStartIfEnabled()   // 个人向量库服务(若已配置且勾选自启)
        ComputerUseSidecar.shared.bootstrapWorkspace() // 启动即把 ~/.wai/omniparser 环境写入(目录+脚本,不含 venv/模型)
        ComputerUseSidecar.shared.startIfEnabled()     // Computer Use 视觉兜底 sidecar(若开启且勾选自启)
        DispatchQueue.global(qos: .utility).async { AXWakeStore.sync() }  // AX 唤醒名单:装种子+并入上次的观察
        SkillStore.migrateDrafts()   // 草稿也被加载:把留在停用区 .drafts/ 的 WAI 草稿迁回技能根目录(在起内核之前)

        let center = SessionCenter()
        JobStore.recoverInterruptedRuns()
        center.backgroundTasks.attach(file: AppPaths.backgroundTasksFile)
        if let problem = DataLayout.problem { center.noteSystem(problem) }
        let controller = IslandWindowController(viewModel: IslandViewModel(center: center))
        // Live agent: our from-source wai-app-server → 模型 Provider 网关(URL/模型/协议全部来自设置)。
        // app-server (vs exec) gives token-streaming + real interactive approvals (Ask tier).
        controller.viewModel.agent = AppServerBridge(config: .devDefault())
        center.restoreMainSession()   // 主会话:启动即后台 resume 当前线程,换下来的旧线程接在会话区上面
        center.restoreResearchSessions()
        EventKitHTTPServer.shared.island = controller.viewModel   // 岛内工具认调用方、读侧聊、跑任务用
        NotificationManager.shared.island = controller.viewModel  // 点通知跳转到对应会话用
        // 知识库事件:主会话恢复是异步的,晚几秒再读,免得离线摘要卡片被 resume 回来的 transcript 盖掉。
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak controller] in
            guard let vm = controller?.viewModel else { return }
            WikiEventFeed.shared.start(island: vm)
            ObservationSignalFeed.shared.start(center: vm.center)
        }
        controller.show()
        island = controller

        let mainWindow = MainWindowController(center: center, island: controller.viewModel)
        center.presentMainWindow = { [weak mainWindow] in mainWindow?.show() }
        center.requestConfirm = { [weak mainWindow] request in
            mainWindow?.show()
            mainWindow?.navigation.confirm = request
        }
        self.mainWindow = mainWindow
        mainWindow.navigation.rightPanel.roll.center = center
        BrowserTools.panel = mainWindow.navigation.rightPanel   // WAI 的浏览器工具把标签开在这里
        TerminalTools.panel = mainWindow.navigation.rightPanel  // WAI 的终端工具把标签开在这里
        TerminalLogStore.pruneClosedSessions()                  // 清理 7 天前或超 100MB 的旧终端记录
        SpacesModel.navigation = mainWindow.navigation          // wai-space:// 链接切到空间页
        SpaceBridge.openExternal = { [weak panel = mainWindow.navigation.rightPanel] url in panel?.open(.web(url)) }
        mainWindow.navigation.spaces.start()                    // 盯着 ~/.wai/spaces,WAI 改页面时网页跟着重载
        mainWindow.navigation.rightPanel.restoreTabs()            // 上次退出时开着的网页与文件标签
        DesktopServices.shared.start()   // hook 接收端:首页画布的外部会话要用
        MobileBridgeService.shared.attach(center: center, services: .shared, runTracker: .shared)
        mainWindow.show()

        // 侧聊的收尾整理与空闲休眠:后台闲置超 15 分钟(可调)的侧聊掐断子进程转休眠,chip 留在条上;
        // 聊完空闲 5 分钟的交给后台分身整理。「空闲挂起」开关只管休眠(逐 tick 读设置,改档即时生效),
        // 收尾整理不受它影响;满员驱逐由 makeSession 兜底。主会话永不回收。
        idleReaperTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak controller] _ in
            Task { @MainActor in
                // 定时任务、通知与侧聊收尾共用这一个分钟表;任务到点即对主会话起一轮(主会话忙则下一分钟再看)。
                guard let vm = controller?.viewModel, !vm.center.schedulingPaused, !vm.center.isShuttingDown else { return }
                vm.center.rotateMainIfIdle()   // 主会话静置满 6 小时:收尾、换新线程、投交接(先于任务与通知)
                JobScheduler.tick(vm)
                vm.center.flushMainNotices()   // 静默时段结束后,攒着的知识库通知在这里投出
                vm.center.reapIdleSessions(hibernate: UserDefaults.standard.bool(forKey: SettingsKeys.idleSuspendEnabled))
                vm.center.tickTickets()        // 工单:重启后接着做、bot 空闲 1 小时休眠、在跑的轮次按 10/30 分钟提醒主会话
                // 记忆抽取(Phase 1)满一小时跑一次,不跟学习管线的 6 小时自动化开关走;没有该抽的线程就不起内核。
                // 挂在这个分钟表上:单独的一小时 Timer 在后台会被系统推迟,实测一两个小时都不触发。
                EvolvePipelineRunner.shared.extractMemoriesIfDue()
            }
        }
        JobStore.ensureProactiveCheck(model: JobModel.capture(center.mainChat))

        // Without a main menu, ⌘C/⌘V/⌘X/⌘A/⌘Z have no key-equivalent routing, so
        // copy/paste in the composer silently fail even though the text field
        // would respond. An Edit menu wires those commands to the first responder.
        installMainMenu()
        ContextMenuRouter.install()
        NSApp.servicesProvider = mainWindow

        // ⌥Space (rebindable in 快捷键) summons WAI from anywhere.
        ShortcutManager.shared.onSummon = { [weak controller] in controller?.summon() }
        ShortcutManager.shared.reloadSummon()
        ShortcutManager.shared.onCaptureRegion = { [weak mainWindow] in mainWindow?.captureRegion() }
        ShortcutManager.shared.reloadCaptureRegion()

        // Appshot:双 ⌘ 抓前台 app 截图 → 附到输入框并召唤岛(见 AppshotService)。
        AppshotService.shared.onCapture = { [weak controller] url in
            controller?.viewModel.attach(urls: [url], freshPaste: true)
            controller?.summon()
        }
        AppshotService.shared.startIfEnabled()

        if ProcessInfo.processInfo.environment["WAI_START_EXPANDED"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                controller.viewModel.expand()   // dev aid: screenshot the expanded layout
            }
        }
        if let value = ProcessInfo.processInfo.environment["WAI_OPEN_SETTINGS"] {
            // dev aid:主窗口弹出设置;值是分区名(如 agents)时直达该分区
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                mainWindow.showSettings(SettingsSection(rawValue: value))
            }
        }
        if ProcessInfo.processInfo.environment["WAI_TEST_BUSY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                controller.viewModel.isBusy = true   // dev aid: screenshot the open-eye state
            }
        }
        if ProcessInfo.processInfo.environment["WAI_TEST_TYPING"] != nil {
            // Run a turn, then "type" (synthetic keyDowns) during the post-done window;
            // the island must STAY expanded (auto-collapse cancelled by typing).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                controller.viewModel.input = "一句话回答:你好"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { controller.viewModel.submit() }
            }
            for d in stride(from: 9.0, through: 13.0, by: 1.0) {
                DispatchQueue.main.asyncAfter(deadline: .now() + d) {
                    if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: 0, context: nil,
                                                 characters: "a", charactersIgnoringModifiers: "a",
                                                 isARepeat: false, keyCode: 0) {
                        NSApp.postEvent(ev, atStart: false)
                    }
                }
            }
        }
        if ProcessInfo.processInfo.environment["WAI_TEST_FLOW"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                controller.viewModel.expand()
                controller.viewModel.input = "一句话回答:你好"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    controller.viewModel.submit()    // dev aid: exercise collapse→work→expand→collapse
                }
            }
        }
    }

    /// 内置浏览器的 Chromium 内核在跑时,先关掉所有网页标签再关内核(最多等 3 秒),再真正退出。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating || island?.viewModel.center.schedulingPaused == true { return .terminateLater }
        island?.viewModel.center.schedulingPaused = true
        // 右侧文件标签里有改了没存的:先在主窗口正中问「全部保存 / 不保存 / 取消」
        if let mainWindow, case let unsaved = mainWindow.navigation.rightPanel.unsavedFileSessions, !unsaved.isEmpty {
            mainWindow.show()
            let panel = mainWindow.navigation.rightPanel
            mainWindow.navigation.confirm = ConfirmRequest(
                title: unsaved.count == 1 ? "「\(unsaved[0].title)」改了还没存" : "有 \(unsaved.count) 个文件改了还没存",
                message: "退出前要存下吗？不保存的话，这些改动会丢掉。",
                confirmTitle: unsaved.count == 1 ? "保存" : "全部保存",
                destructive: false,
                secondaryTitle: "不保存",
                secondaryAction: { [weak self] in self?.confirmBusyTerminalsBeforeTermination(later: true) },
                onCancel: { [weak self] in self?.resumeAfterCancelledExit() },
                action: { [weak self] in
                    // 有存不进去的就不退,原因在那个标签的提示条上
                    if panel.saveAllFiles() {
                        self?.confirmBusyTerminalsBeforeTermination(later: true)
                    } else {
                        self?.resumeAfterCancelledExit()
                    }
                })
            return .terminateLater
        }
        return confirmBusyTerminalsBeforeTermination(later: false)
    }

    @MainActor
    private func resumeAfterCancelledExit() {
        if let center = island?.viewModel.center {
            center.schedulingPaused = false
            center.runNextWrapup()
            center.continueAfterSettle(center.mainChat)
        }
        NSApp.reply(toApplicationShouldTerminate: false)
    }

    /// 文件都处理完后,若还有正在跑命令的终端标签,再弹一次确认。
    @MainActor @discardableResult
    private func confirmBusyTerminalsBeforeTermination(later: Bool) -> NSApplication.TerminateReply {
        if let mainWindow, case let busy = mainWindow.navigation.rightPanel.busyTerminalSessions, !busy.isEmpty {
            mainWindow.show()
            mainWindow.navigation.confirm = ConfirmRequest(
                title: busy.count == 1 ? "终端 \(busy[0].sessionLabel) 里还有命令在跑" : "有 \(busy.count) 个终端里还有命令在跑",
                message: "现在退出会结束这些正在运行的命令。",
                confirmTitle: "仍要退出",
                destructive: true,
                onCancel: { [weak self] in self?.resumeAfterCancelledExit() },
                action: { [weak self] in self?.confirmBackgroundCommandsBeforeTermination(later: true) }
            )
            return .terminateLater
        }
        return confirmBackgroundCommandsBeforeTermination(later: later)
    }

    /// 还有命令在后台跑:退出会把它们一起停掉,先问一句。
    @MainActor @discardableResult
    private func confirmBackgroundCommandsBeforeTermination(later: Bool) -> NSApplication.TerminateReply {
        if let mainWindow, let center = island?.viewModel.center, center.backgroundCommandTotal > 0 {
            let count = center.backgroundCommandTotal
            mainWindow.show()
            mainWindow.navigation.confirm = ConfirmRequest(
                title: count == 1 ? "还有 1 条命令在后台跑" : "还有 \(count) 条命令在后台跑",
                message: "现在退出会停掉它们，跑完的结果也收不到了。",
                confirmTitle: "仍要退出",
                destructive: true,
                onCancel: { [weak self] in self?.resumeAfterCancelledExit() },
                action: { [weak self] in self?.finishTermination(later: true) }
            )
            return .terminateLater
        }
        return finishTermination(later: later)
    }

    /// 存标签、先藏起全部窗口、关浏览器内核,然后真退出。`later` 为 true 时补回复。
    @MainActor @discardableResult
    private func finishTermination(later: Bool) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        MobileBridgeService.shared.stop()
        mainWindow?.navigation.rightPanel.prepareForTermination()
        idleReaperTimer?.invalidate()
        island?.viewModel.center.isShuttingDown = true
        WikiTickScheduler.shared.stop(wait: true)
        EvolveAutomationScheduler.shared.stop()
        EvolvePipelineRunner.shared.stopAll(permanent: true)
        hideWindowsForTermination()
        guard WAICEFRuntime.isRunning else {
            if later { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateNow
        }
        BrowserRuntime.shutdown { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// 确认退出后立即藏起所有可见窗口，避免 CEF 收尾期间界面停留在屏幕上。
    @MainActor
    private func hideWindowsForTermination() {
        island?.hideForTermination()
        TeachCapsuleController.shared.hide()
        AgentCursorOverlay.shared.hide()
        for window in NSApp.windows where window.isVisible {
            window.orderOut(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 不留孤儿进程:所有子进程/服务随 app 退出(下次启动按开关自动拉起)。
        idleReaperTimer?.invalidate()
        EmbeddingService.shared.stop()
        EvolveAutomationScheduler.shared.stop()
        WikiTickScheduler.shared.stop(wait: true)
        WikiInboxWatcher.shared.stop()
        WikiEventFeed.shared.stop()
        EvolvePipelineRunner.shared.stopAll(permanent: true)
        ComputerUseSidecar.shared.stop()                       // 视觉兜底 sidecar(强退/崩溃另有父进程守望兜底)
        island?.viewModel.center.shutdownAllSessions()   // 全部并行会话的 wai 内核 helper(148M,别留孤儿)
        mainWindow?.navigation.rightPanel.tearDownAllTerminals()   // 关掉所有内置终端子进程组,不留孤儿
        DesktopServices.shared.shutdown()                  // hook 接收端
        ActivityObserver.shared.stop()
        if #available(macOS 14.4, *) { AudioTranscriber.shared.stop() }   // 停 tap,在飞段丢弃
        RecordingService.shared.stop()
        TeachCapsuleController.shared.hide()
        AppshotService.shared.stop()
        AgentCursorOverlay.shared.hide()
        island?.viewModel.voice.stopListening()   // 停掉麦克风/识别会话,不带进关机流程
        mainWindow?.surface.voice.stopListening()
    }

    /// 点 Dock 图标(或在访达里再次打开 app):主窗口到前台。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow?.show()
        return false
    }

    // MARK: - waisland:// URL scheme → native EventKit (runs in THIS GUI process,
    // so TCC attributes to Waisland and the permission prompt actually fires).

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "waisland" { handleWaiURL(url) }
    }

    private func handleWaiURL(_ url: URL) {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let q = Dictionary((comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                           uniquingKeysWith: { a, _ in a })
        let action = url.host ?? ""
        Task { @MainActor in
            let outcome: EventKitService.Outcome
            switch action {
            case "reminder":
                outcome = await EventKitService.shared.addReminder(ToolArgs(q))
            case "event":
                outcome = await EventKitService.shared.addEvent(ToolArgs(q))
            default:
                Self.logEK("未知 action: \(action)"); return
            }
            Self.logEK("\(action): \(outcome.ok ? "OK" : "FAIL") — \(outcome.message)")
        }
    }

    /// Lightweight stderr log for the EventKit bridge (errors / startup). Goes to
    /// the unified log when launched via LaunchServices.
    static func logEK(_ s: String) {
        FileHandle.standardError.write(Data("[wai-eventkit] \(s)\n".utf8))
    }

    /// 启动后在后台执行一轮学习，管线用文件锁避免与其他运行重叠。
    private func kickoffEvolvePipeline() {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled) else { return }
        EvolvePipelineRunner.shared.run(after: 5)
    }

    /// Computer Playbook 成效校验:据 ~/.wai/computer-events 的实战 ok 率升「已验证」
    /// 或标记需完善。独立于自进化开关(只读 computer-events + 已采纳 Playbook;无数据则
    /// 自动 no-op)。错开 evolve 5s,延后到 8s 跑,避开启动高峰。
    private func kickoffSkillScore() {
        guard let script = AppPaths.toolScript("skysight/skill_score.py") else { return }
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 8) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, "--quiet"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    /// Build a minimal main menu. 纯岛模式下没有菜单栏,但 NSApp.mainMenu 仍负责快捷键路由:
    /// 没有它 ⌘C/⌘V/⌘X/⌘A/⌘Z 到不了输入框;主窗口开着时它就是菜单栏。
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        let settings = appMenu.addItem(withTitle: "设置…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 WAI",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(.separator())
        let showMain = windowMenu.addItem(withTitle: "主窗口", action: #selector(showMainWindow(_:)), keyEquivalent: "0")
        showMain.target = self
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @MainActor @objc private func showMainWindow(_ sender: Any?) {
        mainWindow?.show()
    }

    @MainActor @objc private func showSettings(_ sender: Any?) {
        mainWindow?.showSettings()
    }

    /// Drive one turn through AppServerBridge and print the stream — verifies the
    /// JSON-RPC client (and, with WAI_APPSERVER_TEST=ask, the approval round-trip).
    private func runAppServerSelfTest() {
        EventKitHTTPServer.shared.start()
        var cfg = AppServerBridge.Config.devDefault()
        let askMode = ProcessInfo.processInfo.environment["WAI_APPSERVER_TEST"] == "ask"
        cfg.permission = askMode ? .ask : .bypass
        let bridge = AppServerBridge(config: cfg)
        let prompt = ProcessInfo.processInfo.environment["WAI_TEST_PROMPT"] ?? (askMode
            ? "用 shell 运行 touch ~/wai_island_test.txt 创建文件,直接执行。"
            : "一句话:你叫什么?")
        FileHandle.standardError.write(Data("WAI_TEST start (mode=\(askMode ? "ask" : "bypass"))\n".utf8))
        Task {
            for await event in bridge.reply(to: prompt) {
                switch event {
                case .token(let t):
                    FileHandle.standardError.write(Data(t.utf8))
                case .replaceText(let text):
                    FileHandle.standardError.write(Data("\n[replace]\n\(text)\n".utf8))
                case .image(let path):
                    FileHandle.standardError.write(Data("\n[image] \(path)\n".utf8))
                case .status(let s):
                    FileHandle.standardError.write(Data("\n[status] \(s)\n".utf8))
                case .panelObjects: break
                case .step(let step):
                    FileHandle.standardError.write(Data("\n[step] \(step.title) \(String(describing: step.state))\n".utf8))
                case .segmentSealed(let seg):
                    FileHandle.standardError.write(Data("\n[segment] \(seg.prefix(40))\n".utf8))
                case .approval(let req):
                    FileHandle.standardError.write(Data("\nWAI_TEST APPROVAL: \(req.command)\n".utf8))
                    req.respond(approve: true)
                case .userInput(let req):
                    let heads = req.questions.map(\.header).joined(separator: ", ")
                    FileHandle.standardError.write(Data("\nWAI_TEST USER_INPUT: \(heads)\n".utf8))
                    req.respond([:])   // 自测里直接空答解挂
                case .contextUsage, .userMessage, .execReport, .stepParent: break
                case .tellUser(let text):
                    FileHandle.standardError.write(Data("\n[tell_user] \(text)\n".utf8))
                case .compaction(let state):
                    FileHandle.standardError.write(Data("\n[compaction] \(String(describing: state))\n".utf8))
                case .turnStarted(_, let turnID):
                    FileHandle.standardError.write(Data("\n[turn] \(turnID)\n".utf8))
                case .error(let e):
                    FileHandle.standardError.write(Data("\nWAI_TEST ERROR: \(e)\n".utf8))
                case .interrupted: exit(1)
                case .done:
                    FileHandle.standardError.write(Data("\nWAI_TEST DONE\n".utf8))
                    exit(0)
                }
            }
            exit(0)
        }
    }
}
