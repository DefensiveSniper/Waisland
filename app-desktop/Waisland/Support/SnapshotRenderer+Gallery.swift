import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// README 图集,产物名以 `gallery-` 开头,数据全部虚构。
    /// 动效按真实时间逐帧落进同名文件夹,连同每帧时长清单交给 ffmpeg 合成 GIF。
    @MainActor
    static func snapshotGallery(dir: URL) {
        galleryIsland(expanded: false, dir: dir)
        galleryIsland(expanded: true, dir: dir)
        galleryHome(dir: dir)
        gallerySession(dir: dir)
        galleryDocuments(dir: dir)
        galleryMarquee(dir: dir)
        galleryBrowser(dir: dir)
    }

    /// 逐帧:先 `step` 推进剧情,再等一帧的时间、`render` 截图。清单记下每帧实际停留多久,GIF 与真实动效同速
    @MainActor
    static func recordFrames(_ name: String, dir: URL, count: Int, fps: Double = 15,
                             step: (Int) -> Void, render: () -> NSBitmapImageRep?) {
        let folder = dir.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var list = ""
        var shotAt: Date?
        var lastFile = ""
        for index in 0..<count {
            step(index)
            RunLoop.current.run(until: Date().addingTimeInterval(1 / fps))
            guard let png = render()?.representation(using: .png, properties: [:]) else { continue }
            let now = Date()
            if let shotAt { list += String(format: "duration %.3f\n", now.timeIntervalSince(shotAt)) }
            shotAt = now
            lastFile = String(format: "frame-%03d.png", index)
            try? png.write(to: folder.appendingPathComponent(lastFile))
            list += "file '\(lastFile)'\n"
        }
        // concat 不认最后一条的时长,末帧再列一次
        list += String(format: "duration %.3f\n", 1.2) + "file '\(lastFile)'\n"
        try? list.write(to: folder.appendingPathComponent("frames.txt"), atomically: true, encoding: .utf8)
    }

    /// `scale` 为 nil 时按屏幕倍率;整窗动图用 1x,截一帧快得多,也正好是 GIF 的尺寸
    @MainActor
    static func renderWindow(_ window: NSWindow, scale: CGFloat? = nil) -> NSBitmapImageRep? {
        guard let frameView = window.contentView?.superview else { return nil }
        frameView.layoutSubtreeIfNeeded()
        let bounds = frameView.bounds
        let rep: NSBitmapImageRep?
        if let scale {
            rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale),
                                   pixelsHigh: Int(bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
            rep?.size = bounds.size
        } else {
            rep = frameView.bitmapImageRepForCachingDisplay(in: bounds)
        }
        guard let rep else { return nil }
        frameView.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    // MARK: - 刘海场景里的岛

    @MainActor
    private static func galleryIsland(expanded: Bool, dir: URL) {
        let name = expanded ? "gallery-island-expanded" : "gallery-island-collapsed"
        guard wanted(name) else { return }
        let vm = IslandViewModel()
        vm.isBusy = true
        vm.activity = expanded ? "编辑文件…" : "运行 swift test…"
        let done = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        done.messages = [ChatMessage(role: .user, text: "查竞品定价")]
        done.unread = true
        let waiting = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        waiting.messages = [ChatMessage(role: .user, text: "重构评审")]
        waiting.pendingApproval = ApprovalRequest(command: "git push", cwd: nil) { _ in }
        vm.chatSessions.append(contentsOf: [done, waiting])

        let reply = ChatMessage(role: .assistant, text: "", isStreaming: true, steps: [
            AgentStep(id: "g1", title: "读取 PermissionsSettingsTab.swift", state: .done),
            AgentStep(id: "g2", title: "搜索 “writeOnly”", state: .done),
            AgentStep(id: "g3", title: "修改 CalendarAccess.swift", state: .done),
            AgentStep(id: "g4", title: "运行 swift test", state: .done),
        ])
        if expanded {
            vm.mode = .expanded
            vm.messages = [ChatMessage(role: .user, text: "权限面板的日历判定改成 writeOnly 兼容"), reply]
        } else {
            vm.mode = .collapsed
        }

        let pill = CGSize(width: IslandGeometry.leftWing + vm.notchWidth + IslandGeometry.rightWing,
                          height: IslandGeometry.collapsedHeight)
        let open = CGSize(width: Layout.expandedWidth,
                          height: Layout.answeringHeight + Layout.sessionStripHeight + vm.titleBarHeight)
        let size = expanded ? open : pill
        let sceneSize = CGSize(width: expanded ? 1_100 : 960, height: expanded ? size.height + 64 : 108)
        let scene = GalleryNotchScene(frame: NSRect(origin: .zero, size: sceneSize),
                                      menuBarHeight: max(vm.notchHeight, 32))
        // 收束态的刘海在屏幕正中,左翼宽右翼窄;展开态整体居中,与 targetFrame 一致
        let x = expanded ? (sceneSize.width - size.width) / 2
            : sceneSize.width / 2 - vm.notchWidth / 2 - IslandGeometry.leftWing
        let content = IslandContentView(viewModel: vm)
        content.frame = NSRect(x: x.rounded(), y: sceneSize.height - size.height, width: size.width, height: size.height)
        content.updateStableSizes(collapsed: pill, expanded: open)
        content.showStable(mode: vm.mode)
        scene.addSubview(content)

        let panel = NSPanel(contentRect: scene.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.contentView = scene
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        // 展开态:先逐字流出回复,写完后停在「完成」;收束态只录精灵与状态点的循环
        let full = Self.galleryReply
        let streamFrames = expanded ? 54 : 0
        recordFrames(name, dir: dir, count: expanded ? streamFrames + 30 : 43, fps: 12) { index in
            guard expanded else { return }
            if index < streamFrames {
                reply.text = String(full.prefix(full.count * (index + 1) / streamFrames))
            } else if index == streamFrames {
                reply.text = full
                reply.isStreaming = false
                vm.isBusy = false
                vm.activity = ""
            }
        } render: {
            scene.layoutSubtreeIfNeeded()
            guard let rep = scene.bitmapImageRepForCachingDisplay(in: scene.bounds) else { return nil }
            scene.cacheDisplay(in: scene.bounds, to: rep)
            return rep
        }
    }

    private static let galleryReply = """
        改好了：`.writeOnly` 也算已授权，只在读日程时再提示补全权限。`swift test` 全部通过。
        """

    // MARK: - 主窗口

    /// 首页:等你处理四件(审批、提问、两条知识库投稿),四项在跑,接下来的任务与日程。
    /// 动效:先放着一条投稿(碎成粒子飘走),再收录一条(抽成一条飞进侧边栏的主会话)
    @MainActor
    private static func galleryHome(dir: URL) {
        guard wanted("gallery-home") else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let now = Date()
        let project = NSHomeDirectory() + "/Projects/aurora"

        let host = BotCluster(directory: scratch)
        let center = SessionCenter(botCluster: host)
        center.mainChat.messages = [ChatMessage(role: .user, text: "这周 aurora 1.4 发版，你帮我盯着")]

        func ticket(_ id: String, _ title: String, started: TimeInterval) -> ChatSession {
            var record = Ticket(id: id, title: title, task: title, directory: project,
                                model: nil, effort: nil, permission: "auto",
                                createdAt: now.addingTimeInterval(-started - 60))
            record.lastWokenAt = now.addingTimeInterval(-started)
            record.lastTurnStartedAt = now.addingTimeInterval(-started)
            let session = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
            session.customTitle = title
            session.ticketID = id
            session.isBusy = true
            host.insert(record, chat: session)
            host.turnStartedAt[id] = now.addingTimeInterval(-started)
            return session
        }
        func steps(_ titles: [String], running: String) -> [AgentStep] {
            titles.enumerated().map { AgentStep(id: "s\($0.offset)", title: $0.element, state: .done) }
                + [AgentStep(id: "run", title: running, state: .running)]
        }
        let check = ticket("g-check", "1.4 发版检查", started: 820)
        check.messages = [ChatMessage(role: .user, text: "1.4 发版检查"),
                          ChatMessage(role: .assistant, text: "", steps: steps(
                            ["读取 CHANGELOG.md", "运行 swift build -c release", "读取 Package.resolved"],
                            running: "运行 swift test…"))]
        let notes = ticket("g-notes", "写发版说明", started: 300)
        notes.messages = [ChatMessage(role: .user, text: "写发版说明")]
        let push = ApprovalRequest(command: "git push origin release/1.4", cwd: project,
                                   reason: "来自工单「写发版说明」") { _ in }
        notes.pendingApproval = push
        center.mainChat.pendingApproval = push

        let trip = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        trip.customTitle = "四月京都行程"
        trip.messages = [ChatMessage(role: .user, text: "四月京都行程")]
        trip.pendingUserInput = UserInputRequest(questions: [
            UserInputQuestion(id: "q", header: "住宿", question: "住河原町还是祇园？", isSecret: false,
                              options: [UserInputOption(label: "河原町", description: ""),
                                        UserInputOption(label: "祇园", description: "")]),
        ]) { _ in }
        let earbuds = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        earbuds.customTitle = "降噪耳机对比"
        earbuds.messages = [ChatMessage(role: .user, text: "降噪耳机对比"),
                            ChatMessage(role: .assistant, text: "三款的对比表整理好了")]
        earbuds.unread = true
        earbuds.lastActivityAt = now.addingTimeInterval(-25 * 60)
        center.chatSessions += [trip, earbuds]

        let live = LiveAgentRegistry(originatorReader: { _ in nil })
        func feed(_ source: HookSource, _ id: String, ago: TimeInterval, prompt: String,
                  tool: String, summary: String, configure: (inout HookEvent) -> Void = { _ in }) {
            var start = HookEvent(source: source, event: "SessionStart", sessionId: id, cwd: project, sessionSource: "startup")
            configure(&start)
            live.apply(start, now: now.addingTimeInterval(-ago))
            live.apply(HookEvent(source: source, event: "UserPromptSubmit", sessionId: id, cwd: project, prompt: prompt),
                       now: now.addingTimeInterval(-ago + 2))
            var event = HookEvent(source: source, event: "PreToolUse", sessionId: id, cwd: project)
            event.toolName = tool
            event.toolSummary = summary
            live.apply(event, now: now.addingTimeInterval(-4))
        }
        feed(.claude, "g-claude", ago: 1_500, prompt: "补导出模块的单测", tool: "Bash", summary: "swift test --filter Export",
             configure: { $0.entrypoint = "cli" })
        feed(.codex, "g-codex", ago: 900, prompt: "升级图表依赖", tool: "Bash", summary: "swift package update",
             configure: { $0.bundleId = "com.openai.codex" })

        let calendar = Calendar.current
        func today(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now
        }
        let jobs = [
            ScheduledJob(id: "g-brief", title: "早报", schedule: .daily(times: ["08:30"]), prompt: "",
                         lastRunAt: today(8, 30), lastResult: "早报已发到主会话"),
            ScheduledJob(id: ScheduledJob.proactiveCheckID, title: "主动检查", schedule: .interval(everyMinutes: 30),
                         prompt: "", lastRunAt: now.addingTimeInterval(-18 * 60)),
            ScheduledJob(id: "g-nightly", title: "aurora 夜间构建", schedule: .daily(times: ["23:00"]), prompt: ""),
        ]
        let agenda = AgendaSnapshot(entries: [
            AgendaEntry(id: "review", kind: .event, title: "设计评审", start: now.addingTimeInterval(80 * 60),
                        end: now.addingTimeInterval(140 * 60), allDay: false),
            AgendaEntry(id: "gym", kind: .event, title: "游泳", start: now.addingTimeInterval(4 * 3600),
                        end: now.addingTimeInterval(5 * 3600), allDay: false),
            AgendaEntry(id: "rent", kind: .reminder, title: "交房租", start: nil, end: nil, allDay: false),
        ])
        let digest = HomeDigest(learnedToday: 2, profileChanges: [HomeDigest.dayString(now.addingTimeInterval(-4 * 3600)): [
            .init(op: .added, value: "发版前习惯先跑一遍 release 构建"),
            .init(op: .updated, value: "主力项目是 aurora（Swift 记账应用）", previous: "主力项目是 aurora"),
        ]])
        let sources = HomeBoardModel.Sources(
            jobs: { jobs }, proactivity: { .high },
            evolve: { EvolveRun(at: now.addingTimeInterval(-4 * 3600), distilled: 1) },
            evolveAutomation: { true },
            agenda: { agenda },
            digest: { digest },
            lastVisit: { now.addingTimeInterval(-2 * 3600) })
        var held = [
            WikiBridge.HeldItem(id: "g-held-1", agent: "codex", target: "pages/topics/SwiftData 迁移笔记.md",
                                op: "new", reason: "新建页面"),
            WikiBridge.HeldItem(id: "g-held-2", agent: "claude-code", target: "pages/projects/aurora iCloud 同步.md",
                                op: "revise", reason: "补充"),
        ]
        let queue = WikiHeldQueue(sources: .init(load: { held },
                                                 approve: { id in held.removeAll { $0.id == id }; return true }),
                                  items: held)
        let services = DesktopServices(liveAgents: live, wikiHeld: queue, sideChats: gallerySideChats(now: now))
        let navigation = DesktopNavigation()
        navigation.page = .home
        RunTracker.shared.preview([])
        let root = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
            .environmentObject(services)
            .environment(\.homeBoardSources, sources)
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(1.4))
        window.repositionTrafficLights()

        let effects = HomeExitEffects.shared
        recordFrames("gallery-home", dir: dir, count: 96) { index in
            if index == 22 { effects.requests.send(("g-held-1", false)) }
            if index == 50 { effects.requests.send(("g-held-2", true)) }
        } render: { renderWindow(window, scale: 1) }
    }

    /// 主会话 + 右侧面板:查完问题、提交,再把改过的文件在右边打开
    @MainActor
    private static func gallerySession(dir: URL) {
        guard wanted("gallery-session") || wanted("gallery-mention") else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // 出图脚本换了家目录(CFFIXED_USER_HOME)时,示例项目放进家目录,路径显示成用户常见的样子
        let fakeHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil
        let project = fakeHome
            ? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Projects/aurora", isDirectory: true)
            : scratch.appendingPathComponent("aurora", isDirectory: true)
        writeGalleryProject(project)
        defer { if fakeHome { try? FileManager.default.removeItem(at: project) } }

        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        let savedList = defaults.object(forKey: FileTabNSView.listCollapsedKey)
        defaults.set(520, forKey: DesktopRightDock.widthKey)
        defaults.set(true, forKey: FileTabNSView.listCollapsedKey)
        defer {
            defaults.set(savedWidth, forKey: DesktopRightDock.widthKey)
            defaults.set(savedList, forKey: FileTabNSView.listCollapsedKey)
        }

        let now = Date()
        let center = SessionCenter(botCluster: BotCluster(directory: scratch.appendingPathComponent("tickets")))
        center.mainChat.messages = gallerySessionTranscript(now: now)
        let side = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        side.customTitle = "降噪耳机对比"
        side.messages = [ChatMessage(role: .user, text: "降噪耳机对比", createdAt: now.addingTimeInterval(-25 * 60))]
        side.lastActivityAt = now.addingTimeInterval(-25 * 60)
        side.unread = true
        center.chatSessions.append(side)

        let navigation = DesktopNavigation()
        let services = DesktopServices(liveAgents: LiveAgentRegistry(originatorReader: { _ in nil }),
                                       wikiHeld: WikiHeldQueue(sources: .fixed([]), items: []),
                                       sideChats: gallerySideChats(now: now))
        let surface = SurfaceState(center: center)
        let controller = DesktopWindowViewController(surface: surface, navigation: navigation,
                                                     services: services) { _ in }
        let window = MainWindow.make(contentViewController: controller)
        // 会话栏留够宽,输入框底栏的模型名不被折叠
        window.setContentSize(NSSize(width: 1440, height: MainWindow.defaultContentSize.height))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        window.repositionTrafficLights()

        let router = TranscriptLinkRouter(baseDirectories: [project], panel: navigation.rightPanel)
        _ = router.openInlineCode("Sources/Export/CSVWriter.swift")
        RunLoop.current.run(until: Date().addingTimeInterval(1.6))
        if wanted("gallery-session"), let rep = renderWindow(window) {
            try? rep.representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("gallery-session.png"))
        }
        if wanted("gallery-mention") { galleryMention(window: window, surface: surface, dir: dir) }
    }

    /// 输入框打「@」弹出的候选:右侧面板的标签与别的应用的窗口,只截输入框与候选这一块
    @MainActor
    private static func galleryMention(window: NSWindow, surface: SurfaceState, dir: URL) {
        func icon(_ path: String) -> NSImage { NSWorkspace.shared.icon(forFile: path) }
        AppWindows.fixture = [
            TabMention(window: .init(app: "备忘录", pid: 1, number: 90_001, onScreen: true),
                       title: "1.4 发版清单", icon: icon("/System/Applications/Notes.app")),
            TabMention(window: .init(app: "终端", pid: 2, number: 90_002, onScreen: true),
                       title: "aurora — zsh — 120×32", icon: icon("/System/Applications/Utilities/Terminal.app")),
            TabMention(window: .init(app: "预览", pid: 3, number: 90_003, onScreen: false),
                       title: "定价页设计稿.pdf", icon: icon("/System/Applications/Preview.app")),
        ]
        defer { AppWindows.fixture = nil }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        guard let content = window.contentView, let pane = find(DesktopSessionPaneNSView.self, in: content) else { return }
        surface.input = "@"
        pane.tabMentionsForTesting.update((location: 0, query: ""))
        pane.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        guard let frameView = content.superview, let rep = renderWindow(window),
              let menu = find(TabMentionPanelNSView.self, in: content),
              let composer = find(ComposerBarNSView.self, in: pane) else { return }
        let area = menu.convert(menu.bounds, to: frameView).union(composer.convert(composer.bounds, to: frameView))
            .insetBy(dx: -28, dy: -24).intersection(frameView.bounds)
        let scale = CGFloat(rep.pixelsWide) / frameView.bounds.width
        let crop = CGRect(x: area.minX * scale, y: (frameView.bounds.height - area.maxY) * scale,
                          width: area.width * scale, height: area.height * scale).integral
        guard let image = rep.cgImage?.cropping(to: crop) else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent("gallery-mention.png"))
    }

    @MainActor
    private static func gallerySideChats(now: Date) -> SideChatHistory {
        SideChatHistory.fixed([
            .init(id: "g-closed-1", title: "SwiftData 迁移方案", lastActivityAt: now.addingTimeInterval(-2 * 86_400)),
            .init(id: "g-closed-2", title: "App Store 截图文案", lastActivityAt: now.addingTimeInterval(-4 * 86_400)),
            .init(id: "g-closed-3", title: "周末露营装备清单", lastActivityAt: now.addingTimeInterval(-6 * 86_400)),
        ])
    }

    private static func gallerySessionTranscript(now: Date) -> [ChatMessage] {
        func at(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }
        let lookup = [
            AgentStep(id: "a1", title: "读取 Sources/Export/CSVWriter.swift", state: .done),
            AgentStep(id: "a2", title: "搜索 “NumberFormatter”", state: .done),
            AgentStep(id: "a3", title: "修改 Sources/Export/CSVWriter.swift", state: .done),
            AgentStep(id: "a4", title: "运行 swift test", state: .done),
        ]
        let commit = [
            AgentStep(id: "b1", title: "运行 git add Sources/Export Tests/ExportTests", state: .done),
            AgentStep(id: "b2", title: "运行 git commit", state: .done),
        ]
        return [
            ChatMessage(role: .user, text: "aurora 导出 CSV 时，金额列偶尔会丢掉小数，帮我查一下", createdAt: at(14)),
            ChatMessage(role: .assistant, text: """
                找到了。`CSVWriter` 用的 `NumberFormatter` 没有固定小数位，金额是整数时会写成 `12`，\
                导入记账软件时这一列就被当成整数。

                改法是把小数位固定成两位，并补一条测试：

                ```swift
                formatter.minimumFractionDigits = 2
                formatter.maximumFractionDigits = 2
                ```

                `swift test --filter CSVWriterTests` 已经全部通过。要提交吗？
                """, steps: lookup, segmentStepMarks: [], createdAt: at(13), finishedAt: at(11)),
            ChatMessage(role: .user, text: "提交吧，再把 CSVWriter.swift 打开给我看看", createdAt: at(3)),
            ChatMessage(role: .assistant, text: """
                已提交 `fix(export): 金额列固定两位小数`，文件在右边打开了。
                """, steps: commit, createdAt: at(2), finishedAt: at(2)),
        ]
    }

    private static func writeGalleryProject(_ root: URL) {
        let fm = FileManager.default
        let export = root.appendingPathComponent("Sources/Export", isDirectory: true)
        try? fm.createDirectory(at: export, withIntermediateDirectories: true)
        let files: [String: String] = [
            "CSVWriter.swift": """
                import Foundation

                /// 把账目写成 CSV。金额固定两位小数，日期用 ISO 8601。
                struct CSVWriter {
                    var delimiter: Character = ","

                    private let formatter: NumberFormatter = {
                        let formatter = NumberFormatter()
                        formatter.numberStyle = .decimal
                        formatter.usesGroupingSeparator = false
                        formatter.minimumFractionDigits = 2
                        formatter.maximumFractionDigits = 2
                        return formatter
                    }()

                    func write(_ entries: [Entry]) -> String {
                        var lines = ["date,category,note,amount"]
                        for entry in entries {
                            let amount = formatter.string(from: entry.amount as NSDecimalNumber) ?? "0.00"
                            let fields = [
                                entry.date.formatted(.iso8601.year().month().day()),
                                entry.category.name,
                                escape(entry.note),
                                amount,
                            ]
                            lines.append(fields.joined(separator: String(delimiter)))
                        }
                        return lines.joined(separator: "\\n")
                    }

                    private func escape(_ field: String) -> String {
                        guard field.contains(delimiter) || field.contains("\\"") else { return field }
                        return "\\"" + field.replacingOccurrences(of: "\\"", with: "\\"\\"") + "\\""
                    }
                }

                """,
            "JSONWriter.swift": "import Foundation\n\nstruct JSONWriter {}\n",
            "ExportOptions.swift": "import Foundation\n\nstruct ExportOptions {}\n",
            "Exporter.swift": "import Foundation\n\nenum Exporter {}\n",
        ]
        for (name, text) in files {
            try? text.write(to: export.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
}

/// 刘海屏顶部的一截:墙纸、菜单栏与右侧状态栏,岛作为子视图贴在顶边。
/// 配色取 Pantone 2767 C / 7462 C / 3125 C。
private final class GalleryNotchScene: NSView {
    private let menuBarHeight: CGFloat

    init(frame: NSRect, menuBarHeight: CGFloat) {
        self.menuBarHeight = menuBarHeight
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let navy = NSColor(srgbRed: 0x13 / 255, green: 0x29 / 255, blue: 0x4B / 255, alpha: 1)
        let blue = NSColor(srgbRed: 0x00 / 255, green: 0x55 / 255, blue: 0x8C / 255, alpha: 1)
        let teal = NSColor(srgbRed: 0x00 / 255, green: 0xAE / 255, blue: 0xC7 / 255, alpha: 1)
        NSGradient(colors: [navy, blue], atLocations: [0, 1], colorSpace: .sRGB)?.draw(in: bounds, angle: -20)
        let glow = NSPoint(x: bounds.width * 0.78, y: -bounds.height * 0.2)
        NSGradient(starting: teal.withAlphaComponent(0.5), ending: teal.withAlphaComponent(0))?
            .draw(fromCenter: glow, radius: 0, toCenter: glow, radius: bounds.width * 0.55, options: [])

        let bar = NSRect(x: 0, y: bounds.height - menuBarHeight, width: bounds.width, height: menuBarHeight)
        NSColor.black.withAlphaComponent(0.3).setFill()
        bar.fill()

        let regular: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white.withAlphaComponent(0.92)]
        var bold = regular
        bold[.font] = NSFont.systemFont(ofSize: 13, weight: .bold)
        var x: CGFloat = 20
        for (index, item) in ["访达", "文件", "编辑", "显示"].enumerated() {
            let text = NSAttributedString(string: item, attributes: index == 0 ? bold : regular)
            text.draw(at: NSPoint(x: x, y: bar.midY - text.size().height / 2))
            x += text.size().width + 18
        }

        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_CN")
        format.dateFormat = "M月d日 EEE HH:mm"
        let clock = NSAttributedString(string: format.string(from: Date()), attributes: regular)
        var right = bounds.width - 20 - clock.size().width
        clock.draw(at: NSPoint(x: right, y: bar.midY - clock.size().height / 2))
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(.init(paletteColors: [.white]))
        for symbol in ["switch.2", "magnifyingglass", "wifi", "battery.75percent"] {
            guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { continue }
            right -= image.size.width + 16
            image.draw(in: NSRect(x: right, y: bar.midY - image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
        }
    }
}
