import XCTest
@testable import Waisland

/// 首页:画布的分组与连线、排版不重叠、「等你处理」、今天的安排与结果、时间线的归约,以及派活栏的那句话。
/// 时间、项目与会话全部合成,不读用户的登记表、任务表或日历。
@MainActor
final class HomeDispatchTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()

    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 4) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func ticket(_ id: String, _ title: String, cwd: String, created: Date,
                        woken: Date? = nil) -> Ticket {
        var t = Ticket(id: id, title: title, task: title, directory: cwd, model: nil, effort: nil,
                       permission: "auto", createdAt: created)
        t.lastWokenAt = woken ?? created
        return t
    }

    private func live(_ source: HookSource, _ id: String, cwd: String?, state: LiveAgentRegistry.State,
                      entry: LiveAgentRegistry.Entry = .cli, started: Date) -> LiveAgentRegistry.Session {
        LiveAgentRegistry.Session(id: .init(source: source, sessionId: id), state: state, cwd: cwd, entry: entry,
                                  title: "会话 \(id)", lastStep: "Bash · ls", waitingFor: state == .waiting ? "Bash · rm x" : nil,
                                  subagentCount: 0, startedAt: started, lastEventAt: started, endedAt: nil,
                                  transcriptPath: nil)
    }

    // MARK: - 画布的图

    func testGraphBoxesTicketsWithOtherAgentsAndOnlyDrawsWAIDispatchEdges() {
        var sources = DispatchGraph.Sources()
        sources.main = .running
        var running = DispatchGraph.Sources.TicketSource(
            ticket: ticket("t-a", "迁移测试", cwd: "/p/mac-helper/app", created: at(9)), stage: .working,
            steps: [AgentStep(id: "1", title: "读取 A.swift", state: .done),
                    AgentStep(id: "2", title: "运行 swift test…", state: .running)],
            turnStartedAt: at(10))
        var sub = SubagentRecord(id: "t-sub")
        sub.prompt = "修断言。顺便看看日志"
        running.subagents = [sub]
        let resting = DispatchGraph.Sources.TicketSource(
            ticket: ticket("t-b", "查 TCC", cwd: "/tmp/elsewhere", created: at(8)), stage: .idle)
        sources.tickets = [running, resting]
        sources.nextJob = (ScheduledJob(id: "proactive-check", title: "主动检查", schedule: .interval(everyMinutes: 30), prompt: ""), at(11))
        sources.live = [
            live(.codex, "c1", cwd: "/p/mac-helper/tools/x", state: .waiting, entry: .codexApp, started: at(9, 30)),
            live(.deepseek, "d1", cwd: "/p/dsh", state: .running, entry: .deepseekHarness, started: at(9, 10)),
            live(.claude, "e1", cwd: nil, state: .ended, started: at(9)),
            live(.claude, "x", cwd: "/p/mac-helper", state: .running, started: at(9, 40)),
        ]

        let graph = DispatchGraph.build(sources)

        XCTAssertEqual(graph.hub.map(\.id), [.job("proactive-check"), .main])
        XCTAssertEqual(graph.node(.main)?.dispatched, 2)
        XCTAssertEqual(graph.node(.main)?.status, .running)
        // 工单与其它智能体框在同一块里,不按文件夹分
        XCTAssertEqual(graph.groups.map(\.id), [.all])
        XCTAssertEqual(graph.groups.first?.title, "工单与其它智能体")
        XCTAssertTrue(graph.groups[0].rows.contains { $0.map(\.id) == [.ticket("t-a"), .subagent(ticket: "t-a", thread: "t-sub")] },
                      "每行一张工单,后面跟它的子智能体")
        XCTAssertEqual(Set(graph.groups[0].externals.map(\.id)),
                       [.external(.codex, "c1"), .external(.deepseek, "d1"), .external(.claude, "x")])
        XCTAssertEqual(graph.node(.external(.codex, "c1"))?.status, .waiting)
        XCTAssertNil(graph.node(.external(.claude, "e1")), "已结束的外部会话不画")

        let node = graph.node(.ticket("t-a"))
        XCTAssertEqual(node?.step, "运行 swift test")
        XCTAssertEqual(node?.stepCount, 2)
        XCTAssertEqual(node?.startedAt, at(10))
        XCTAssertEqual(graph.node(.subagent(ticket: "t-a", thread: "t-sub"))?.title, "修断言")
        XCTAssertEqual(graph.node(.external(.codex, "c1"))?.place, "Codex App")

        // 连线只有 WAI 的派活关系;外部会话没有
        XCTAssertEqual(Set(graph.edges), [
            DispatchEdge(from: .job("proactive-check"), to: .main, style: .schedule),
            DispatchEdge(from: .main, to: .ticket("t-a"), style: .flowing),
            DispatchEdge(from: .main, to: .ticket("t-b"), style: .resting),
            DispatchEdge(from: .ticket("t-a"), to: .subagent(ticket: "t-a", thread: "t-sub"), style: .flowing),
        ])
        XCTAssertEqual(graph.waiActiveCount, 1)
        XCTAssertEqual(graph.externalActiveCount, 3)

        let others = graph.filtered(.others)
        XCTAssertTrue(others.hub.isEmpty)
        XCTAssertTrue(others.edges.isEmpty)
        XCTAssertEqual(others.groups.map(\.title), ["其它智能体"], "只看其它智能体时框里没有工单")
        let wai = graph.filtered(.wai)
        XCTAssertEqual(wai.groups.map(\.title), ["工单"])
        XCTAssertTrue(wai.groups.allSatisfy { $0.externals.isEmpty })
    }

    func testRestingTicketsAreCapped() {
        var sources = DispatchGraph.Sources()
        sources.tickets = (0..<9).map { i in
            .init(ticket: ticket("t-\(i)", "任务 \(i)", cwd: "/w", created: at(1, i), woken: at(2, i)),
                  stage: i == 0 ? .working : .idle)
        }
        let graph = DispatchGraph.build(sources)
        let nodes = graph.nodes.filter { $0.kind == .ticket }
        XCTAssertEqual(nodes.count, 1 + DispatchGraph.restingTicketLimit, "在跑的全画,等后续的只画最近唤醒的几张")
        XCTAssertTrue(nodes.contains { $0.id == .ticket("t-0") })
        XCTAssertFalse(nodes.contains { $0.id == .ticket("t-1") }, "最久没唤醒的工单不画")
    }

    // MARK: - 排版

    func testLayoutNeverOverlapsAndIsDeterministic() {
        var sources = DispatchGraph.Sources()
        sources.nextJob = (ScheduledJob(id: "j", title: "签到", schedule: .daily(times: ["09:00"]), prompt: ""), at(9))
        sources.tickets = (0..<7).map { i in
            var w = DispatchGraph.Sources.TicketSource(
                ticket: ticket("t-\(i)", "任务 \(i)", cwd: i == 6 ? "/nowhere" : "/proj/p\(i % 3)", created: at(1, i)),
                stage: [TicketStage.working, .needsAnswer, .idle, .needsBlocked][i % 4])
            w.subagents = (0..<(i % 3)).map { SubagentRecord(id: "sub-\(i)-\($0)") }
            return w
        }
        sources.live = (0..<11).map { i in
            live(HookSource.allCases[i % 3], "s\(i)", cwd: i % 4 == 0 ? nil : "/proj/p\(i % 5)",
                 state: i % 2 == 0 ? .running : .waiting, started: at(3, i))
        }
        let graph = DispatchGraph.build(sources)

        let layouts = [DispatchLayout.compute(graph, metrics: .board),
                       DispatchLayout.compute(graph, metrics: .expanded),
                       DispatchLayout.compute(graph, metrics: .board, fitting: CGSize(width: 900, height: 420)),
                       DispatchLayout.compute(graph, metrics: .expanded, fitting: CGSize(width: 700, height: 760))]
        XCTAssertEqual(layouts[2], DispatchLayout.compute(graph, metrics: .board, fitting: CGSize(width: 900, height: 420)),
                       "同一张图在同一视口里排出同一个结果")
        for layout in layouts {
            let ids = graph.nodes.map(\.id)
            XCTAssertEqual(Set(layout.frames.keys), Set(ids))
            let cells = ids.compactMap { layout.cell($0) }
            for i in cells.indices {
                for j in cells.indices where j > i {
                    XCTAssertFalse(cells[i].intersects(cells[j]), "节点 \(ids[i]) 与 \(ids[j]) 重叠")
                }
            }
            let boxes = graph.groups.compactMap { layout.boxes[$0.id] }
            XCTAssertEqual(boxes.count, graph.groups.count)
            for i in boxes.indices {
                for j in boxes.indices where j > i {
                    XCTAssertFalse(boxes[i].intersects(boxes[j]), "框重叠")
                }
            }
            for group in graph.groups {
                let box = layout.boxes[group.id]!
                for node in group.nodes {
                    XCTAssertTrue(box.contains(layout.cell(node.id)!), "\(node.id) 出了自己的框")
                }
            }
            let hubRight = graph.hub.compactMap { layout.frames[$0.id]?.maxX }.max()!
            XCTAssertTrue(boxes.allSatisfy { $0.minX > hubRight }, "项目框都在枢纽列右边")
            let bounds = CGRect(origin: .zero, size: layout.size)
            XCTAssertTrue(boxes.allSatisfy { bounds.contains($0) })
            for edge in graph.edges {
                guard let path = layout.path(for: edge, groupOf: graph.group(of:)) else {
                    return XCTFail("\(edge) 没有路径")
                }
                XCTAssertFalse(path.curved, "主会话到各列的连线都走折线")
                // 折线不穿过别的节点,也不穿过目标所在框以外的项目框
                let own = graph.group(of: edge.to)
                let obstacles = ids.filter { $0 != edge.from && $0 != edge.to }.compactMap { layout.cell($0) }
                    + graph.groups.filter { $0.id != own && $0.id != graph.group(of: edge.from) }
                        .compactMap { layout.boxes[$0.id] }
                for (a, b) in zip(path.points, path.points.dropFirst()) {
                    for step in 0...40 {
                        let t = CGFloat(step) / 40
                        let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                        XCTAssertFalse(obstacles.contains { $0.insetBy(dx: 1, dy: 1).contains(p) },
                                       "\(edge) 穿过了别的节点或框")
                    }
                }
            }
        }
    }

    // MARK: - 等你处理

    func testNeedsYouDedupsForwardedCardsAndResolvesEverywhere() {
        let center = SessionCenter(botCluster: BotCluster(directory: tempDir()))
        let host = center.botCluster
        let botChat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
        host.insert(ticket("t-a", "整理冒烟脚本", cwd: "/tmp", created: at(9)), chat: botChat)
        var stuck = ticket("t-stuck", "续签证书", cwd: "/tmp", created: at(8))
        stuck.lastTurnStartedAt = at(8)
        stuck.reports = [TicketReport(state: .blocked, summary: "缺 DNS 账号的登录\n第二行", at: at(8, 30))]
        host.insert(stuck, chat: ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto))
        let side = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        side.customTitle = "论文选题"
        center.chatSessions.append(side)

        var decided: [Bool] = []
        let forwarded = ApprovalRequest(command: "git commit -m x\n更多", cwd: "/tmp") { decided.append($0) }
        botChat.pendingApproval = forwarded
        center.mainChat.pendingApproval = forwarded
        let next = ApprovalRequest(command: "rm y", cwd: nil) { _ in }
        center.mainChat.queuedApprovals = [next]
        var answers: [[String: [String]]] = []
        side.pendingUserInput = UserInputRequest(questions: [
            UserInputQuestion(id: "q", header: "方向", question: "先做检索还是评测？", isSecret: false, options: []),
        ]) { answers.append($0) }

        let waiting = live(.codex, "c1", cwd: "/x", state: .waiting, entry: .codexApp, started: at(9))
        let held = [WikiBridge.HeldItem(id: "h1", agent: "claude-web", target: "pages/swift-并发.md", op: "new"),
                    WikiBridge.HeldItem(id: "h2", agent: nil, target: nil, op: "revise")]
        let items = NeedsYou.collect(chats: NeedsYou.chatCards(center: center),
                                     stuck: NeedsYou.stuckTickets(center: center), held: held,
                                     deferred: ["h2"], waiting: [waiting])

        XCTAssertEqual(items.map(\.kind), [.approval, .question, .ticket, .external, .held])
        XCTAssertEqual(items[2].text, "工单「续签证书」受阻：缺 DNS 账号的登录")
        XCTAssertEqual(items[0].text, "「整理冒烟脚本」想执行", "转来的卡按工单标来源,只出一行")
        XCTAssertEqual(items[0].code, "git commit -m x")
        XCTAssertEqual(items[1].text, "「论文选题」问你：先做检索还是评测？")
        XCTAssertEqual(items[3].text, "Codex 在 Codex App 里等你确认")
        XCTAssertEqual(items[3].code, "Bash · rm x")
        XCTAssertEqual(items[4].text, "投稿「swift-并发」等你决定要不要收录")
        XCTAssertEqual(items[4].source, "Claude 网页版")

        center.resolveCard(forwarded, approve: true)
        XCTAssertEqual(decided, [true])
        XCTAssertNil(botChat.pendingApproval)
        XCTAssertTrue(center.mainChat.pendingApproval === next, "主会话排着的下一张补上")
        XCTAssertTrue(center.mainChat.queuedApprovals.isEmpty)

        center.resolveCard(side.pendingUserInput!, answers: ["q": ["先做评测"]])
        XCTAssertEqual(answers, [["q": ["先做评测"]]])
        XCTAssertNil(side.pendingUserInput)
    }

    // MARK: - 今天

    func testNextJobFollowsTheSchedulerRules() {
        let every = ScheduledJob(id: "e", title: "巡检", schedule: .interval(everyMinutes: 30), prompt: "", lastScheduledRunAt: at(10))
        XCTAssertEqual(TodayAgenda.nextFire(every, now: at(10, 10), calendar: calendar), at(10, 30))
        XCTAssertEqual(TodayAgenda.nextFire(every, now: at(11), calendar: calendar), at(11), "过点未跑记为现在")
        var never = every
        never.lastScheduledRunAt = nil
        XCTAssertEqual(TodayAgenda.nextFire(never, now: at(8), calendar: calendar), at(8, 30), "刚新建还没基线的间隔任务从下一个周期算")

        var daily = ScheduledJob(id: "d", title: "签到", schedule: .daily(times: ["09:00"]), prompt: "",
                                 scheduleUpdatedAt: at(7))
        XCTAssertEqual(TodayAgenda.nextFire(daily, now: at(8), calendar: calendar), at(9))
        daily.scheduleUpdatedAt = at(9, 30)
        XCTAssertEqual(TodayAgenda.nextFire(daily, now: at(10), calendar: calendar), at(9, day: 5), "新建时今天的时刻已过,不立刻补跑")
        daily.scheduleUpdatedAt = at(8)
        XCTAssertEqual(TodayAgenda.nextFire(daily, now: at(10), calendar: calendar), at(10), "基线早于今天计划时刻而错过时补跑")
        daily.lastScheduledRunAt = at(9, 1)
        XCTAssertEqual(TodayAgenda.nextFire(daily, now: at(10), calendar: calendar), at(9, day: 5))
        XCTAssertNil(TodayAgenda.nextFire(ScheduledJob(id: "m", title: "手动", schedule: .manual, prompt: ""), now: at(8)))

        var builtin = ScheduledJob(id: ScheduledJob.proactiveCheckID, title: "主动检查", schedule: .interval(everyMinutes: 30),
                                   prompt: "", enabled: false, lastScheduledRunAt: at(7, 50))
        var disabled = daily
        disabled.enabled = false
        let jobs = [builtin, disabled, every]
        XCTAssertEqual(TodayAgenda.nextJob(jobs, level: .high, now: at(8), calendar: calendar)?.job.id,
                       ScheduledJob.proactiveCheckID, "内置任务在「高」档无视自己的开关")
        XCTAssertEqual(TodayAgenda.nextJob(jobs, level: .low, now: at(8), calendar: calendar)?.job.id, "e")
        XCTAssertNil(TodayAgenda.nextJob(jobs, level: .off, now: at(8), calendar: calendar))
        builtin.enabled = true
        XCTAssertEqual(TodayAgenda.nextJob([builtin], level: .low, now: at(8), calendar: calendar)?.job.id, nil)
    }

    func testTodayIsOrderedWithDoneAndNextMarks() {
        let now = at(11)
        let ran = ScheduledJob(id: "sign", title: "科研通签到", schedule: .daily(times: ["09:00"]), prompt: "",
                               lastRunAt: at(9), lastResult: "签到成功")
        let quiet = ScheduledJob(id: "q", title: "安静任务", schedule: .interval(everyMinutes: 60), prompt: "",
                                 lastRunAt: at(10, 30), lastResult: "静默")
        let yesterday = ScheduledJob(id: "y", title: "昨天的", schedule: .daily(times: ["08:00"]), prompt: "", lastRunAt: at(8, day: 3))
        let next = (job: ScheduledJob(id: "check", title: "主动检查", schedule: .interval(everyMinutes: 30), prompt: ""), due: at(11, 30))
        let agenda = [
            AgendaEntry(id: "meet", kind: .event, title: "组会", start: at(14), end: at(15), allDay: false),
            AgendaEntry(id: "stand", kind: .event, title: "早会", start: at(8), end: at(8, 30), allDay: false),
            AgendaEntry(id: "trip", kind: .event, title: "出差", start: at(0), end: at(0, day: 5), allDay: true),
            AgendaEntry(id: "report", kind: .reminder, title: "交实验报告", start: nil, end: nil, allDay: false),
        ]
        let items = TodayAgenda.build(jobs: [ran, quiet, yesterday], nextJob: next, agenda: agenda,
                                      evolveNext: at(12), now: now, calendar: calendar)
        XCTAssertEqual(items.map(\.title), ["出差", "早会", "科研通签到", "安静任务", "主动检查", "自进化固结", "组会", "交实验报告"])
        XCTAssertEqual(items.map(\.mark), [.upcoming, .past, .done, .done, .next, .upcoming, .upcoming, .upcoming])
        XCTAssertEqual(items[2].note, "签到成功")
        XCTAssertEqual(items[3].note, "已完成", "静默的结果不当成果展示")
        XCTAssertEqual(TodayAgenda.evolveNext(lastRun: at(1), automation: true, now: now), at(13))
        XCTAssertNil(TodayAgenda.evolveNext(lastRun: at(1), automation: false, now: now))
    }

    // MARK: - 刚完成

    func testDoneListsTodaysTicketTurnsUnreadChatsAndEvolve() {
        let now = at(12)
        var done = ticket("t-a", "周报", cwd: "/w", created: at(8))
        done.lastTurnEndedAt = at(11, 8)
        done.lastOutcome = "completed"
        done.reports = [TicketReport(state: .ready, summary: "\n草稿写好了，还没看\n第二行", at: at(11, 8))]
        var failed = ticket("t-b", "跑测试", cwd: "/w", created: at(8))
        failed.lastTurnEndedAt = at(10)
        failed.lastOutcome = "error"
        var old = ticket("t-c", "昨天", cwd: "/w", created: at(8, day: 3))
        old.lastTurnEndedAt = at(20, day: 3)
        old.lastOutcome = "completed"
        let chatID = UUID()
        let items = JustDone.build(
            tickets: [done, failed, old],
            unread: [.init(id: chatID, title: "查机票", preview: "找到三班直飞", at: at(11, 30))],
            evolve: EvolveRun(at: at(6), distilled: 1), now: now, calendar: calendar)
        XCTAssertEqual(items.map(\.title), ["查机票", "周报", "跑测试", "自进化"])
        XCTAssertEqual(items[1].detail, "草稿写好了，还没看")
        XCTAssertEqual(items[2].outcome, .failed)
        XCTAssertEqual(items[0].target, .chat(chatID))
        XCTAssertEqual(items[3].detail, "固结完成，蒸馏 1 个技能")
        XCTAssertTrue(JustDone.build(tickets: [], unread: [], evolve: EvolveRun(at: at(6, day: 2)),
                                     now: now, calendar: calendar).isEmpty, "一天前的固结不算刚完成")
    }

    // MARK: - 时间线

    func testTimelineRefreshFollowsEventBoundariesExpiryAndMidnight() {
        let event = TodayItem(id: "event", kind: .event, title: "会议", time: at(10), end: at(11))
        let evolve = EvolveRun(at: at(12, day: 3))
        func next(_ now: Date) -> Date {
            HomeFeed.nextUpdate(today: [event], evolve: evolve, now: now, calendar: calendar)
        }
        XCTAssertEqual(next(at(9)), at(10))
        XCTAssertEqual(next(at(10)), at(11))
        XCTAssertEqual(next(at(11)), at(12))
        XCTAssertEqual(next(at(12)), at(0, day: 5))
    }

    func testTimelineSplitsTodayAroundNowAndMarksWhatIsNewSinceLastVisit() {
        let now = at(11)
        let ran = ScheduledJob(id: "sign", title: "科研通签到", schedule: .daily(times: ["09:00"]), prompt: "",
                               lastRunAt: at(9), lastResult: "签到成功")
        let agenda = [
            AgendaEntry(id: "stand", kind: .event, title: "早会", start: at(8), end: at(8, 30), allDay: false),
            AgendaEntry(id: "review", kind: .event, title: "评审", start: at(10, 30), end: at(11, 30), allDay: false),
            AgendaEntry(id: "meet", kind: .event, title: "组会", start: at(14), end: at(15), allDay: false),
            AgendaEntry(id: "trip", kind: .event, title: "出差", start: at(0), end: at(0, day: 5), allDay: true),
            AgendaEntry(id: "report", kind: .reminder, title: "交实验报告", start: nil, end: nil, allDay: false),
        ]
        let today = TodayAgenda.build(jobs: [ran], nextJob: nil, agenda: agenda, evolveNext: nil,
                                      now: now, calendar: calendar)
        let done = [DoneItem(id: "ticket:a", title: "周报", detail: "写好了", time: at(10, 40), target: .ticket("t-a"))]
        let digest = HomeDigest(
            review: .init(day: "2026-11-03", url: URL(fileURLWithPath: "/tmp/d.md"), writtenAt: at(0, 40)),
            wiki: [.init(seq: 7, text: "「并发笔记」已收录", at: at(9, 30), declined: false),
                   .init(seq: 3, text: "昨天的", at: at(20, day: 3), declined: false)])
        let line = HomeTimeline.build(today: today, done: done, digest: digest, lastVisit: at(10),
                                      now: now, calendar: calendar)
        XCTAssertEqual(line.earlier.map(\.title), ["昨天的回顾写好了", "早会", "科研通签到", "知识库投稿", "周报"])
        XCTAssertEqual(line.earlier[3].batch?.map(\.title), ["「并发笔记」已收录"], "投稿合进投稿卡,存档时拆回一份一条")
        XCTAssertTrue(line.happened.contains { $0.id == "wiki:7" })
        XCTAssertEqual(line.freshFrom, 4, "上次来访之后才发生的只有周报")
        XCTAssertEqual(line.ongoing.map(\.title), ["评审"], "已开始还没结束的日程算正在进行")
        XCTAssertEqual(line.upcoming.map(\.title), ["出差", "组会", "交实验报告"])
        XCTAssertEqual(line.upcoming.map(\.slot), ["全天", nil, "今天"])
        XCTAssertEqual(line.upcoming[1].tone, .next)
        let first = HomeTimeline.build(today: today, done: done, digest: digest, lastVisit: nil,
                                       now: now, calendar: calendar)
        XCTAssertEqual(first.freshFrom, 0, "没来过时今天的事都算新的")
    }

    /// 运行卡片:在跑的定时任务带 key 画成卡片、点开看运行详情,几条可以同时在跑;
    /// 停下的那次写「停下了」;存档里残留的在跑一律当成没跑完
    func testTimelineMarksRunsForRunningCards() {
        let now = at(11)
        let check = ScheduledJob(id: "check", title: "主动检查", schedule: .interval(everyMinutes: 30), prompt: "", lastRunAt: at(10, 50))
        let sign = ScheduledJob(id: "sign", title: "科研通签到", schedule: .daily(times: ["09:00"]), prompt: "",
                                lastRunAt: at(9), lastResult: "静默")
        let digest = ScheduledJob(id: "digest", title: "邮件摘要", schedule: .interval(everyMinutes: 60), prompt: "", lastRunAt: at(10, 55))
        let today = TodayAgenda.build(jobs: [check, sign, digest], nextJob: nil, agenda: [], evolveNext: nil, now: now,
                                      running: ["check", "digest"], calendar: calendar)
        let signKey = LiveRun.jobKey(jobID: "sign", startedAt: at(9))
        let line = HomeTimeline.build(today: today, done: [], digest: HomeDigest(), lastVisit: nil, now: now,
                                      runs: [signKey: .stopped], calendar: calendar)
        let running = line.earlier.first { $0.title == "主动检查" }
        XCTAssertEqual(running?.live, .running)
        XCTAssertEqual(running?.runKey, LiveRun.jobKey(jobID: "check", startedAt: at(10, 50)))
        XCTAssertEqual(running?.target, .detail(.run(key: running?.runKey ?? "", title: "主动检查")))
        XCTAssertEqual(line.earlier.first { $0.title == "邮件摘要" }?.live, .running, "两条任务同时在跑")
        let stopped = line.earlier.filter { $0.title == "科研通签到" }
        XCTAssertEqual(stopped.map(\.live), [nil])
        XCTAssertEqual(stopped.first?.detail, "停下了")

        var stale = TimelineEntry(id: "today:job-run:check", time: at(10, day: 3), title: "主动检查", tone: .running)
        stale.live = .running
        let settled = HomeTimeline.settledArchived(stale)
        XCTAssertEqual([settled.live == nil ? "-" : "live", settled.detail ?? ""], ["-", "没跑完"])
    }

    /// 运行 key 拆回任务 id(任务 id 里可以有 @);任务回复里只有 tell_user 的话,空着就是还没开口
    func testRunKeysAndQuietReplies() {
        XCTAssertTrue(RunTracker.isBlank(" \n"))
        XCTAssertFalse(RunTracker.isBlank("下午有组会"))
        XCTAssertEqual(RunTracker.jobParts("job:a@b@100")?.0, "a@b")
    }

    // MARK: - 派活栏

    func testBoardDispatchLeavesTheDirectoryToTheMainSession() {
        XCTAssertEqual(SessionCenter.boardDispatch(task: "  查资料\n")?.text,
                       "开一张工单来做：查资料\n工作目录没指定，按任务决定要不要指定。")
        XCTAssertNil(SessionCenter.boardDispatch(task: " \n "))
    }

    /// 回顾卡片:时间轴按分类累加时长,应用名并进「其他」;叙事暂缺那行不算叙事;「看了什么」只取头两条、破折号前半句。
    func testDailyReviewSummaryParsesShares() {
        let missing = DailyReviewSummary.parse(SnapshotRenderer.sampleReview(narrative: false), day: "2026-11-13")
        XCTAssertNil(missing.narrative)
        XCTAssertEqual(missing.shares.map(\.name), ["开发", "浏览", "沟通", "其他"])
        XCTAssertEqual(missing.shares.map(\.minutes), [184, 46, 15, 8])
        XCTAssertEqual(missing.totalMinutes, 253)
        XCTAssertEqual(missing.seen.map(\.text), ["Google 学生优惠验证通过", "B 站《谷雨》第 6 集剧情拆解"])

        let written = DailyReviewSummary.parse(SnapshotRenderer.sampleReview(narrative: true), day: "2026-11-13")
        XCTAssertTrue(written.narrative?.hasPrefix("这一天从 09:10") == true)

        XCTAssertEqual(DailyReviewSummary.timelineShare("- 09:10–09:20 [开发·6m] 摘要")?.0, "开发")
        XCTAssertEqual(DailyReviewSummary.timelineShare("- 09:10–09:20 [开发·6m] 摘要")?.1, 6)
        XCTAssertEqual(DailyReviewSummary.timelineShare("09:10–09:20 [开发·6m] 摘要")?.0, "开发")
        XCTAssertEqual(DailyReviewSummary.timelineShare("09:10–09:20 [开发·6m] 摘要")?.1, 6)

        XCTAssertEqual(DailyReviewSummary.minutes("1h07m"), 67)
        XCTAssertEqual(DailyReviewSummary.minutes("2h"), 120)
        XCTAssertNil(DailyReviewSummary.minutes("1h07"))
        XCTAssertEqual(DailyReviewSummary.duration(184), "3 小时 4 分")
    }

    /// 跨天存档包含相同天内 id 时，视图层 id 必须全局唯一且「上次来过之后」只落在命中的那一天；
    /// 往日存档中的报错卡被重试后，原报错卡必须被同位置灰色记录替换。
    func testCrossDayArchiveIDsStayUniqueAndRetriedPastFailureIsReplaced() {
        let now = at(11, day: 4)
        let archive: [String: [TimelineEntry]] = [
            "2026-11-02": [
                TimelineEntry(id: "today:job-run:proactive-check", time: at(9, day: 2), title: "主动检查", detail: "已完成"),
                TimelineEntry(id: "done:evolve", time: at(14, day: 2), title: "WAI 又加深了对你的了解"),
            ],
            "2026-11-03": [
                TimelineEntry(id: "today:job-run:proactive-check", time: at(10, day: 3), title: "主动检查",
                              failure: .init(jobID: "proactive-check", raw: "status 503")),
                TimelineEntry(id: "done:evolve", time: at(15, day: 3), title: "WAI 又加深了对你的了解"),
            ],
        ]
        let retry = JobRetry(jobID: "proactive-check", title: "主动检查", failedAt: at(10, day: 3))
        let todayCheck = TimelineEntry(id: "today:job-run:proactive-check", time: at(9, day: 4), title: "主动检查")
        let line = HomeTimeline.build(
            today: [TodayItem(id: "job-run:proactive-check", kind: .job, title: "主动检查", note: "已完成",
                              time: todayCheck.time, mark: .done)],
            done: [DoneItem(id: "evolve", title: "自进化", detail: "固结完成", time: at(10, day: 4), target: .evolve)],
            digest: HomeDigest(),
            lastVisit: at(12, day: 3),
            now: now,
            archive: archive,
            retries: [retry],
            calendar: calendar)

        XCTAssertEqual(line.pastFreshDay, "2026-11-03")
        XCTAssertEqual(line.pastFreshID, "done:evolve")

        let day3Entries = line.past.first { $0.day == "2026-11-03" }?.entries ?? []
        XCTAssertFalse(day3Entries.contains { $0.failure != nil }, "往日报错卡点重试后应从存档输出中剔除")
        XCTAssertTrue(day3Entries.contains { $0.id == retry.entryID && $0.detail == "没跑成，已重试" })

        let items = HomeTimelineView.earlierItems(line, slowLoaded: true)
        let ids = items.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "跨天重名条目在视图层必须产生严格唯一的 ID")
        let visitLabels = items.filter {
            if case .label(_, let text) = $0 { return text == "上次来过之后" }
            return false
        }
        XCTAssertEqual(visitLabels.count, 1, "「上次来过之后」分界只能出现一次")
    }
}
