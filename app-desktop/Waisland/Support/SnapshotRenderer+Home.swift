import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 首页时间线(有事的一天、什么都没有的一天)与放大的全景画布的离屏图,产物名以 `home-` 开头
    @MainActor
    static func snapshotHome(dir: URL) {
        snapshotHomeExit(dir: dir)
        snapshotHomeRetry(dir: dir)
        let shots = ["home-timeline", "home-idle", "home-cards", "home-canvas-expanded", "home-run-selected", "home-wiki"]
            .filter(wanted)
        guard !shots.isEmpty else { return }
        // 工单登记表写进临时位置,不读也不改用户的数据
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-home-snapshot-\(UUID().uuidString)")
        let suite = "wai.home.snapshot.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: ticketsDir)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let now = Date()
        let fixture = homeFixture(ticketsDir: ticketsDir, suite: suite, now: now)
        // 「主动检查」正在后台跑;运行卡片的步骤由跟踪器给
        fixture.center.jobRuns[ScheduledJob.proactiveCheckID] =
            ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
        let jobStart = now.addingTimeInterval(-20 * 60)
        for name in shots {
            let navigation = DesktopNavigation()
            navigation.page = .home
            navigation.homeCanvasExpanded = name == "home-canvas-expanded"
            // home-cards:安静的一天,只有一篇没写成叙事的回顾与一次自进化(看两张卡片的另一种样子)
            // home-run-selected:同一天,主动检查在跑,右侧正开着它的运行详情
            let selected = name == "home-run-selected"
            let idle = name == "home-idle" || name == "home-cards" || name == "home-wiki" || selected
            let jobRun = sampleJobRun(now: now, startedAt: jobStart)
            RunTracker.shared.preview([jobRun])
            if selected {
                navigation.rightPanel.open(.detail(.run(key: jobRun.key, title: jobRun.title)))
                navigation.rightPanel.isCollapsed = false
            }
            let services = idle ? idleServices(suite: suite) : fixture.services
            let center = idle ? SessionCenter(botCluster: BotCluster(directory: ticketsDir.appendingPathComponent("idle")))
                : fixture.center
            // home-wiki:只有知识库投稿,一张投稿卡挨着「现在」(处理中、收进、没纳入都有)
            let sources = name == "home-wiki" ? wikiSources(now: now)
                : name == "home-cards" || selected ? cardsSources(now: now)
                : idle ? idleSources : homeSources(now: now)
            let root = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
                .environmentObject(services)
                .environment(\.homeBoardSources, sources)
            captureHome(root, name: name, dir: dir)
        }
    }

    /// 时间线上的报错卡点重试(`home-retry`):卡片飞向侧边栏的主会话,原位换成一行灰色记录,
    /// 重跑的那一行带着呼吸的蓝点出现在「现在」上方。各截一张:`home-retry-0`(点之前)、`-absorb`(飞行中)、`-done`(落定)。
    /// 重跑本身不会发生:那条合成任务不在用户的任务文件里;记重试时由合成数据源假装它开跑了。
    @MainActor
    static func snapshotHomeRetry(dir: URL) {
        guard wanted("home-retry") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-home-retry-\(UUID().uuidString)")
        let suite = "wai.home.retry.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: ticketsDir)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let now = Date()
        let base = idleServices(suite: suite)
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        var sources = homeSources(now: now)
        var jobs = sources.jobs()
        var retried: [JobRetry] = []
        sources.jobs = { jobs }
        sources.retries = { retried }
        sources.recordRetry = { retry in
            retried.append(retry)
            // 假装重跑开了头:任务记下新的开跑时刻,它在后台跑
            if let i = jobs.firstIndex(where: { $0.id == retry.jobID }) {
                jobs[i].lastRunAt = Date()
                jobs[i].lastResult = nil
            }
            center.jobRuns[retry.jobID] = ChatSession(role: .job, agent: EchoAgentBridge(), permissionMode: .auto)
        }
        let navigation = DesktopNavigation()
        navigation.page = .home
        let root = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
            .environmentObject(base)
            .environment(\.homeBoardSources, sources)
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func capture(_ name: String, after delay: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(delay))
            guard let frameView = window.contentView?.superview,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.layoutSubtreeIfNeeded()
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        guard let job = jobs.first(where: { $0.failure != nil }), let ran = job.lastRunAt else { return }
        let key = JobRetry.entryID(jobID: job.id, failedAt: ran)
        let effects = HomeExitEffects.shared
        capture("home-retry-0", after: 1.4)
        effects.retryRequests.send(key)
        capture("home-retry-absorb", after: 0.3)
        print("home-retry: 飞行中的特效 \(effects.effects.count) 个(应为 1),记下重试 \(retried.map(\.entryID) == [key]),"
              + "在跑的任务 \(center.runningJobIDs.sorted())")
        capture("home-retry-done", after: 1.0)
    }

    /// 「等你处理」的离场动画(`home-exit`):只有三条投稿,依次先放着中间那条、收录第一条、先放着最后一条
    /// (整张卡碎掉),各在动画进行中截一张:`home-exit-0` / `-dissolve` / `-absorb` / `-clear` / `-done`。
    /// 往日存档里放了昨天、三天前和九天前的条目,`home-exit-0` 顺带看时间线往上翻的前几天(九天前的不该出现)。
    /// 之后再来一条投稿、在别处处理掉(不经先放着 / 收录),整张卡也要碎:`home-exit-elsewhere`。
    /// 另把带各种点开目标的条目写盘、换一个存档实例读回,打印两边是否一致。
    @MainActor
    static func snapshotHomeExit(dir: URL) {
        guard wanted("home-exit") else { return }
        let ticketsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-home-exit-\(UUID().uuidString)")
        let suite = "wai.home.exit.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: ticketsDir)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let now = Date()
        let calendar = Calendar.current
        func past(_ days: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))!
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        }
        HomeTimelineArchive.shared.record([
            TimelineEntry(id: "old-9", time: past(9, 10, 0), title: "九天前的事", detail: "不该出现"),
            TimelineEntry(id: "old-3a", time: past(3, 9, 40), title: "组会", detail: "日历"),
            TimelineEntry(id: "old-3b", time: past(3, 16, 5), title: "论文选题", detail: "列出三个方向"),
            TimelineEntry(id: "old-1a", time: past(1, 11, 20), title: "查机票", detail: "找到三班直飞"),
            TimelineEntry(id: "old-1b", time: past(1, 22, 48), title: "Claude 投稿的「Swift 并发笔记」已收录"),
        ], now: now)
        checkArchiveRoundTrip(now: now, past: past)
        var remaining = [
            WikiBridge.HeldItem(id: "exit-1", agent: "claude-web", target: "pages/vps-web-1-cpa-版本升级.md",
                                op: "new", reason: "新建页面", later: ["wai-island"]),
            WikiBridge.HeldItem(id: "exit-2", agent: "wai", target: "pages/Swift 并发笔记.md", op: "revise", reason: "补充"),
            WikiBridge.HeldItem(id: "exit-3", agent: "codex", target: "pages/定时任务脚本化.md", op: "new", reason: "新建页面"),
        ]
        let queue = WikiHeldQueue(sources: .init(load: { remaining },
                                                  approve: { id in remaining.removeAll { $0.id == id }; return true }),
                                  items: remaining)
        let base = idleServices(suite: suite)
        let services = DesktopServices(liveAgents: base.liveAgents, wikiHeld: queue)
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        let navigation = DesktopNavigation()
        navigation.page = .home
        let root = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
            .environmentObject(services)
            .environment(\.homeBoardSources, idleSources)
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func capture(_ name: String, after delay: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(delay))
            guard let frameView = window.contentView?.superview,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.layoutSubtreeIfNeeded()
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        let effects = HomeExitEffects.shared
        capture("home-exit-0", after: 1.4)
        effects.requests.send(("exit-2", false))
        // 隐身到让位要 dissolveHold 秒,再等一会儿看下面那条补上来
        capture("home-exit-dissolve", after: HomeExitEffects.dissolveHold + 0.14)
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        effects.requests.send(("exit-1", true))
        capture("home-exit-absorb", after: 0.36)
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        effects.requests.send(("exit-3", false))
        capture("home-exit-clear", after: 0.3)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print("home-exit: 最后一条点先放着后在放的特效 \(effects.effects.count) 个(应为 1,整张卡只碎一次)")
        capture("home-exit-done", after: 1.6)
        print("home-exit: 剩余投稿 \(remaining.map(\.id)),先放着 \(queue.deferred.sorted())")

        remaining = [WikiBridge.HeldItem(id: "exit-4", agent: "wai", target: "pages/别处处理.md", op: "new", reason: "新建页面")]
        queue.refresh()
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        remaining = []
        queue.refresh()
        // 首页数据每秒重算一次,等到卡片撤下、特效起来再截
        let removed = Date()
        while effects.effects.isEmpty, Date().timeIntervalSince(removed) < 2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        print("home-exit: 在别处处理掉最后一条后在放的特效 \(effects.effects.count) 个(应为 1)")
        capture("home-exit-elsewhere", after: 0.3)
    }

    /// 往日存档写盘再由新实例读回,条目(含各种点开目标)应一模一样
    @MainActor
    private static func checkArchiveRoundTrip(now: Date, past: (Int, Int, Int) -> Date) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-home-archive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entries = [
            TimelineEntry(id: "rt-done", time: past(2, 9, 30), title: "整理冒烟脚本", detail: "跑完了",
                          target: .done(DoneItem(id: "d1", title: "整理冒烟脚本", detail: "跑完了",
                                                 time: past(2, 9, 30), outcome: .failed, target: .ticket("t-1")))),
            TimelineEntry(id: "rt-chat", time: past(2, 10, 0), title: "侧聊",
                          target: .done(DoneItem(id: "d2", title: "侧聊", detail: "", time: past(2, 10, 0),
                                                 target: .chat(UUID())))),
            TimelineEntry(id: "rt-notice", time: past(1, 8, 0), slot: "全天", title: "组会", tone: .muted,
                          target: .detail(.notice(PanelNotice(key: "n1", title: "组会", subtitle: "日历",
                                                              sections: [.init(label: "地点", text: "三楼")],
                                                              file: URL(fileURLWithPath: "/tmp/a.md"))))),
            TimelineEntry(id: "rt-job", time: past(1, 7, 0), title: "晨报", target: .detail(.job(id: "j1", title: "晨报"))),
            TimelineEntry(id: "rt-profile", time: past(1, 6, 0), title: "关于你",
                          target: .detail(.profileChanges(day: "2026-11-13"))),
            TimelineEntry(id: "rt-file", time: past(1, 5, 0), title: "周报", tone: .failed,
                          target: .file(URL(fileURLWithPath: "/tmp/周报.md"))),
        ]
        let first = HomeTimelineArchive(dir: dir)
        first.record(entries, now: now)
        first.waitForWrites()
        let second = HomeTimelineArchive(dir: dir)
        let wrote = first.pastDays(now: now), read = second.pastDays(now: now)
        print("home-exit: 存档写盘读回一致 \(wrote == read),\(read.count) 天 \(read.values.map(\.count).reduce(0, +)) 条")
    }

    /// 什么都没有的一天:没有会话在跑、没有日程、没有定时任务。
    @MainActor
    private static func idleServices(suite: String) -> DesktopServices {
        DesktopServices(liveAgents: LiveAgentRegistry(originatorReader: { _ in nil }),
                        wikiHeld: WikiHeldQueue(sources: .fixed([]), items: []))
    }

    @MainActor
    private static var idleSources: HomeBoardModel.Sources {
        HomeBoardModel.Sources(jobs: { [] }, proactivity: { .low }, evolve: { nil },
                               evolveAutomation: { false }, agenda: { AgendaSnapshot() })
    }

    /// 只有一篇没写成叙事的回顾(昨天,可以重写)和一次自进化(当天记住、改动、忘掉都有)
    @MainActor
    private static func cardsSources(now: Date) -> HomeBoardModel.Sources {
        let yesterday = HomeDigest.dayString(now.addingTimeInterval(-86_400))
        let runAt = now.addingTimeInterval(-40 * 60)
        let digest = HomeDigest(
            review: .init(day: yesterday, url: URL(fileURLWithPath: "/tmp/fixture-daily.md"),
                          writtenAt: now.addingTimeInterval(-90 * 60),
                          summary: DailyReviewSummary.parse(sampleReview(narrative: false), day: yesterday)),
            profileChanges: [HomeDigest.dayString(runAt): sampleChanges + [
                .init(op: .added, value: "第五条,应收进「还有 1 条变化」"),
            ]])
        return HomeBoardModel.Sources(
            jobs: { [] }, proactivity: { .low },
            evolve: { EvolveRun(at: runAt, distilled: 0) },
            evolveAutomation: { true },
            agenda: { AgendaSnapshot() },
            digest: { digest },
            lastVisit: { now })
    }

    @MainActor
    private static func wikiSources(now: Date) -> HomeBoardModel.Sources {
        let digest = HomeDigest(wiki: HomeDigest.wikiNotes(sampleWikiEvents(now: now)))
        return HomeBoardModel.Sources(jobs: { [] }, proactivity: { .low }, evolve: { nil },
                                      evolveAutomation: { false }, agenda: { AgendaSnapshot() },
                                      digest: { digest }, lastVisit: { now })
    }

    /// 主会话派出三张工单(在跑带一个子智能体、等确认、休眠),另有一个今天完成后已关;
    /// 四个外部会话在三个文件夹里;一条侧聊在问问题,一条回复了还没看。
    @MainActor
    static func homeFixture(ticketsDir: URL, suite: String, now: Date)
    -> (center: SessionCenter, services: DesktopServices) {
        let home = NSHomeDirectory()
        let macHelper = home + "/Project/mac-helper"
        let synapse = home + "/Project/dsh-synapse"
        let noSpeek = home + "/Project/NoSpeek"

        let host = BotCluster(directory: ticketsDir)
        let center = SessionCenter(botCluster: host)
        let main = center.mainChat
        main.messages = [ChatMessage(role: .user, text: "把 Swift 测试迁到新结构，冒烟脚本也整理一下")]

        func ticket(_ id: String, _ title: String, cwd: String, started: TimeInterval,
                    chat: Bool = true) -> ChatSession? {
            var record = Ticket(id: id, title: title, task: title, directory: cwd,
                                model: "claude-opus-5-5", effort: "high", permission: "auto",
                                createdAt: now.addingTimeInterval(-started - 60))
            record.lastWokenAt = now.addingTimeInterval(-started)
            record.lastTurnStartedAt = now.addingTimeInterval(-started)
            guard chat else {
                record.lastTurnEndedAt = now.addingTimeInterval(-started + 600)
                record.lastOutcome = "completed"
                host.insert(record, chat: ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto))
                host.detach(id)
                return nil
            }
            let session = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
            session.customTitle = title
            session.ticketID = id
            host.insert(record, chat: session)
            host.turnStartedAt[id] = now.addingTimeInterval(-started)
            return session
        }

        func steps(_ titles: [String], running: String?) -> [AgentStep] {
            var out = titles.enumerated().map { AgentStep(id: "s\($0.offset)", title: $0.element, state: .done) }
            if let running { out.append(AgentStep(id: "run", title: running, detail: "swift test --filter Ticket", state: .running)) }
            return out
        }

        if let migrate = ticket("t-migrate", "迁移 Swift 测试", cwd: macHelper + "/Tests", started: 750) {
            host.update("t-migrate") {
                $0.task = "把 Swift 测试迁到新的 TicketTests 结构，跑通后写汇报。"
            }
            migrate.isBusy = true
            let done = Array(repeating: "读取 BotCluster.swift", count: 10)
                + ["修改 TicketTests.swift", "运行 swift build", "读取 TicketTests.swift"]
            migrate.messages = [ChatMessage(role: .user, text: "迁移 Swift 测试"),
                                ChatMessage(role: .assistant, text: "", steps: steps(done, running: "运行 swift test…"))]
            var sub = SubagentRecord(id: "t-assert")
            sub.prompt = "修断言。只改 TicketTests 里失败的那几处"
            sub.startedAt = now.addingTimeInterval(-65)
            sub.current = "修改 TicketTests.swift…"
            migrate.subagents = [sub]
        }
        if let smoke = ticket("t-smoke", "整理冒烟脚本", cwd: macHelper, started: 300) {
            smoke.isBusy = true
            smoke.messages = [ChatMessage(role: .user, text: "整理冒烟脚本"),
                              ChatMessage(role: .assistant, text: "", steps: steps(
                                ["读取 tools/ticket-smoke.py", "修改 tools/ticket-smoke.py", "运行 python3 tools/ticket-smoke.py",
                                 "运行 git status", "运行 git diff"], running: nil))]
            let card = ApprovalRequest(command: "git commit -m \"test(工单): 冒烟脚本按阶段拆分\"", cwd: macHelper,
                                       reason: "来自工单「整理冒烟脚本」") { _ in }
            smoke.pendingApproval = card
            main.pendingApproval = card
        }
        _ = ticket("t-tcc", "查 TCC 变化", cwd: home + "/Downloads/tcc", started: 100_000, chat: false)
        _ = ticket("t-weekly", "周报", cwd: home + "/Documents", started: 4_000, chat: false)
        host.update("t-weekly") {
            let ended = now.addingTimeInterval(-3_000)
            $0.lastTurnEndedAt = ended
            $0.reports = [TicketReport(state: .ready, summary: "草稿写好了，放在 ~/Documents/周报.md，还没看", at: ended)]
            $0.ended = TicketEnd(at: ended, by: .bot, outcome: .completed)
        }

        let paper = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        paper.customTitle = "论文选题"
        paper.messages = [ChatMessage(role: .user, text: "论文选题")]
        paper.pendingUserInput = UserInputRequest(questions: [
            UserInputQuestion(id: "q", header: "方向", question: "先做检索增强，还是先搭评测集？", isSecret: false,
                              options: [UserInputOption(label: "检索增强", description: ""),
                                        UserInputOption(label: "评测集", description: "")]),
        ]) { _ in }
        let flights = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        flights.customTitle = "查机票"
        flights.messages = [ChatMessage(role: .user, text: "查机票"),
                            ChatMessage(role: .assistant, text: "找到三班直飞，最早 7:40 起飞")]
        flights.unread = true
        flights.lastActivityAt = now.addingTimeInterval(-1_200)
        center.chatSessions += [paper, flights]

        let live = LiveAgentRegistry(originatorReader: { _ in nil })
        func feed(_ source: HookSource, _ id: String, cwd: String, ago: TimeInterval, prompt: String,
                  _ events: [(String, (inout HookEvent) -> Void)], configure: (inout HookEvent) -> Void = { _ in }) {
            var start = HookEvent(source: source, event: "SessionStart", sessionId: id, cwd: cwd, sessionSource: "startup")
            configure(&start)
            live.apply(start, now: now.addingTimeInterval(-ago))
            live.apply(HookEvent(source: source, event: "UserPromptSubmit", sessionId: id, cwd: cwd, prompt: prompt),
                       now: now.addingTimeInterval(-ago + 2))
            for (index, (name, body)) in events.enumerated() {
                var event = HookEvent(source: source, event: name, sessionId: id, cwd: cwd)
                body(&event)
                live.apply(event, now: now.addingTimeInterval(-Double(events.count - index) * 4))
            }
        }
        feed(.claude, "fixture-router", cwd: macHelper, ago: 1_900, prompt: "Router-workers",
             [("PreToolUse", { $0.toolName = "Bash"; $0.toolSummary = "python3 tools/ticket-smoke.py" })],
             configure: { $0.entrypoint = "cli" })
        feed(.codex, "fixture-review", cwd: macHelper, ago: 2_400, prompt: "审查工具迁移",
             [("PermissionRequest", { $0.toolName = "apply_patch" })],
             configure: { $0.bundleId = "com.openai.codex" })
        feed(.deepseek, "fixture-synapse", cwd: synapse + "/src", ago: 1_520, prompt: "重构 synapse 插件加载",
             [("PreToolUse", { $0.toolName = "Bash"; $0.toolSummary = "pnpm test" })])
        feed(.claude, "fixture-export", cwd: noSpeek, ago: 640, prompt: "调整导出格式",
             [("PreToolUse", { $0.toolName = "Edit"; $0.toolSummary = "export.py" })],
             configure: { $0.entrypoint = "claude-desktop" })

        // 一条待收录的投稿;暂扣之后这页又被这段对话改过
        let held = [WikiBridge.HeldItem(id: "fixture-held", agent: "claude-web", target: "pages/Swift 并发笔记.md",
                                        op: "new", reason: "新建页面", later: ["wai-island"])]
        let services = DesktopServices(liveAgents: live, wikiHeld: WikiHeldQueue(sources: .fixed(held), items: held))
        return (center, services)
    }

    /// 首页的合成数据源:两条定时任务、今天的日程与提醒、一次自进化、一篇回顾与一条收录;上次来访在一个半小时前。
    @MainActor
    static func homeSources(now: Date) -> HomeBoardModel.Sources {
        let calendar = Calendar.current
        let signedAt = calendar.date(byAdding: .hour, value: -2, to: now) ?? now
        let clock = HomeClock.time(signedAt)
        let jobs = [
            ScheduledJob(id: "fixture-signin", title: "科研通签到", schedule: .daily(times: [clock]), prompt: "",
                         lastRunAt: signedAt, lastResult: "签到成功"),
            ScheduledJob(id: ScheduledJob.proactiveCheckID, title: "主动检查", schedule: .interval(everyMinutes: 30), prompt: "",
                         lastRunAt: now.addingTimeInterval(-20 * 60)),
            // 没跑成的一条:时间线画成报错卡
            ScheduledJob(id: "fixture-papers", title: "每日论文速递", schedule: .interval(everyMinutes: 360), prompt: "",
                         lastRunAt: now.addingTimeInterval(-12 * 60),
                         lastResult: ScheduledJob.failureMark + " unexpected status 503 Service Unavailable: "
                            + "auth_unavailable: no auth available (providers=antigravity)"),
        ]
        let agenda = AgendaSnapshot(entries: [
            AgendaEntry(id: "standup", kind: .event, title: "早会", start: now.addingTimeInterval(-3 * 3600),
                        end: now.addingTimeInterval(-2.5 * 3600), allDay: false),
            AgendaEntry(id: "meeting", kind: .event, title: "组会", start: now.addingTimeInterval(2 * 3600),
                        end: now.addingTimeInterval(3 * 3600), allDay: false),
            AgendaEntry(id: "report", kind: .reminder, title: "交实验报告", start: nil, end: nil, allDay: false),
        ])
        let yesterday = HomeDigest.dayString(now.addingTimeInterval(-86_400))
        let digest = HomeDigest(
            review: .init(day: yesterday,
                          url: URL(fileURLWithPath: "/tmp/fixture-daily.md"),
                          writtenAt: now.addingTimeInterval(-70 * 60),
                          summary: DailyReviewSummary.parse(sampleReview(narrative: true), day: yesterday)),
            wiki: HomeDigest.wikiNotes(sampleWikiEvents(now: now)),
            learnedToday: 3,
            profileChanges: [HomeDigest.dayString(now.addingTimeInterval(-5 * 3600)): sampleChanges])
        return HomeBoardModel.Sources(
            jobs: { jobs }, proactivity: { .high },
            evolve: { EvolveRun(at: now.addingTimeInterval(-5 * 3600), distilled: 1) },
            evolveAutomation: { true },
            agenda: { agenda },
            digest: { digest },
            lastVisit: { now.addingTimeInterval(-90 * 60) })
    }

    /// 投稿事件样例(新的在前):一份还在处理、四份收进、一份没纳入,相隔都不到半小时,合成一张投稿卡
    static func sampleWikiEvents(now: Date) -> [WikiEvent] {
        let iso = ISO8601DateFormatter()
        func event(_ seq: Int, _ minutesAgo: Double, _ kind: String, _ source: String, _ agent: String,
                   _ op: String, _ title: String) -> WikiEvent {
            var e = WikiEvent(kind: kind, id: "fixture-\(seq)", source: source, agent: agent, op: op, title: title)
            e.seq = seq
            e.ts = iso.string(from: now.addingTimeInterval(-minutesAgo * 60))
            return e
        }
        return [
            event(6, 26, "enqueued", "inbox", "inbox-raw", "ingest", "uiarc 源码 dialog 模态对话框"),
            event(5, 29, "merged", "inbox", "claude-web", "new", "WAI 凭证卡片不传值时不渲染输入框"),
            event(4, 33, "merged", "internal", "wai-lint", "revise", "uiarc 源码 json-viewer"),
            event(3, 45, "merged", "inbox", "claude-web", "new", "Swift 并发笔记"),
            event(2, 50, "rejected", "inbox", "inbox-raw", "ingest", "uiarc 源码 donut chart 环形图"),
            event(1, 52, "merged", "inbox", "inbox-raw", "ingest", "uiarc 源码 line chart 折线图"),
        ]
    }

    /// 回顾文件样例:带叙事的一天,或只记下时间轴的一天
    static func sampleReview(narrative: Bool) -> String {
        """
        # 每日回顾 2026-11-13

        \(narrative ? "这一天从 09:10 前后的 Claude 工作线程开始，在 Waisland 项目的开源文档设计上延续着开发节奏，随后穿插查看用量配额与接口布局、记忆架构相关的讨论，下午主要在测试墨盾桌面端和整理设置页。" : "_（叙事暂缺——模型不可用或校验未过，本日仅确定性时间轴。）_")

        ## 时间轴

        - 09:10–09:20 [开发·6m] 继续在 Claude 里推进 Waisland 的开源文档
        - 09:40–10:00 [浏览·19m] 在 GitHub 搜代码、看组件模板
        - 10:00–11:20 [开发·1h07m] 调整 API 代理的凭据与配额
        - 11:20–11:30 [Electron·8m] 指导工作台界面细节
        - 13:20–15:30 [开发·1h51m] 测试墨盾桌面端
        - 18:50–19:20 [沟通·15m] 在聊天软件和控制台之间排查模型请求失败
        - 20:00–20:40 [浏览·27m] 配置 AstrBot 的平台适配器

        ## 看了什么

        - 12:40 Google 学生优惠验证通过 — 学生方案 12 个月免费
        - 13:10 B 站《谷雨》第 6 集剧情拆解 — 镜头与人物分析
        - 13:20 另一条 — 不该出现

        ## 值得记住

        - 16:50 Edge 的直播标签页内存涨到 1.5 GB
        """
    }

    static let sampleChanges: [ProfileChanges.Line] = [
        .init(op: .added, value: "用 DesignBookmark 找动效参考"),
        .init(op: .added, value: "持续开发 waisland，涉及界面与预览区布局重构、Router-worker 架构调整、记忆机制文档"),
        .init(op: .updated, value: "常用 Edge 看虎牙直播的 CS2 赛事", previous: "常用 Chrome 看直播"),
        .init(op: .removed, value: "每天早上先看邮件"),
    ]

    /// 性能探针用的首页(`WAI_PERF=home`):今天的合成数据同 `home-timeline`,往日存档灌进与真实使用相当的量
    /// (前 6 天约 180 条,其中一天 119 条)。存档须已指到临时目录(由探针在首次取用前设好环境变量)。
    @MainActor
    static func perfHomeRoot(ticketsDir: URL, suite: String) -> AnyView {
        let now = Date()
        let calendar = Calendar.current
        var past: [TimelineEntry] = []
        for (days, count) in [(1, 17), (2, 15), (3, 6), (4, 16), (5, 119), (6, 1)] {
            let start = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))!
            past.append(TimelineEntry(id: "today:job-run:proactive-check",
                                      time: start.addingTimeInterval(9 * 3600),
                                      title: "主动检查", detail: "本轮无需要打扰的事项",
                                      target: .detail(.job(id: ScheduledJob.proactiveCheckID, title: "主动检查"))))
            past.append(TimelineEntry(id: "done:evolve",
                                      time: start.addingTimeInterval(13 * 3600),
                                      title: "WAI 又加深了对你的了解",
                                      target: .detail(.profileChanges(day: HomeDigest.dayString(start, calendar: calendar))),
                                      changes: sampleChanges))
            for k in 0..<3 {
                past.append(TimelineEntry(id: "wiki:\(days * 10 + k)",
                                          time: start.addingTimeInterval(14 * 3600 + Double(k) * 120),
                                          title: "会话整理新建了「性能探针第 \(days)-\(k) 条」"))
            }
            for i in 0..<count {
                let time = start.addingTimeInterval(8 * 3600 + Double(i) * 14 * 60 / Double(max(1, count / 40)))
                past.append(TimelineEntry(id: "perf-\(days)-\(i)", time: time,
                                          title: i % 3 == 0 ? "工单「整理冒烟脚本」完成" : "主动检查",
                                          detail: i % 2 == 0 ? "读了 4 个文件，改了 2 处" : nil,
                                          target: .file(URL(fileURLWithPath: "/tmp/perf-\(i).md"))))
            }
        }
        HomeTimelineArchive.shared.record(past, now: now)
        let fixture = homeFixture(ticketsDir: ticketsDir, suite: suite, now: now)
        RunTracker.shared.preview([sampleJobRun(now: now, startedAt: now.addingTimeInterval(-20 * 60))])
        let navigation = DesktopNavigation()
        navigation.page = .home
        return AnyView(DesktopRootView(surface: SurfaceState(center: fixture.center), navigation: navigation) { _ in }
            .environmentObject(fixture.services)
            .environment(\.homeBoardSources, homeSources(now: now)))
    }

    /// 与主窗口同一个窗口类出图;窗口全透明,不会出现在屏幕上。
    @MainActor
    private static func captureHome<V: View>(_ view: V, name: String, dir: URL) {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        window.repositionTrafficLights()
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }
}
