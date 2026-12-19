import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// README 图集,产物名以 `gallery-` 开头,数据全部虚构。
    /// 动图逐帧写入同名文件夹，连同每帧时长清单交给 ffmpeg 合成 GIF。
    @MainActor
    static func snapshotGallery(dir: URL) {
        galleryIsland(expanded: false, dir: dir)
        galleryIsland(expanded: true, dir: dir)
        galleryHome(dir: dir)
        galleryReview(dir: dir)
        gallerySession(dir: dir)
        galleryDocuments(dir: dir)
        galleryMarquee(dir: dir)
        galleryBrowser(dir: dir)
    }

    /// 原生动画按采集间隔播放，按帧编排的演示用固定帧率，避免编码耗时影响节奏。
    @MainActor
    static func recordFrames(_ name: String, dir: URL, count: Int, fps: Double = 15, fixedTiming: Bool = false,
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
            if let shotAt {
                let duration = fixedTiming ? 1 / fps : now.timeIntervalSince(shotAt)
                list += String(format: "duration %.3f\n", duration)
            }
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
        if !expanded {
            vm.isBusy = true
            vm.activity = "整理下周日程…"
        }
        let done = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        done.messages = [ChatMessage(role: .user, text: "周末徒步")]
        done.unread = true
        let waiting = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        waiting.messages = [ChatMessage(role: .user, text: "陶艺体验课")]
        waiting.pendingApproval = ApprovalRequest(command: "发送陶艺课咨询邮件", cwd: nil) { _ in }
        vm.chatSessions.append(contentsOf: [done, waiting])

        vm.mode = .collapsed
        let pill = CGSize(width: IslandGeometry.leftWing + vm.notchWidth + IslandGeometry.rightWing,
                          height: IslandGeometry.collapsedHeight)
        let chrome = Layout.sessionStripHeight + vm.titleBarHeight
        let composer = CGSize(width: Layout.expandedWidth, height: Layout.composerHeight + chrome)
        let answer = CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + chrome)
        // 整段保持同一取景，给右下角的精灵留出空间。
        let sceneSize = expanded ? CGSize(width: 1_360, height: answer.height + 192) : CGSize(width: 960, height: 108)
        let scene = GalleryNotchScene(frame: NSRect(origin: .zero, size: sceneSize),
                                      menuBarHeight: max(vm.notchHeight, 32))
        if expanded {
            let path = AppPaths.devRoot + "/media/waisland-recording-background-3600x2338.png"
            guard let image = NSImage(contentsOfFile: path) else {
                print("无法读取刘海录屏壁纸：\(path)")
                return
            }
            scene.wallpaper = image
        }
        // 收起时刘海居中，展开时整块面板居中。
        let closed = NSRect(x: (sceneSize.width / 2 - vm.notchWidth / 2 - IslandGeometry.leftWing).rounded(),
                            y: sceneSize.height - pill.height, width: pill.width, height: pill.height)
        func centered(_ size: CGSize) -> NSRect {
            NSRect(x: (sceneSize.width - size.width) / 2, y: sceneSize.height - size.height,
                   width: size.width, height: size.height)
        }
        let content = IslandContentView(viewModel: vm)
        content.frame = closed
        content.updateStableSizes(collapsed: pill, expanded: composer)
        content.showStable(mode: .collapsed)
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

        func capture() -> NSBitmapImageRep? {
            scene.layoutSubtreeIfNeeded()
            guard let rep = scene.bitmapImageRepForCachingDisplay(in: scene.bounds) else { return nil }
            scene.cacheDisplay(in: scene.bounds, to: rep)
            return rep
        }
        guard expanded else {
            recordFrames(name, dir: dir, count: 43, fps: 12, step: { _ in }, render: capture)
            return
        }

        let question = Array("下周找个晚上看展，避开游泳课，直接加到日历。")
        let response = "周三 19:00 有游泳课，已把看展安排在周四 18:30。"
        let reply = ChatMessage(role: .assistant, text: "", isStreaming: true)
        let prompts = ["查看下周日历", "确认周三的游泳课", "添加周四看展日程"]
        let typing = centered(composer)
        let reading = centered(answer)

        // 按帧采样外壳的展开与收起，避免离屏编码耗时跳过转场。
        func move(_ from: NSRect, _ to: NSRect, frame: Int) {
            let t = 1 - pow(1 - CGFloat(frame) / 9, 3)
            let width = (from.width + (to.width - from.width) * t).rounded()
            let height = (from.height + (to.height - from.height) * t).rounded()
            content.frame = NSRect(x: (from.minX + (to.minX - from.minX) * t).rounded(),
                                   y: sceneSize.height - height, width: width, height: height)
        }

        recordFrames(name, dir: dir, count: 249, fps: 25, fixedTiming: true) { frame in
            scene.demoFrame = frame
            switch frame {
            case 21...30:
                if frame == 21 {
                    vm.mode = .expanded
                    content.showChromeOnly()
                }
                move(closed, typing, frame: frame - 21)
                if frame == 30 {
                    // 离屏窗口大小恒定，输入栏重新挂载后需让展开视图重新布局。
                    content.subviews.first { $0 is IslandExpandedNSView }?.needsLayout = true
                    content.prepareExpandedContent()
                    content.showStable(mode: .expanded)
                    content.focusComposer(in: panel)
                }
            case 39..<95:
                let index = (frame - 39) / 2
                if (frame - 39).isMultiple(of: 2), question.indices.contains(index),
                   let field = panel.firstResponder as? SubmittableTextView {
                    field.insertText(String(question[index]), replacementRange: field.selectedRange())
                }
            case 95...104:
                if frame == 95 {
                    // 回车只演示本地消息状态，避免提交真实的日历请求。
                    precondition(vm.input == String(question), "刘海输入未完成")
                    let message = ChatMessage(role: .user, text: vm.input)
                    vm.clearComposer()
                    vm.isBusy = true
                    vm.activity = prompts[0] + "…"
                    vm.messages = [message, reply]
                    content.updateStableSizes(collapsed: pill, expanded: answer)
                }
                move(typing, reading, frame: frame - 95)
            case 105, 119, 133:
                let index = (frame - 105) / 14
                vm.activity = prompts[index] + "…"
                reply.steps = (0...index).map {
                    AgentStep(id: "g\($0)", title: prompts[$0], state: $0 == index ? .running : .done)
                }
            case 147...189:
                if frame == 147 {
                    reply.steps = reply.steps.map { var step = $0; step.state = .done; return step }
                    reply.stepsTextMark = reply.steps.count
                    vm.activity = "回复中…"
                }
                reply.text = String(response.prefix(response.count * (frame - 146) / 43))
            case 190:
                reply.text = response.replacingOccurrences(of: "周四 18:30", with: "**周四 18:30**")
                vm.center.sealSegment(vm.selectedChat, reply.id, reply.text)
                reply.isStreaming = false
                vm.isBusy = false
                vm.activity = ""
            case 236...245:
                if frame == 236 {
                    vm.collapse()
                    content.showChromeOnly()
                }
                move(reading, closed, frame: frame - 236)
                if frame == 245 { content.showStable(mode: .collapsed) }
            default: break
            }
        } render: { capture() }
    }

    // MARK: - 主窗口

    /// 首页用陶艺课邮件、京都住宿和旅行资料演示待办，时间线展示徒步路线搜索与日程。
    /// 动效:先放着一条投稿(碎成粒子飘走),再收录一条(抽成一条飞进侧边栏的主会话)
    @MainActor
    private static func galleryHome(dir: URL) {
        guard wanted("gallery-home") else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let now = Date()
        let project = NSHomeDirectory() + "/Documents/旅行"

        let host = BotCluster(directory: scratch)
        let center = SessionCenter(botCluster: host)
        center.mainChat.messages = [ChatMessage(role: .user, text: "帮我问问周六下午的陶艺课还有没有两个名额。")]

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
        let hike = ticket("g-hike", "周末徒步路线", started: 820)
        hike.messages = [
            ChatMessage(role: .user, text: "找两条地铁能到的徒步路线"),
            ChatMessage(role: .assistant, text: "", steps: steps(
                ["查看周末天气", "查找地铁沿线步道"], running: "核对返程时间…")),
        ]
        let pottery = ticket("g-pottery", "陶艺体验课", started: 300)
        pottery.messages = [ChatMessage(role: .user, text: "问问周六的陶艺课")]
        let mail = ApprovalRequest(kind: .mcp, command: "周六的陶艺课：下午场还有两个名额吗？", cwd: nil,
                                   reason: "来自工单「陶艺体验课」", subject: "发送邮件") { _ in }
        pottery.pendingApproval = mail
        center.mainChat.pendingApproval = mail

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

        let calendar = Calendar.current
        func today(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now
        }
        let jobs = [
            ScheduledJob(id: "g-brief", title: "早报", schedule: .daily(times: ["08:30"]), prompt: "",
                         lastRunAt: today(8, 30), lastResult: "早报已发到主会话"),
            ScheduledJob(id: ScheduledJob.proactiveCheckID, title: "主动检查", schedule: .interval(everyMinutes: 30),
                         prompt: "", lastRunAt: now.addingTimeInterval(-18 * 60)),
            ScheduledJob(id: "g-review", title: "整理今日读书笔记", schedule: .daily(times: ["23:00"]), prompt: ""),
        ]
        let agenda = AgendaSnapshot(entries: [
            AgendaEntry(id: "film", kind: .event, title: "取洗好的胶卷", start: today(17, 30),
                        end: today(18, 0), allDay: false),
            AgendaEntry(id: "gym", kind: .event, title: "游泳", start: today(19, 0),
                        end: today(20, 0), allDay: false),
            AgendaEntry(id: "rent", kind: .reminder, title: "交房租", start: nil, end: nil, allDay: false),
        ])
        let digest = HomeDigest(learnedToday: 2, profileChanges: [HomeDigest.dayString(now.addingTimeInterval(-4 * 3600)): [
            .init(op: .added, value: "习惯在周日晚整理下周计划"),
            .init(op: .updated, value: "周三晚有游泳课", previous: "每周游泳一次"),
        ]])
        let sources = HomeBoardModel.Sources(
            jobs: { jobs }, proactivity: { .high },
            evolve: { EvolveRun(at: now.addingTimeInterval(-4 * 3600), distilled: 1) },
            evolveAutomation: { true },
            agenda: { agenda },
            digest: { digest },
            lastVisit: { now.addingTimeInterval(-2 * 3600) })
        var held = [
            WikiBridge.HeldItem(id: "g-held-1", agent: "codex", target: "pages/topics/京都散步路线.md",
                                op: "new", reason: "新建页面"),
            WikiBridge.HeldItem(id: "g-held-2", agent: "claude-code", target: "pages/projects/春季旅行清单.md",
                                op: "revise", reason: "补充"),
        ]
        let queue = WikiHeldQueue(sources: .init(load: { held },
                                                 approve: { id in held.removeAll { $0.id == id }; return true }),
                                  items: held)
        let services = DesktopServices(liveAgents: LiveAgentRegistry(originatorReader: { _ in nil }),
                                       wikiHeld: queue, sideChats: gallerySideChats(now: now))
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

    /// 图集中先执行工具、再一次性回复的示例，按历史会话的格式标记正文前的步骤。
    static func galleryReply(_ text: String, steps: [AgentStep], createdAt: Date, finishedAt: Date) -> ChatMessage {
        ChatMessage(role: .assistant, text: text, steps: steps,
                    sealedSegments: [text], segmentStepMarks: [steps.count],
                    createdAt: createdAt, finishedAt: finishedAt)
    }

    @MainActor
    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// 在原生新会话里回放两轮对话，工具调用只写入演示消息。
    @MainActor
    private static func galleryReview(dir: URL) {
        let name = "gallery-review"
        guard wanted(name) else { return }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("wai-review-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let center = SessionCenter(botCluster: BotCluster(directory: scratch))
        let surface = SurfaceState(center: center)
        let chat = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        center.chatSessions.append(chat)
        surface.switchTo(chat)
        let services = DesktopServices(liveAgents: LiveAgentRegistry(originatorReader: { _ in nil }),
                                       wikiHeld: WikiHeldQueue(sources: .fixed([]), items: []),
                                       sideChats: .fixed([]))
        let controller = DesktopWindowViewController(surface: surface, navigation: DesktopNavigation(),
                                                     services: services) { _ in }
        let window = MainWindow.make(contentViewController: controller)
        window.setContentSize(NSSize(width: 1_000, height: 720))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        window.repositionTrafficLights()
        guard let field = find(SubmittableTextView.self, in: controller.view) else { return }

        let turns = [
            (question: "昨天午休看的那条徒步路线叫什么？我忘记收藏了。",
             tools: [("检索昨天午休的活动", "recall · 徒步路线"),
                     ("读取每日回顾", "SkySight · 昨天 12:40"),
                     ("核对备忘录", "徒步清单 · 带双干袜子")],
             answer: "你找的是九溪到龙井村吗？昨天午休你看了九溪和宝石山两条路线。\n\n你还在备忘录里写了「带双干袜子」。九溪那条路要过溪，所以我猜你想走这条。",
             emphasis: "九溪到龙井村"),
            (question: "对，就是九溪。周六早上 8 点提醒我带双干袜子。",
             tools: [("检查已有提醒", "list_reminders · 九溪"),
                     ("添加提醒事项", "add_reminder · 周六 08:00")],
             answer: "提醒已设好。周六早上 8 点，我会提醒你带双干袜子去九溪。",
             emphasis: "周六早上 8 点"),
        ]
        let fps = 25.0
        let stepFrames = 23
        var frame = 12
        var actions: [Int: () -> Void] = [:]
        for turn in turns {
            let reply = ChatMessage(role: .assistant, text: "")
            for char in turn.question {
                actions[frame] = {
                    window.makeFirstResponder(field)
                    field.insertText(String(char), replacementRange: field.selectedRange())
                }
                frame += 2
            }
            frame += 6
            actions[frame] = {
                precondition(surface.input == turn.question, "徒步回顾输入未完成")
                let user = ChatMessage(role: .user, text: surface.input)
                surface.clearComposer()
                if chat.messages.isEmpty { chat.customTitle = "找回徒步路线" }
                chat.isBusy = true
                chat.transcript.append(contentsOf: [user, reply])
                chat.transcript.beginStreamingReply(id: reply.id)
            }
            frame += 4
            for (i, tool) in turn.tools.enumerated() {
                let (title, detail) = tool
                let step = AgentStep(id: "review-\(i)", title: title, detail: detail, state: .running)
                actions[frame] = {
                    chat.activity = title + "…"
                    center.upsertStep(chat, reply.id, step)
                }
                frame += stepFrames - 1
                actions[frame] = {
                    // 演示耗时按播放帧数计算，避免计入离屏渲染时间。
                    var done = step
                    done.state = .done
                    done.duration = Double(stepFrames) / fps
                    center.upsertStep(chat, reply.id, done)
                }
                frame += 1
            }
            for length in 1...turn.answer.count {
                actions[frame] = {
                    if length == 1 { chat.activity = "回复中…" }
                    center.setReply(chat, reply.id, String(turn.answer.prefix(length)))
                }
                frame += 1
            }
            actions[frame] = {
                let text = turn.answer.replacingOccurrences(of: turn.emphasis, with: "**\(turn.emphasis)**")
                center.setReply(chat, reply.id, text)
                center.sealSegment(chat, reply.id, text)
                chat.transcript.finishStreamingReply(id: reply.id)
                chat.isBusy = false
                chat.activity = nil
            }
            frame += 32
        }

        recordFrames(name, dir: dir, count: frame, fps: fps, fixedTiming: true) { actions[$0]?() } render: {
            let rep = renderWindow(window, scale: 1.5)
            guard !field.string.isEmpty, let rep, let root = window.contentView?.superview else { return rep }
            // 离屏窗口不绘制系统插入点，按真实选区定位光标。
            let caret = field.firstRect(forCharacterRange: field.selectedRange(), actualRange: nil)
            var rect = root.convert(window.convertFromScreen(caret), from: nil)
            if root.isFlipped { rect.origin.y = root.bounds.height - rect.maxY }
            rect.size.width = 1.5
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            field.insertionPointColor.setFill()
            rect.fill()
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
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
            .init(id: "g-closed-1", title: "西湖边的咖啡店", lastActivityAt: now.addingTimeInterval(-2 * 86_400)),
            .init(id: "g-closed-2", title: "春季书单", lastActivityAt: now.addingTimeInterval(-4 * 86_400)),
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
            galleryReply("""
                找到了。`CSVWriter` 用的 `NumberFormatter` 没有固定小数位，金额是整数时会写成 `12`，\
                导入记账软件时这一列就被当成整数。

                改法是把小数位固定成两位，并补一条测试：

                ```swift
                formatter.minimumFractionDigits = 2
                formatter.maximumFractionDigits = 2
                ```

                `swift test --filter CSVWriterTests` 已经全部通过。要提交吗？
                """, steps: lookup, createdAt: at(13), finishedAt: at(11)),
            ChatMessage(role: .user, text: "提交吧，再把 CSVWriter.swift 打开给我看看", createdAt: at(3)),
            galleryReply("""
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
private final class GalleryNotchScene: NSView {
    private let menuBarHeight: CGFloat
    var wallpaper: NSImage?
    var demoFrame = 0
    private let menuTime = Date()

    init(frame: NSRect, menuBarHeight: CGFloat) {
        self.menuBarHeight = menuBarHeight
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    private func drawShortcut() {
        let keys: [String]
        let start: Int
        switch demoFrame {
        case 14...41: keys = ["⌥", "Space"]; start = 14
        case 88...115: keys = ["Return ↵"]; start = 88
        case 229...247: keys = ["Esc"]; start = 229
        default: return
        }
        let age = demoFrame - start
        let opacity = min(1, CGFloat(min(age, min(start + 28, 248) - demoFrame)) / 5)
        let press = max(0, 1 - CGFloat(abs(age - 7)) / 3)
        let labels = keys.map { NSAttributedString(string: $0, attributes: [
            .font: NSFont.systemFont(ofSize: 23, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(opacity)]) }
        let widths = labels.map { $0.size().width + 34 }
        var x = bounds.midX - (widths.reduce(0, +) + CGFloat(keys.count - 1) * 9) / 2
        for (label, width) in zip(labels, widths) {
            let rect = NSRect(x: x, y: 103 - 5 * press - 7 * (1 - opacity), width: width, height: 52)
            let cap = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
            NSColor.black.withAlphaComponent(0.8 * opacity).setFill()
            cap.fill()
            NSColor.white.withAlphaComponent((0.12 + 0.24 * press) * opacity).setFill()
            cap.fill()
            NSColor.white.withAlphaComponent(0.48 * opacity).setStroke()
            cap.stroke()
            label.draw(at: NSPoint(x: x + 17, y: rect.midY - label.size().height / 2))
            x += width + 9
        }
    }

    private func drawWallpaper() {
        if let wallpaper {
            let height = bounds.width * wallpaper.size.height / wallpaper.size.width
            wallpaper.draw(in: NSRect(x: 0, y: 0, width: bounds.width, height: height))
            return
        }
        // 收起态的渐变取 Pantone 2767 C / 7462 C / 3125 C。
        let navy = NSColor(srgbRed: 0x13 / 255, green: 0x29 / 255, blue: 0x4B / 255, alpha: 1)
        let blue = NSColor(srgbRed: 0x00 / 255, green: 0x55 / 255, blue: 0x8C / 255, alpha: 1)
        let teal = NSColor(srgbRed: 0x00 / 255, green: 0xAE / 255, blue: 0xC7 / 255, alpha: 1)
        NSGradient(colors: [navy, blue], atLocations: [0, 1], colorSpace: .sRGB)?.draw(in: bounds, angle: -20)
        let glow = NSPoint(x: bounds.width * 0.78, y: -bounds.height * 0.2)
        NSGradient(starting: teal.withAlphaComponent(0.5), ending: teal.withAlphaComponent(0))?
            .draw(fromCenter: glow, radius: 0, toCenter: glow, radius: bounds.width * 0.55, options: [])
    }

    override func draw(_ dirtyRect: NSRect) {
        drawWallpaper()
        if wallpaper != nil { drawShortcut() }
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
        let clock = NSAttributedString(string: format.string(from: menuTime), attributes: regular)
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
