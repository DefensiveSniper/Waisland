import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 主窗口外壳(侧边栏、会话区)的离屏图,产物名以 `desktop-` 开头
    @MainActor
    static func snapshotDesktopShell(dir: URL) {
        resizeBenchmark()
        if wanted("desktop-image-preview") {
            let media = URL(fileURLWithPath: AppPaths.devRoot).appendingPathComponent("media")
            let urls = ["panel-documents", "desktop-session", "panel-browser", "mobile-iphone"]
                .map { media.appendingPathComponent($0 + ".png") }
            if let image = ImageCache.image(at: urls[1]) {
                let navigation = DesktopNavigation()
                navigation.imagePreview = DesktopImagePreview(urls: urls, selected: urls[1], image: image)
                let dirURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: dirURL) }
                let surface = SurfaceState(center: desktopFixture(ticketsDir: dirURL))
                let root = ZStack {
                    DesktopRootView(surface: surface, navigation: navigation) { _ in }
                    DesktopImageOverlay(navigation: navigation)
                }
                .environmentObject(DesktopServices(sideChats: .fixed([])))
                .environment(\.colorScheme, .dark)
                .ignoresSafeArea()
                captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-image-preview")
            }
        }
        snapshotDesktopFence(dir: dir)
        snapshotDesktopReading(dir: dir)
        snapshotDesktopLongUserMessage(dir: dir)
        snapshotDesktopMessageTimes(dir: dir)
        snapshotDesktopReply(dir: dir)
        snapshotDesktopRestore(dir: dir)
        snapshotDesktopBubbles(dir: dir)
        snapshotDesktopComposer(dir: dir)
        snapshotDesktopDroplists(dir: dir)
        snapshotDesktopIncognito(dir: dir)
        snapshotDesktopReceipts(dir: dir, open: false)
        snapshotDesktopReceipts(dir: dir, open: true)
        snapshotDesktopSideChatMenu(dir: dir)
        snapshotDesktopAsk(dir: dir)
        snapshotDesktopLiveSteps(dir: dir)
        snapshotDesktopBackgroundDock(dir: dir)
        snapshotBackgroundTasks(dir: dir)
        snapshotStepLanes(dir: dir)
        snapshotDesktopApprovalEmail(dir: dir)
        snapshotReceiptDeck(dir: dir)
        snapshotTurnFailure(dir: dir)
        snapshotWikiLibrary(dir: dir)
        snapshotSpaces(dir: dir)
        guard wanted("desktop-main") || wanted("desktop-sidebar") else { return }
        // 工单登记表写进临时目录,不读也不改用户的登记表。
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = desktopFixture(ticketsDir: ticketsDir)
        let surface = SurfaceState(center: center)
        // 关掉的侧聊照样列在开着的下面
        let now = Date()
        let closed = SideChatHistory.fixed([
            .init(id: "closed-1", title: "整理 MCP 工具注解", lastActivityAt: now.addingTimeInterval(-3 * 86_400)),
            .init(id: "closed-2", title: "调研本地 embedding 服务", lastActivityAt: now.addingTimeInterval(-5 * 86_400)),
            .init(id: "closed-3", title: "改简历的项目经历", lastActivityAt: now.addingTimeInterval(-9 * 86_400)),
        ])
        // 置顶一条关掉的侧聊:列在主会话与侧聊之间的「置顶」组里
        let saved = SideChatPins.shared
        defer { SideChatPins.shared = saved }
        let suite = "wai-snapshot-pins-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        SideChatPins.shared = SideChatPins(defaults: UserDefaults(suiteName: suite) ?? .standard)
        SideChatPins.shared.pin("closed-1")
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices(sideChats: closed))
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir)
    }

    /// 侧聊行的「…」菜单(`desktop-sidechat-menu`)与删除确认框(`desktop-sidechat-confirm`)
    @MainActor
    private static func snapshotDesktopSideChatMenu(dir: URL) {
        guard wanted("desktop-sidechat-menu") || wanted("desktop-sidechat-confirm") else { return }
        // 两张图各用一个工单目录,不然第二张的工单会叠上第一张写进去的
        func ticketsDir() -> URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("wai-desktop-snapshot-\(UUID().uuidString)")
        }
        let dirs = [ticketsDir(), ticketsDir()]
        defer { for d in dirs { try? FileManager.default.removeItem(at: d) } }
        if wanted("desktop-sidechat-menu") {
            let surface = SurfaceState(center: desktopFixture(ticketsDir: dirs[0]))
            let navigation = DesktopNavigation()
            let root = DesktopRootView(surface: surface, navigation: navigation) { _ in }
                .environmentObject(DesktopServices(sideChats: .fixed([])))
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-sidechat-menu") {
                // 第二条侧聊的「…」:主会话行下面先是一行工单,再是侧聊,每行 32 高、行距 2
                let main = HomeExitEffects.shared.mainSessionFrame
                let rowY = main.maxY + 2 + 34 + 34
                DeskMenuLayer.drawsInline = true
                navigation.rowMenu = DeskMenuRequest(
                    id: "fixture", anchor: CGRect(x: main.maxX - 28, y: rowY + 5, width: 22, height: 22),
                    items: [
                        DeskMenuItem(title: "重命名", icon: "pencil") {},
                        DeskMenuItem(title: "归档", icon: "archivebox", separatorBefore: true) {},
                        DeskMenuItem(title: "删除", icon: "trash", destructive: true) {},
                    ])
            }
        }
        if wanted("desktop-sidechat-confirm") {
            let surface = SurfaceState(center: desktopFixture(ticketsDir: dirs[1]))
            let navigation = DesktopNavigation()
            navigation.confirm = ConfirmRequest(
                title: "删除这个侧聊？",
                message: "「论文选题」的会话记录会从磁盘删掉，删了不能恢复。只想让它不在列表里，用归档。",
                confirmTitle: "删除") {}
            let root = ZStack {
                DesktopRootView(surface: surface, navigation: navigation) { _ in }
                DesktopConfirmOverlay(navigation: navigation)
            }
            .environmentObject(DesktopServices(sideChats: .fixed([])))
            .environment(\.colorScheme, .dark)
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-sidechat-confirm")
        }
    }

    /// 拖动右侧面板分隔条的整帧耗时基准(`WAI_SNAPSHOT_ONLY=desktop-resize-bench`):
    /// 会话区放一长串长回答、右侧面板打开一篇长 Markdown,逐步改面板宽,
    /// 每步量「改宽 → SwiftUI 重排 → 绘制」一整帧。只打印数字,不出图。
    @MainActor
    private static func resizeBenchmark() {
        guard wanted("desktop-resize-bench") else { return }
        let env = ProcessInfo.processInfo.environment
        let docs = (env["WAI_BENCH_DOCS"] ?? "").split(separator: ":").map(String.init)
        guard let panelDoc = docs.first else { print("BENCH 需要 WAI_BENCH_DOCS"); return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-resize-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        // 会话区:各文档按空行切成约 chunk 字一段,每段一条回答(WAI_BENCH_CHUNK=0 则整篇一条)
        let chunk = Int(env["WAI_BENCH_CHUNK"] ?? "1500") ?? 1500
        var replies: [String] = []
        for path in docs.dropFirst().isEmpty ? docs : Array(docs.dropFirst()) {
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            guard chunk > 0 else { replies.append(text); continue }
            var current = ""
            for para in text.components(separatedBy: "\n\n") {
                current += para + "\n\n"
                if current.count >= chunk { replies.append(current); current = "" }
            }
            if !current.isEmpty { replies.append(current) }
        }
        var messages: [ChatMessage] = []
        for i in 0..<12 {
            messages.append(ChatMessage(role: .user, text: "第 \(i) 个问题"))
            messages.append(ChatMessage(role: .assistant, text: replies[i % max(1, replies.count)]))
        }
        center.mainChat.messages = messages
        let navigation = DesktopNavigation()
        navigation.rightPanel.isCollapsed = false
        navigation.rightPanel.open(.file(URL(fileURLWithPath: panelDoc)))
        let key = DesktopRightDock.widthKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.set(460.0, forKey: key)

        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: navigation) { _ in }
            .environmentObject(DesktopServices())
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        guard let frameView = window.contentView?.superview else { return }
        defer { window.orderOut(nil) }

        func frame(_ width: Double) -> Double {
            let t0 = CFAbsoluteTimeGetCurrent()
            UserDefaults.standard.set(width, forKey: key)
            RunLoop.current.run(until: Date())          // 让 @AppStorage 的变更落到视图上
            frameView.layoutSubtreeIfNeeded()
            frameView.displayIfNeeded()
            return (CFAbsoluteTimeGetCurrent() - t0) * 1000
        }
        let defer_ = env["WAI_BENCH_NO_DEFER"] == nil
        // 拖完停在一个中间宽度:松手后的补排要把表格按最终宽重排,出一张图核对
        defer {
            UserDefaults.standard.set(560.0, forKey: key)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            frameView.layoutSubtreeIfNeeded()
            if let dir = env["WAI_SNAPSHOT_DIR"].map({ URL(fileURLWithPath: $0) }),
               let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent("desktop-resize-bench.png"))
            }
        }
        for round in 0..<(Int(env["WAI_BENCH_ROUNDS"] ?? "2") ?? 2) {
            if defer_ { MarkdownLiveResize.begin() }
            var times: [Double] = []
            for w in stride(from: 460.0, through: 700.0, by: 4.0) { times.append(frame(w)) }
            for w in stride(from: 700.0, through: 460.0, by: -4.0) { times.append(frame(w)) }
            if defer_ { MarkdownLiveResize.end() }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let sorted = times.sorted()
            print(String(format: "BENCH round %d: avg %.1f ms  p50 %.1f  p90 %.1f  max %.1f  (%d frames)",
                         round, times.reduce(0, +) / Double(times.count), sorted[sorted.count / 2],
                         sorted[Int(Double(sorted.count) * 0.9)], sorted.last ?? 0, times.count))
        }
    }

    /// 长的用户消息收成摘要卡(`desktop-long-user`):前一条展开,最后一条收着,中间夹一条普通短消息。
    @MainActor
    private static func snapshotDesktopLongUserMessage(dir: URL) {
        guard wanted("desktop-long-user") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-long-user-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let prompt = """
            请先只读检查 mac-helper 中定时任务与通知投递链路，再设计并实现脚本型定时任务。
            先核对这些文件（不限于此，缺什么顺藤摸瓜看）：
            - Support/JobStore.swift（ScheduledJob 模型与 jobs.json）
            - Support/JobScheduler.swift（分钟调度）
            - Support/NotificationRouter.swift（投递与去重）
            目标与要求：
            1. 在保持现有 prompt 型定时任务完全兼容的前提下，增加脚本执行能力。
            2. 脚本型任务到点由 JobScheduler 在后台线程异步执行，必须有超时与防重入。
            3. 执行结果写进 jobs.json 的最近一次运行记录，失败要带退出码与标准错误末尾 20 行。
            验收：新增单测覆盖到点触发、超时、并发防重入三种情况。
            """
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let expanded = ChatMessage(role: .user, text: prompt.replacingOccurrences(of: "脚本型定时任务", with: "脚本型任务的手动运行"))
        expanded.userExpanded = true
        center.mainChat.messages = [
            expanded,
            ChatMessage(role: .assistant, text: "好的，我先只读检查这几个文件，再给你方案。"),
            ChatMessage(role: .user, text: "可以，按这个方案做。"),
            ChatMessage(role: .assistant, text: "已改完，测试全部通过。"),
            ChatMessage(role: .user, text: prompt),
            ChatMessage(role: .assistant, text: "收到，我先只读检查。"),
        ]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-long-user")
    }

    /// 会话里的时间(`desktop-time`):昨晚聊过一轮,今早隔了一夜接着聊,再隔 7 分钟追问一句。
    /// 应只在会话开头与今早那条上方各有一行时间分隔;另打印回复悬停时的字。
    @MainActor
    private static func snapshotDesktopMessageTimes(dir: URL) {
        guard wanted("desktop-time") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-time-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        func at(_ dayOffset: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            let day = calendar.date(byAdding: .day, value: dayOffset, to: today)!
            return calendar.date(bySettingHour: hour, minute: minute, second: second, of: day)!
        }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "帮我看看网关为什么一直 502", createdAt: at(-1, 22, 40)),
            ChatMessage(role: .assistant, text: "上游证书过期了，换了证书后恢复正常。",
                        feedbackIntent: "帮我看看网关为什么一直 502",
                        createdAt: at(-1, 22, 40, 5), finishedAt: at(-1, 22, 41, 17)),
            ChatMessage(role: .user, text: "早上又挂了一次，再查查", createdAt: at(0, 9, 12)),
            ChatMessage(role: .assistant, text: "这次是磁盘满了，清掉旧日志后恢复。",
                        feedbackIntent: "早上又挂了一次，再查查",
                        createdAt: at(0, 9, 12, 2), finishedAt: at(0, 9, 13, 40)),
            ChatMessage(role: .user, text: "日志轮转加上了吗？", createdAt: at(0, 9, 20)),
            ChatMessage(role: .assistant, text: "加上了，保留 7 天。",
                        feedbackIntent: "日志轮转加上了吗？",
                        createdAt: at(0, 9, 20, 1), finishedAt: at(0, 9, 20, 9)),
        ]
        let dividers = TranscriptTime.dividers(in: center.mainChat.messages, window: 0..<6)
        let order = center.mainChat.messages.enumerated().filter { dividers[$0.element.id] != nil }.map(\.offset)
        print("desktop-time: 分隔在第 \(order) 条上方;回复悬停:",
              center.mainChat.messages.filter { $0.role == .assistant }.compactMap {
                  TranscriptTime.replyLabel(createdAt: $0.createdAt, finishedAt: $0.finishedAt)
              })
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-time")
    }

    /// 选中文字回复(`desktop-reply`):一条带引用的用户消息、输入框上挂着引用条;再选中第二条回复里
    /// 的一段,把弹出的「回复」按钮按它在屏幕上的位置叠进图里,并打印按钮与选区的相对位置。
    @MainActor
    private static func snapshotDesktopReply(dir: URL) {
        guard wanted("desktop-reply") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-reply-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let answer = "这次是磁盘满了：/var/log 下的旧日志占了 38 GB，清掉之后网关恢复正常。之后可以给日志加上按天轮转，只保留最近 7 天。"
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "早上网关又挂了一次，再查查"),
            ChatMessage(role: .assistant, text: answer, feedbackIntent: "早上网关又挂了一次，再查查"),
            ChatMessage(role: .user, text: ReplyQuote.compose(quote: "之后可以给日志加上按天轮转，只保留最近 7 天。",
                                                              body: "轮转用 logrotate 还是 newsyslog？")),
            ChatMessage(role: .assistant, text: "macOS 上用 newsyslog，系统自带，配置写在 /etc/newsyslog.d/ 下。",
                        feedbackIntent: "轮转用 logrotate 还是 newsyslog？"),
        ]
        let surface = SurfaceState(center: center)
        surface.replyQuotes = [
            ReplyQuote(text: "只保留最近 7 天。", note: "改成保留 14 天。", source: "维护手册"),
            ReplyQuote(text: "配置写在 /etc/newsyslog.d/ 下。")
        ]
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer {
            SelectionReplyPopup.shared.hide()
            window.orderOut(nil)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        window.repositionTrafficLights()

        // 选中第一条回复里「之后可以……7 天。」那一句
        func textViews(in view: NSView) -> [SelectableMarkdownTextView] {
            (view as? SelectableMarkdownTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        let sentence = "之后可以给日志加上按天轮转"
        if let tv = textViews(in: window.contentView!).first(where: { $0.string.contains(sentence) }) {
            let range = (tv.string as NSString).range(of: sentence)
            window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: range.location, length: (tv.string as NSString).length - range.location))
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            if let shown = SelectionReplyPopup.shared.shown {
                var actual = NSRange()
                let first = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: &actual)
                print("desktop-reply: 按钮 \(shown.frame.size),底边比选区首行顶高 \(shown.frame.minY - first.maxY)pt,"
                      + "按钮中线 \(shown.frame.midX) / 首行中线 \(first.midX)")
            } else {
                print("desktop-reply: 选中后没弹出回复按钮")
            }
        } else {
            print("desktop-reply: 没找到那条回复")
        }

        guard let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.layoutSubtreeIfNeeded()
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        // 子窗口不在主窗口的截图里:把按钮自己画一遍,按屏幕位置叠上去
        if let shown = SelectionReplyPopup.shared.shown,
           let buttonRep = shown.view.bitmapImageRepForCachingDisplay(in: shown.view.bounds) {
            shown.view.cacheDisplay(in: shown.view.bounds, to: buttonRep)
            let inWindow = window.convertFromScreen(shown.frame)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            buttonRep.draw(in: inWindow)
            NSGraphicsContext.restoreGraphicsState()
        }
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("desktop-reply.png"))
    }

    /// 恢复历史会话的弹窗(`desktop-restore`):六段会话(一段有新动静),选中第一段,
    /// 右边读它会话记录尾部的最近几轮。会话记录写进临时目录。
    @MainActor
    private static func snapshotDesktopRestore(dir: URL) {
        guard wanted("desktop-restore") else { return }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-restore-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        func event(_ type: String, _ message: String) -> String {
            let payload: [String: Any] = ["type": type, "message": message]
            let line: [String: Any] = ["timestamp": "2026-11-14T04:47:00.000Z", "type": "event_msg", "payload": payload]
            return String(data: try! JSONSerialization.data(withJSONObject: line), encoding: .utf8)!
        }
        func session(_ id: String, _ title: String, model: String, cwd: String, startedAgo: TimeInterval,
                     lastAgo: TimeInterval, size: Int, talk: [(String, String)] = []) -> SessionSummary {
            let url = root.appendingPathComponent("\(id).jsonl")
            try? talk.map { event($0.0, $0.1) }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return SessionSummary(id: id, fileURL: url, startedAt: now.addingTimeInterval(-startedAgo),
                                  lastActivityAt: now.addingTimeInterval(-lastAgo), originator: "wai-island",
                                  model: model, title: title, fileSize: size, subtitle: "", enriched: true, cwd: cwd)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sessions = [
            session("s1", "看一眼最近 30 分钟的被动观察与今天剩余的日程", model: "gpt-6-luna", cwd: home,
                    startedAgo: 3_600, lastAgo: 2_520, size: 22_700_000, talk: [
                        ("user_message", "看一眼最近 30 分钟的被动观察与今天剩余的日程"),
                        ("agent_message", "过去半小时你主要在改桌面端设置页，中间看了两次 GitHub 的 PR 页面。今天还剩两件：**16:00 组会**，以及提醒事项里的「交实验报告」。"),
                        ("user_message", "组会推到明天，帮我改一下日历"),
                        ("agent_message", "已把组会挪到明天 16:00，原来的提醒也一起顺延了。实验报告还是今天交，要我晚上 9 点再提醒你一次吗？"),
                    ]),
            session("s2", "你好", model: "gemini-4-hydrogen-xhigh", cwd: home, startedAgo: 60_000, lastAgo: 59_000,
                    size: 148_000, talk: [("user_message", "你好"), ("agent_message", "你好，今天想先处理哪件事？")]),
            session("s3", "晚上好，小歪", model: "gemini-4-hydrogen-xhigh", cwd: home, startedAgo: 62_000,
                    lastAgo: 61_500, size: 148_000),
            session("s4", "用户要求更新 web-1 上的 cpa", model: "claude-opus-5-5", cwd: home + "/Project/t-21f77a",
                    startedAgo: 100_000, lastAgo: 99_000, size: 2_400_000),
            session("s5", "移植 workbuddy2api", model: "claude-opus-5-5", cwd: home + "/Project/mac-helper",
                    startedAgo: 200_000, lastAgo: 190_000, size: 5_100_000),
            session("s6", "科研通签到 2026-11-12", model: "gpt-6-luna", cwd: home, startedAgo: 210_000,
                    lastAgo: 209_900, size: 64_000),
        ]
        let center = SessionCenter(botCluster: BotCluster(directory: root.appendingPathComponent("tickets")))
        center.mainChat.messages = [ChatMessage(role: .user, text: "早上好"),
                                    ChatMessage(role: .assistant, text: "早上好，今天的日程我先帮你过一遍。")]
        let surface = SurfaceState(center: center)
        surface.sessions = sessions
        surface.composerOverlay = .sessionPicker
        let navigation = DesktopNavigation()
        navigation.page = .session
        let view = DesktopRootView(surface: surface, navigation: navigation) { _ in }
            .environmentObject(DesktopServices())
        print("desktop-restore: 第一段最近几轮", SessionStore.recentExchanges(of: sessions[0].fileURL).map { "\($0.role)" })
        print("desktop-restore:", SessionRestoreModal.summary(of: sessions[0]))
        captureMainWindow(view, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-restore")
        // 还在读历史会话:两边都是骨架
        let loadingSurface = SurfaceState(center: center)
        loadingSurface.sessionsLoading = true
        loadingSurface.composerOverlay = .sessionPicker
        let loadingView = DesktopRootView(surface: loadingSurface, navigation: navigation) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(loadingView, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-restore-loading")
    }

    /// 用户气泡的宽度(`desktop-bubbles`):一短、一条刚过半宽、一条接近两行满宽的用户消息,
    /// 看三者是不是按同一个最大宽度换行。
    @MainActor
    private static func snapshotDesktopBubbles(dir: URL) {
        guard wanted("desktop-bubbles") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-bubbles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "我已经提交了，已经在审核啦"),
            ChatMessage(role: .assistant, text: "动作好快！那就坐等审核通过的邮件了。"),
            ChatMessage(role: .user, text: "晚上英雄联盟全球总决赛呢，看完再美美睡觉"),
            ChatMessage(role: .assistant, text: "确实，决赛怎么能错过！"),
            ChatMessage(role: .user, text: "小歪，本机的 bilisub 自签名老是会因为 xcode 账号自动退出而断连，之前我做过一次自动登录，但是好像没有作用？你看看怎么解决。"),
        ]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-bubbles")
    }

    /// 在跑的这一轮(`desktop-live-steps`):做完的几批收起,正在跑的这一批顶上一行「共 N 步」、列出做完的几步、末行轮换;
    /// 上一轮一个字没写就被打断,过程收在一条可开合的车道里。`desktop-live-steps-writing`:正文接着在写,
    /// 刚做完的那批已经收成车道排在正在写的字之前。`desktop-live-steps-done`:回复完,各批收起。
    @MainActor
    private static func snapshotDesktopLiveSteps(dir: URL) {
        guard wanted("desktop-live-steps") || wanted("desktop-live-steps-done")
            || wanted("desktop-live-steps-writing") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let cut = ChatMessage(role: .assistant, text: "", steps: [
            AgentStep(id: "exec", title: "运行代码", detail: "tools.browser_text(…) +1", state: .done),
            AgentStep(id: "text", title: "调用 browser_text", detail: "max_chars=10000  tab=t7", state: .done,
                      parentID: "exec"),
            AgentStep(id: "recall", title: "调用 recall", detail: "邮箱 gmail", state: .done, parentID: "exec"),
        ])
        let segments = ["我先查一下 web-1 是哪台机器，然后检查它的状况。",
                        "web-1 是 203.0.113.10（云服务器，跑网站和 API 网关）。我直接连上去看负载、内存、磁盘和服务状态。"]
        let live = ChatMessage(role: .assistant, text: segments.joined(separator: "\n\n"), isStreaming: true, steps: [
            AgentStep(id: "t0", title: "思考", detail: nil, state: .done),
            AgentStep(id: "r1", title: "读取 ~/.ssh/config", detail: nil, state: .done),
            AgentStep(id: "r2", title: "搜索 web-1", detail: "rg -n web-1 ~/notes", state: .done),
            AgentStep(id: "t1", title: "思考", detail: nil, state: .done),
            AgentStep(id: "s1", title: "运行 ssh", detail: "ssh web-1 'uptime; free -h'", state: .done),
            AgentStep(id: "s2", title: "运行 ssh", detail: "ssh web-1 'df -h /'", state: .done),
            AgentStep(id: "s3", title: "运行 ssh", detail: "ssh -o BatchMode=yes web-1 'du -xhd1 /var | sort -h'",
                      state: .running),
        ], sealedSegments: segments, segmentStepMarks: [1, 4])
        live.stepsTextMark = 4
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "用我的邮箱联系这个站点获取邀请码"), cut,
            ChatMessage(role: .user, text: "检查一下 web-1 的服务器状况"), live,
        ]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        if wanted("desktop-live-steps") {
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-live-steps")
        }
        if wanted("desktop-live-steps-writing") {
            // 第二批做完、第二段正在写:那批收成车道排在正在写的字之前
            let writing = ChatMessage(role: .assistant, text: segments[0] + "\n\nweb-1 是 203.0.113.10（云服务器",
                                      isStreaming: true, steps: Array(live.steps.prefix(4)),
                                      sealedSegments: [segments[0]], segmentStepMarks: [1])
            writing.stepsTextMark = 4
            center.mainChat.messages = [
                ChatMessage(role: .user, text: "检查一下 web-1 的服务器状况"), writing,
            ]
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-live-steps-writing")
        }
        if wanted("desktop-live-steps-done") {
            center.mainChat.messages = [
                ChatMessage(role: .user, text: "用我的邮箱联系这个站点获取邀请码"), cut,
                ChatMessage(role: .user, text: "检查一下 web-1 的服务器状况"), live,
            ]
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-live-steps-done") {
                live.isStreaming = false
            }
        }
    }

    /// 主窗口输入框上方的后台命令卡(`desktop-bg-dock` 折叠、`desktop-bg-dock-open` 展开)
    @MainActor
    private static func snapshotDesktopBackgroundDock(dir: URL) {
        guard wanted("desktop-bg-dock") || wanted("desktop-bg-dock-open") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-bg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        var download = AgentStep(id: "b1", title: "下载 Noto Serif 字体", detail: "curl -LO https://example.com/NotoSerif.zip",
                                 state: .background)
        download.processID = "1001"
        download.startedAt = Date().addingTimeInterval(-312)
        var build = AgentStep(id: "b2", title: "运行 cargo build --release", detail: "cargo build --release -p wai-app-server",
                              state: .background)
        build.processID = "1002"
        build.startedAt = Date().addingTimeInterval(-95)
        let reply = ChatMessage(role: .assistant, text: "两条命令都放到后台了，跑完我会接着处理。", steps: [download, build])
        center.mainChat.messages = [ChatMessage(role: .user, text: "下载字体然后编译内核"), reply]
        center.mainChat.backgroundCommands = ["b1", "b2"]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        if wanted("desktop-bg-dock") {
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-bg-dock")
        }
        if wanted("desktop-bg-dock-open") {
            BackgroundCommandDockNSView.forceExpandForSnapshot = true
            defer { BackgroundCommandDockNSView.forceExpandForSnapshot = false }
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-bg-dock-open")
        }
    }

    /// 发邮件的审批卡(`desktop-approval-email`):入参照 Gmail MCP 的形状走真实解析,
    /// 卡上先是收件人、主题和完整正文,不显示工具自带的英文说明
    @MainActor
    private static func snapshotDesktopApprovalEmail(dir: URL) {
        guard wanted("desktop-approval-email") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-mail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let meta: [String: Any] = [
            "tool_name": "send_gmail_message", "tool_title": "Send Gmail Message",
            "tool_description": "Sends an email using the user's Gmail account. Supports new emails, replies, and forwards.",
            "tool_params": [
                "to": "beta@aurora.example.com", "subject": "申请 Aurora Cloud 试用",
                "body_format": "plain",
                "body": "您好，\n\n我在做一个记账应用，想试用 Aurora Cloud 的同步服务。"
                    + "麻烦为我开通试用，注册邮箱就是这封信的发件地址。\n\n谢谢！\n\nAlex",
            ],
        ]
        let preview = AppServerBridge.mcpPreview(meta: meta)
        let command = preview.map(AppServerBridge.previewSummary)
            ?? AppServerBridge.mcpApprovalBody(meta: meta, message: "")
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "用我的邮箱以我的名义联系这个站点的邮件请求获取邀请码"),
            ChatMessage(role: .assistant, text: "当前已授权的 Google 邮箱是 me@gmail.com，我现在以你的名义给 beta@aurora.example.com 发送申请邮件。"),
        ]
        center.mainChat.pendingApproval = ApprovalRequest(kind: .mcp, command: command, cwd: nil,
                                                          reason: "来自 google", subject: "Send Gmail Message",
                                                          preview: preview) { _ in }
        print("desktop-approval-email: 正文卡\(preview == nil ? "没" : "")认出来;文字版:\n\(command)")
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-approval-email")
    }

    /// 主窗口问答卡(`desktop-ask`):三道题一页一题,停在第一页;圆角卡、高度跟着这一页走,末位「其他」
    @MainActor
    private static func snapshotDesktopAsk(dir: URL) {
        guard wanted("desktop-ask") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-ask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "看看 Azure 上有没有在白扣钱的资源"),
            ChatMessage(role: .assistant, text: "有两个公网 IP 没绑定任何资源，一直在按小时计费。"),
        ]
        center.mainChat.pendingUserInput = UserInputRequest(questions: [
            UserInputQuestion(id: "ip", header: "删除闲置公网 IP",
                              question: "是否现在删除这两个未绑定任何资源的闲置公网 IP（waip 和 waip2）？", isSecret: false,
                              options: [UserInputOption(label: "删除 waip 和 waip2（推荐）",
                                                        description: "保留正在使用的 wai-ip，删除未绑定的 waip 和 waip2 以停止扣费。"),
                                        UserInputOption(label: "先不删，我自己处理",
                                                        description: "暂不删除任何资源，保持现状由你自己在右侧面板查看。")]),
            UserInputQuestion(id: "later", header: "之后的提醒", question: "以后发现闲置资源时怎么处理？", isSecret: false,
                              options: [UserInputOption(label: "直接告诉我", description: "在主会话里说一声。"),
                                        UserInputOption(label: "每周汇总一次", description: "攒到周一早上一起报。")]),
            UserInputQuestion(id: "note", header: "备注", question: "给这次清理留一句备注（会写进账单说明）。",
                              isSecret: false, options: []),
        ]) { _ in }
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-ask")
    }

    /// 输入框高度(`desktop-composer-*`):空着、打一个字、写满一行后用输入法组字折到第二行,
    /// 各截一张,并打印输入框滚动区的高度与滚动位置(组字时第一行不应被滚出去)。
    @MainActor
    private static func snapshotDesktopComposer(dir: URL) {
        guard wanted("desktop-composer") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-composer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = [ChatMessage(role: .user, text: "你好"),
                                    ChatMessage(role: .assistant, text: "你好，有什么要我做的？")]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        func field(in view: NSView) -> SubmittableTextView? {
            (view as? SubmittableTextView) ?? view.subviews.lazy.compactMap(field).first
        }
        guard let tv = field(in: window.contentView!), let scroll = tv.enclosingScrollView else {
            print("desktop-composer: 没找到输入框"); return
        }
        window.makeFirstResponder(tv)
        func shot(_ name: String) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            guard let frameView = window.contentView?.superview,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.layoutSubtreeIfNeeded()
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
            let composerTop = scroll.convert(scroll.bounds, to: nil).maxY
            print("desktop-composer \(name): 输入区高 \(scroll.frame.height),滚动位置 \(scroll.contentView.bounds.origin.y),"
                  + "输入区顶边离窗口底 \(composerTop)")
        }
        shot("desktop-composer-empty")
        tv.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        shot("desktop-composer-one")
        let fill = String(repeating: "满一行的中文字", count: 6)
        tv.insertText(fill, replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        // 删到恰好一行满,再组字
        while let lm = tv.layoutManager, let tc = tv.textContainer, lm.usedRect(for: tc).height > 19,
              (tv.string as NSString).length > 1 {
            tv.textStorage?.deleteCharacters(in: NSRange(location: (tv.string as NSString).length - 1, length: 1))
            lm.ensureLayout(for: tc)
        }
        tv.didChangeText()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        tv.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0),
                         replacementRange: NSRange(location: NSNotFound, length: 0))
        shot("desktop-composer-marked")
    }

    /// 桌面端输入框「@」与「/」浮层(`desktop-droplist-mention` / `desktop-droplist-slash` / `desktop-droplist-slash-narrow` / `desktop-droplist-slash-clamped`)
    @MainActor
    private static func snapshotDesktopDroplists(dir: URL) {
        let shots = [
            "desktop-droplist-mention",
            "desktop-droplist-slash",
            "desktop-droplist-slash-narrow",
            "desktop-droplist-slash-clamped",
        ].filter(wanted)
        guard !shots.isEmpty else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-droplist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let spacesRoot = scratch.appendingPathComponent("spaces")
        writeSpacesFixture(root: spacesRoot)

        func makeSession(name: String, width: CGFloat? = nil,
                         withRightPanel: Bool = false,
                         prepare: @escaping (SurfaceState, DesktopNavigation, DesktopSessionPaneNSView) -> Void) {
            let targetWidth = width ?? MainWindow.defaultContentSize.width
            let center = SessionCenter(botCluster: BotCluster(directory: scratch.appendingPathComponent("tickets-\(name)")))
            center.mainChat.messages = [
                ChatMessage(role: .user, text: "帮我看看 @空间 news-board「科技新闻」 ~/.wai/spaces/news-board 的排版"),
                ChatMessage(role: .assistant, text: "好的，我先检查一下这个空间的页面布局和样式。"),
            ]
            let surface = SurfaceState(center: center)
            let navigation = DesktopNavigation()
            navigation.spaces.root = spacesRoot
            navigation.spaces.refreshNow()
            if withRightPanel {
                navigation.rightPanel.open(.web(URL(string: "https://example.com/guide")!))
                navigation.rightPanel.open(.file(spacesRoot.appendingPathComponent("news-board/index.html")))
                navigation.rightPanel.isCollapsed = false
            }
            let root = DesktopRootView(surface: surface, navigation: navigation) { _ in }
                .environmentObject(DesktopServices(sideChats: .fixed([])))
            let hosting = NSHostingController(rootView: root)
            hosting.sizingOptions = []
            let window = MainWindow.make(contentViewController: hosting)
            window.setContentSize(CGSize(width: targetWidth, height: MainWindow.defaultContentSize.height))
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            hideFromScreen(window)
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            window.repositionTrafficLights()
            func findPane(in v: NSView) -> DesktopSessionPaneNSView? {
                (v as? DesktopSessionPaneNSView) ?? v.subviews.lazy.compactMap(findPane).first
            }
            if let content = window.contentView, let pane = findPane(in: content) {
                prepare(surface, navigation, pane)
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
            guard let frameView = window.contentView?.superview else { return }
            frameView.layoutSubtreeIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
            }
        }

        if shots.contains("desktop-droplist-mention") {
            makeSession(name: "desktop-droplist-mention", withRightPanel: true) { surface, _, pane in
                surface.input = "@"
                pane.tabMentionsForTesting.update((location: 0, query: ""))
                pane.layoutSubtreeIfNeeded()
            }
        }
        if shots.contains("desktop-droplist-slash") {
            makeSession(name: "desktop-droplist-slash") { surface, _, pane in
                let skill = LearnedSkill(
                    slug: "daily-brief", title: "科技早报汇总", subtitle: "拉取 RSS 并更新新闻空间数据",
                    sourceGoal: "", source: "", ts: "2026-12-09T00:00:00Z",
                    path: "/tmp/daily-brief/SKILL.md", status: "adopted", confidence: "high",
                    version: 1, execRate: nil, needsRefine: false, thumbsUp: 0, thumbsDown: 0,
                    origin: .installed, body: "", active: true
                )
                surface.input = "/"
                surface.slashItems = SlashMenu.items(query: "", skills: [skill],
                                                     includeIslandOnly: surface.isIslandSurface)
                surface.composerOverlay = .slash
                pane.layoutSubtreeIfNeeded()
            }
        }
        if shots.contains("desktop-droplist-slash-narrow") {
            makeSession(name: "desktop-droplist-slash-narrow") { surface, _, pane in
                surface.input = "/fork"
                surface.slashUpdate(for: "/fork")
                pane.layoutSubtreeIfNeeded()
            }
        }
        if shots.contains("desktop-droplist-slash-clamped") {
            makeSession(name: "desktop-droplist-slash-clamped", width: 960, withRightPanel: true) { surface, _, pane in
                let longSkill = LearnedSkill(
                    slug: "long-desc", title: "超长说明技能",
                    subtitle: "这是一段非常长非常长的技能描述，用来检验非岛侧斜杠浮层在窄输入栏下严格封顶于输入框宽度而不发生溢出",
                    sourceGoal: "", source: "", ts: "2026-12-09T00:00:00Z",
                    path: "/tmp/long-desc/SKILL.md", status: "adopted", confidence: "high",
                    version: 1, execRate: nil, needsRefine: false, thumbsUp: 0, thumbsDown: 0,
                    origin: .installed, body: "", active: true
                )
                surface.input = "/"
                surface.slashItems = [.skill(longSkill)] + SlashMenu.items(query: "", skills: [],
                                                                           includeIslandOnly: surface.isIslandSurface)
                surface.composerOverlay = .slash
                pane.layoutSubtreeIfNeeded()
            }
        }
    }

    /// 无痕模式三态离屏图：空态 Hero(`desktop-incognito-hero`)、对话态(`desktop-incognito-chat`)与中途 /memories 分界(`desktop-incognito-mid`)。
    @MainActor
    private static func snapshotDesktopIncognito(dir: URL) {
        let shots = ["desktop-incognito-hero", "desktop-incognito-chat", "desktop-incognito-mid"]
            .filter { wanted($0) }
        guard !shots.isEmpty else { return }

        let now = Date()
        let closed = SideChatHistory.fixed([
            .init(id: "closed-priv", title: "体检报告与理赔核对", lastActivityAt: now.addingTimeInterval(-2 * 3600), isIncognito: true),
            .init(id: "closed-norm", title: "整理 MCP 工具注解", lastActivityAt: now.addingTimeInterval(-3 * 86_400)),
        ])

        func renderShot(name: String, setup: (SessionCenter, SurfaceState) -> Void) {
            let ticketsDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("wai-desktop-incognito-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: ticketsDir) }
            let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
            let surface = SurfaceState(center: center)
            setup(center, surface)
            let nav = DesktopNavigation()
            nav.page = .session
            let root = DesktopRootView(surface: surface, navigation: nav) { _ in }
                .environmentObject(DesktopServices(sideChats: closed))
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: name)
        }

        func addSide(_ center: SessionCenter) -> ChatSession {
            let side = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            center.chatSessions.append(side)
            return side
        }

        if shots.contains("desktop-incognito-hero") {
            renderShot(name: "desktop-incognito-hero") { center, surface in
                let side = addSide(center)
                side.memoryEnabled = false
                let normalSide = addSide(center)
                normalSide.customTitle = "桌面端样式微调"
                normalSide.unread = true
                surface.switchTo(side)
            }
        }

        if shots.contains("desktop-incognito-chat") {
            renderShot(name: "desktop-incognito-chat") { center, surface in
                let side = addSide(center)
                side.memoryEnabled = false
                side.customTitle = "体检报告与理赔核对"
                side.messages = [
                    ChatMessage(role: .user, text: "帮我核对一下这份体检异常项和商业险理赔条款的对应关系",
                                isPrivateMessage: true, createdAt: now.addingTimeInterval(-60)),
                    ChatMessage(role: .assistant, text: """
                        好的，我按条款里的等待期与免赔额逐项核对。本会话处于无痕模式，体检指标与理赔细节不会写入个人画像、长期记忆或知识库。

                        - **甲状腺结节 TI-RADS 3 类**：需先对照健康告知中「近 2 年检查异常」问询项。
                        - **住院津贴免赔天数**：按单次住院独立计算，不跨年度累计。
                        """, createdAt: now.addingTimeInterval(-55), finishedAt: now.addingTimeInterval(-42)),
                ]
                surface.switchTo(side)
            }
        }

        if shots.contains("desktop-incognito-mid") {
            renderShot(name: "desktop-incognito-mid") { center, surface in
                let side = addSide(center)
                side.customTitle = "报税与薪资核对"
                side.memoryEnabled = false
                side.planMode = true
                side.messages = [
                    ChatMessage(role: .user, text: "整理一下今年个税专项附加扣除的通用规则",
                                createdAt: now.addingTimeInterval(-300)),
                    ChatMessage(role: .assistant, text: "子女教育、继续教育与赡养老人可在 `个税 App` 按月定额扣除；租房与房贷利息二选一，年度汇算时可调整分摊比例。",
                                createdAt: now.addingTimeInterval(-295), finishedAt: now.addingTimeInterval(-282)),
                    ChatMessage(role: .assistant, text: "", memoryBoundary: .disabled),
                    ChatMessage(role: .user, text: "那按我今年实际年薪 62 万和这笔期权行权来算，大概补税多少？",
                                isPrivateMessage: true, createdAt: now.addingTimeInterval(-120)),
                    ChatMessage(role: .assistant, text: "按综合所得与期权单独计税分别测算（不进入记忆）：全年应纳税所得额落入 30% 档，期权单独计税可少缴约 1.8 万，我帮你列一张核对表。",
                                createdAt: now.addingTimeInterval(-115), finishedAt: now.addingTimeInterval(-100)),
                ]
                surface.switchTo(side)
            }
        }
    }

    /// 长文阅读:一条折成多行的中文列表、行内代码与两段正文,用来看字号、行距与项间距。
    @MainActor
    private static func snapshotDesktopReading(dir: URL) {
        guard wanted("desktop-reading") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-reading-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = [
            ChatMessage(role: .user, text: "现在应该好了"),
            ChatMessage(role: .assistant, text: """
                我先查一下网关 key，再重投全部 14 页。已让原 worker 先做一次极小的网关自检，通过后把 14 页整体重投，并汇报哪些成功纳入、哪些还卡住。

                ## 已经纳入的页面

                - 这段对话新建了「uiarc 组件目录：导航（19 个条目）」。处理结果：新增 uiarc 导航分类组件目录页面，整理了面包屑、上下文菜单、Dock 栏、步骤条及标签页等 19 个组件条目的实现路径与复用性评级。同时在基础控件和表单与输入两页的相关页面中补充了该导航分类页面的交叉索引。
                - 这段对话新建了「uiarc 组件目录：反馈与状态（20 个条目）」。处理结果：新增了 uiarc 反馈与状态组件目录页（20 个条目），汇总了 Toast、警示条、骨架屏、倒计时及空态集等在 free 与 pro 版本的实现、路径及复用性评级。
                - 这段对话新建了「uiarc 组件目录：表单与输入（43 个条目）」。处理结果：新建了 `wiki/topics/uiarc-组件-forms.md`，整理收录了 uiarc 表单与输入分类下的 43 个组件条目（包含 free/pro 实现差异、第三方依赖及复用性评级），并按规范补齐了 frontmatter 和核心结论。
                - 这段对话要新建「uiarc-组件-motion」，这次处理没成功，稍后会再试。

                前 6 页已成功纳入：基础控件、表单与输入、布局与容器、导航、反馈与状态、浮层与模态。剩下 6 个分组页、总入口和总览页还在处理，完成后一并汇报。

                > 网关自检只发了一次最小请求，没有消耗额度。
                """),
        ]
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-reading")
    }

    /// 回执卡:选项回答、自己写的回答、允许、拒绝各一张,内联在各自那段正文之前、步骤车道之后。
    /// `open` 时全部展开(连同车道),看展开后的选项与执行目录。
    @MainActor
    private static func snapshotDesktopReceipts(dir: URL, open: Bool) {
        let name = open ? "desktop-receipts-open" : "desktop-receipts"
        guard wanted(name) else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-receipts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let segments = [
            "我列了页序和两套视觉方向，需要你定一下。",
            "好，按预览 A 生成。做完要推到远端，先请你确认。",
            "已推送。最后一件：主色要定一下。",
            "明白。生成前我想先清掉旧的构建产物。",
            "收到，dist/ 保留，我只覆盖其中的四个页面。",
        ]
        let at = Calendar.current.date(bySettingHour: 11, minute: 42, second: 0, of: Date()) ?? Date()
        let pages = UserInputRequest(questions: [UserInputQuestion(
            id: "order", header: "页序与视觉", question: "确认按此 4 页页序与 Pantone 视觉方向生成 HTML 成品吗？",
            isSecret: false, options: [
                UserInputOption(label: "确认生成（推荐）", description: "以预览 A 的深色工程系统风完成四页 HTML。"),
                UserInputOption(label: "修改视觉", description: "改用预览 B、C，或调整配色与氛围。"),
            ])]) { _ in }
        let color = UserInputRequest(questions: [UserInputQuestion(
            id: "color", header: "主色", question: "主色用哪个？", isSecret: false, options: [
                UserInputOption(label: "沿用 Pantone 年度色", description: "和预览 A 保持一致。"),
                UserInputOption(label: "换成品牌色", description: "用 VI 手册里的主色。"),
            ])]) { _ in }
        let push = ApprovalRequest(command: "git push origin main", cwd: NSHomeDirectory() + "/Projects/proposal",
                                   reason: "把生成好的四页推到远端仓库") { _ in }
        let clean = ApprovalRequest(command: "rm -rf dist/", cwd: NSHomeDirectory() + "/Projects/proposal",
                                    reason: "清掉旧的构建产物再生成") { _ in }
        let reply = ChatMessage(role: .assistant, text: segments.joined(separator: "\n\n"),
                                feedbackIntent: "把这份提案做成四页 HTML",
                                steps: [
                                    AgentStep(id: "push", title: "运行 git push origin main", detail: nil, state: .done),
                                    AgentStep(id: "clean", title: "运行 rm -rf dist/", detail: nil, state: .failed),
                                ],
                                sealedSegments: segments, segmentStepMarks: [0, 0, 1, 1, 2])
        reply.receipts = [
            CardReceipt.question(pages, answers: ["order": ["确认生成（推荐）"]], segment: 1, at: at),
            CardReceipt.approval(push, approved: true, segment: 2, at: at.addingTimeInterval(120)),
            CardReceipt.question(color, answers: ["color": ["用 #1F6FEB 做主色，辅色保持灰阶"]], segment: 3,
                                 at: at.addingTimeInterval(240)),
            CardReceipt.approval(clean, approved: false, segment: 4, at: at.addingTimeInterval(300)),
        ].compactMap { $0 }
        // 一个字还没写、第一个工具就要审批:回执也要排出来(下方接着处理中的单行轮换)
        let pending = ChatMessage(role: .assistant, text: "", isStreaming: true,
                                  steps: [AgentStep(id: "build", title: "运行 npm run build", detail: nil, state: .running)])
        pending.stepsTextMark = 0
        let build = ApprovalRequest(command: "npm run build", cwd: NSHomeDirectory() + "/Projects/proposal") { _ in }
        pending.receipts = [CardReceipt.approval(build, approved: true, segment: 0, at: at.addingTimeInterval(420))]
        center.mainChat.messages = [ChatMessage(role: .user, text: "把这份提案做成四页 HTML"), reply,
                                    ChatMessage(role: .user, text: "再构建一次"), pending]
        SegmentedReplyView.forceExpandForSnapshot = open
        defer { SegmentedReplyView.forceExpandForSnapshot = false }
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: NSSize(width: 1280, height: 1100), dir: dir, name: name)
    }

    /// 消息定位栅栏的桌面样式:六轮问答,第四条刻度 hover 出卡片。
    @MainActor
    private static func snapshotDesktopFence(dir: URL) {
        guard wanted("desktop-fence") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-fence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let questions = ["底层的 system 指令是如何约束 LLM 的呢?", "那怎么解释先 user 后 assistant 再 user 提问?",
                         "训练时模型怎么学会处理指令冲突?", "推理时这些信息怎么影响下一个 token?",
                         "那 prompt 注入为什么还能成功?", "有没有程序级的强制手段?"]
        center.mainChat.messages = questions.enumerated().flatMap { index, question in
            [ChatMessage(role: .user, text: question),
             ChatMessage(role: .assistant, text: """
                **这说明前面的 user 消息本身参与了行为塑造。** 第 \(index + 1) 轮:角色标记只是模型看到的信息之一,\
                同样的声明放在不同的对话结构里,模型对它的权重并不一样。

                1. 输入时,角色也是模型看到的信息
                2. 训练时,模型学习如何处理指令冲突
                3. 推理时,这些信息共同影响下一个 token 的概率
                """)]
        }
        let previous = UserFenceRail.snapshotHoverIndex
        UserFenceRail.snapshotHoverIndex = 3
        defer { UserFenceRail.snapshotHoverIndex = previous }
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: "desktop-fence")
    }

    /// 主会话挂着一张工单转来的审批卡;主会话下两张工单(等确认、刚完成),三条侧聊(未读完成、空闲、休眠)。
    @MainActor
    private static func desktopFixture(ticketsDir: URL) -> SessionCenter {
        let host = BotCluster(directory: ticketsDir)
        let center = SessionCenter(botCluster: host)
        let now = Date()
        let main = center.mainChat
        main.messages = [
            ChatMessage(role: .user, text: "把工单的冒烟脚本整理一下，顺便看看科研通今天签到了没"),
            ChatMessage(role: .assistant, text: """
                两件事都交出去了：

                - 「整理冒烟脚本」在跑，正在把 `tools/ticket-smoke.py` 按阶段拆开。
                - 「科研通签到」已经完成，今天签到成功。

                有结果我再告诉你。
                """),
            ChatMessage(role: .assistant, text: "「整理冒烟脚本」拆完了，想提交改动，需要你确认："),
        ]
        main.pendingApproval = ApprovalRequest(
            command: "git commit -m \"test(工单): 冒烟脚本按阶段拆分\"",
            cwd: NSHomeDirectory() + "/Desktop/WAI-Desktop",
            reason: "来自工单「整理冒烟脚本」") { _ in }

        func ticket(_ title: String, started: TimeInterval, ended: TimeInterval?) -> (Ticket, ChatSession) {
            var record = Ticket(id: BotCluster.newID(), title: title, task: title, directory: NSHomeDirectory(),
                                model: nil, effort: nil, permission: "auto",
                                createdAt: now.addingTimeInterval(-started))
            record.lastTurnStartedAt = now.addingTimeInterval(-started)
            if let ended {
                record.lastTurnEndedAt = now.addingTimeInterval(-ended)
                record.lastOutcome = "completed"
            }
            let chat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
            chat.customTitle = title
            chat.ticketID = record.id
            host.insert(record, chat: chat)
            return (record, chat)
        }
        let (smoke, smokeChat) = ticket("整理冒烟脚本", started: 252, ended: nil)
        smokeChat.isBusy = true
        smokeChat.pendingApproval = main.pendingApproval
        host.turnStartedAt[smoke.id] = now.addingTimeInterval(-252)
        _ = ticket("科研通签到", started: 43, ended: 2)

        func side(_ title: String, idle: TimeInterval, unread: Bool = false, dormant: Bool = false,
                  busy: Bool = false, waiting: Bool = false) -> ChatSession {
            let chat = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            chat.customTitle = title
            chat.messages = [ChatMessage(role: .user, text: title, createdAt: now.addingTimeInterval(-idle))]
            chat.lastActivityAt = now.addingTimeInterval(-idle)
            chat.unread = unread
            chat.isDormant = dormant
            chat.isBusy = busy
            if waiting { chat.pendingApproval = main.pendingApproval }
            return chat
        }
        // 侧聊行右边:跑完没看(绿)、等你(橙)、在跑(蓝)、平常显示时间
        center.chatSessions += [
            side("周报", idle: 12 * 60, unread: true),
            side("比价 iPhone 18 Pro", idle: 30 * 60, waiting: true),
            side("论文选题", idle: 2 * 3600, busy: true),
            side("查机票", idle: 86_400 + 600, dormant: true),
        ]
        // WAI_SNAPSHOT_EXTRA_SIDECHATS=30:侧聊多到要滚动时的样子
        let extra = Int(ProcessInfo.processInfo.environment["WAI_SNAPSHOT_EXTRA_SIDECHATS"] ?? "") ?? 0
        center.chatSessions += (0..<extra).map { side("侧聊 \($0 + 1)", idle: Double($0 + 3) * 86_400, dormant: true) }
        return center
    }

    /// 用真实的主窗口类出图(交通灯位置与线上一致);窗口全透明,不会出现在屏幕上。
    @MainActor
    static func captureMainWindow<V: View>(_ view: V, size: CGSize, dir: URL, name: String? = nil,
                                                   prepare: (() -> Void)? = nil) {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        window.repositionTrafficLights()
        // 先排好一遍版(各行报完位置),再摆出要看的状态
        if let prepare {
            prepare()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let name {
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
            }
            return
        }
        if wanted("desktop-main"), let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("desktop-main.png"))
        }
        // 侧边栏图从同一帧裁出:宽 = 侧边栏宽,按像素比换算。
        if wanted("desktop-sidebar"), let image = rep.cgImage {
            let scale = CGFloat(image.width) / frameView.bounds.width
            let crop = CGRect(x: 0, y: 0, width: DesktopSidebar.width * scale, height: CGFloat(image.height))
            if let cropped = image.cropping(to: crop),
               let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("desktop-sidebar.png"))
            }
        }
    }
}
