import Foundation

/// 首页某一刻的全部内容:在跑的智能体那张图、等你处理的事、今天的时间线。
struct HomeSnapshot {
    var graph: DispatchGraph
    var needsYou: [NeedsYouItem]
    var timeline: HomeTimeline
    var nextUpdate: Date
    var agenda: AgendaSnapshot

    /// 此刻在跑或在等你的节点,时间线的「现在」画的就是它们;主会话只在自己回答时算,替工单挂着卡不算
    var active: [DispatchNode] {
        graph.nodes.filter { $0.isActive && $0.kind != .job && !($0.kind == .main && $0.status == .waiting) }
    }

    /// 顶栏那句话:几件事等你、几项在跑、下一项是什么。
    var summary: String {
        var parts: [String] = []
        if !needsYou.isEmpty { parts.append("\(needsYou.count) 件事等你") }
        let running = graph.nodes.filter { ($0.kind == .ticket || $0.kind == .external) && $0.status == .running }
        if !running.isEmpty { parts.append("\(running.count) 项在跑") }
        if let next = timeline.upcoming.first(where: { $0.tone == .next }), let time = next.time {
            parts.append("下一项是 \(HomeClock.time(time)) 的\(next.title)")
        }
        return parts.isEmpty ? "现在没有要你管的事" : parts.joined(separator: "，")
    }
}

/// 把会话中心、桌面服务与首页数据拼成 `HomeSnapshot`;只持引用,取值发生在调用那一刻。
@MainActor
struct HomeFeed {
    let center: SessionCenter
    let services: DesktopServices
    let board: HomeBoardModel

    func nextJob(now: Date) -> (job: ScheduledJob, due: Date)? {
        TodayAgenda.nextJob(board.jobs, level: board.proactivity, now: now, quiet: JobScheduler.quietHours)
    }

    func graph(now: Date) -> DispatchGraph {
        var sources = DispatchGraph.Sources()
        sources.main = center.mainChat.dotState
        sources.tickets = center.dispatchTicketSources()
        sources.nextJob = nextJob(now: now)
        sources.live = services.liveAgents.ordered
        return DispatchGraph.build(sources)
    }

    func needsYou() -> [NeedsYouItem] {
        NeedsYou.collect(chats: NeedsYou.chatCards(center: center), stuck: NeedsYou.stuckTickets(center: center),
                         held: services.wikiHeld.items,
                         deferred: services.wikiHeld.deferred, waiting: services.liveAgents.waiting)
    }

    func snapshot(now: Date) -> HomeSnapshot {
        let next = nextJob(now: now)
        let evolveNext = TodayAgenda.evolveNext(lastRun: board.evolve?.at, automation: board.evolveAutomation, now: now)
        let today = TodayAgenda.build(jobs: board.jobs, nextJob: next, agenda: board.agenda.entries,
                                      evolveNext: evolveNext, now: now, running: center.runningJobIDs)
        let unread = center.chatSessions.filter { $0.role == .side && $0.unread }.map { chat in
            JustDone.ChatEntry(id: chat.id, title: chat.displayTitle,
                               preview: chat.messages.last { $0.role == .assistant && !$0.text.isEmpty }?.text,
                               at: chat.lastActivityAt)
        }
        let done = JustDone.build(tickets: Array(center.botCluster.tickets.values), unread: unread,
                                  evolve: board.evolve, learned: board.digest.learnedToday, now: now, limit: .max)
        let archive = HomeTimelineArchive.shared
        let timeline = HomeTimeline.build(today: today, done: done, digest: board.digest,
                                          lastVisit: board.lastVisit, now: now,
                                          archive: archive.pastDays(now: now), retries: board.retries,
                                          runs: RunTracker.shared.outcomes)
        archive.record(timeline.happened, now: now)
        return HomeSnapshot(graph: graph(now: now), needsYou: needsYou(), timeline: timeline,
                            nextUpdate: Self.nextUpdate(today: today, evolve: board.evolve, now: now),
                            agenda: board.agenda)
    }

    /// 只在安排起止、固结记录到期和本地日期切换时唤醒整条时间线。
    static func nextUpdate(today: [TodayItem], evolve: EvolveRun?, now: Date, calendar: Calendar = .current) -> Date {
        let tomorrow = calendar.dateInterval(of: .day, for: now)!.end
        let expiry = evolve?.at.addingTimeInterval(86_400)
        let boundaries = today.flatMap { [$0.time, $0.end] } + [expiry]
        return boundaries.compactMap { $0 }.filter { $0 > now }.reduce(tomorrow, min)
    }
}
