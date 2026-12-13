import Foundation

/// 「正在进行」画布的一个节点:WAI 一侧(主会话、定时任务、工单、工单的内核子智能体)或其它智能体的会话。
struct DispatchNode: Identifiable, Equatable {
    enum ID: Hashable {
        case main
        case job(String)
        case ticket(String)
        case subagent(ticket: String, thread: String)
        case external(HookSource, String)
    }

    enum Kind: Equatable {
        case main, job, ticket, subagent, external
    }

    enum Status: Equatable {
        case running, waiting, idle, scheduled
    }

    let id: ID
    var kind: Kind
    var status: Status
    var title: String
    /// 外部会话的智能体与所在位置(「终端」「Codex App」…)
    var agent: HookSource?
    var place: String?
    var step: String?
    var stepCount = 0
    var startedAt: Date?
    /// 定时任务到点的时刻
    var dueAt: Date?
    var waitingFor: String?
    var cwd: String?
    /// 主会话名下画出的工单数
    var dispatched = 0

    var isWAI: Bool { kind != .external }
    var isActive: Bool { status == .running || status == .waiting }
}

/// 画布上框起工单与外部会话的那一块(主会话与下一个定时任务在框外)。
struct DispatchGroup: Identifiable, Equatable {
    enum ID: Hashable {
        case all
    }

    let id: ID
    /// 每行一张工单,后面跟它的 bot 派出的子智能体
    var rows: [[DispatchNode]]
    var externals: [DispatchNode]

    /// 框角的字:按框里实际有什么写(只看 WAI 或只看其他智能体时跟着变)
    var title: String {
        switch (rows.isEmpty, externals.isEmpty) {
        case (false, false): return "工单与其它智能体"
        case (false, true): return "工单"
        default: return "其它智能体"
        }
    }

    var nodes: [DispatchNode] { rows.flatMap { $0 } + externals }
    var isEmpty: Bool { rows.isEmpty && externals.isEmpty }
}

/// WAI 的派活关系;其它智能体没有连线。
struct DispatchEdge: Hashable {
    enum Style: Hashable {
        case flowing, waiting, resting, schedule
    }

    let from: DispatchNode.ID
    let to: DispatchNode.ID
    let style: Style
}

struct DispatchGraph: Equatable {
    enum Scope: Equatable {
        case all, wai, others
    }

    /// WAI 枢纽列:下一个到点的定时任务在上,主会话在下
    var hub: [DispatchNode] = []
    var groups: [DispatchGroup] = []
    var edges: [DispatchEdge] = []

    var nodes: [DispatchNode] { hub + groups.flatMap(\.nodes) }

    func node(_ id: DispatchNode.ID) -> DispatchNode? {
        nodes.first { $0.id == id }
    }

    func group(of id: DispatchNode.ID) -> DispatchGroup.ID? {
        groups.first { $0.nodes.contains { $0.id == id } }?.id
    }

    var waiActiveCount: Int { nodes.filter { $0.kind == .ticket && $0.isActive }.count }
    var externalActiveCount: Int { nodes.filter { $0.kind == .external && $0.isActive }.count }
    var externalCount: Int { nodes.filter { $0.kind == .external }.count }

    /// 放大态的显示范围:只看 WAI 或只看其它智能体,空框随之去掉。
    func filtered(_ scope: Scope) -> DispatchGraph {
        switch scope {
        case .all:
            return self
        case .wai:
            var copy = self
            copy.groups = groups.map { var g = $0; g.externals = []; return g }.filter { !$0.isEmpty }
            return copy
        case .others:
            let groups = self.groups.map { var g = $0; g.rows = []; return g }.filter { !$0.isEmpty }
            return DispatchGraph(hub: [], groups: groups, edges: [])
        }
    }
}

// MARK: - 构建

extension DispatchGraph {
    /// 建图所需的全部快照;不持有会话对象,测试直接构造。
    struct Sources {
        struct TicketSource {
            var ticket: Ticket
            var stage: TicketStage
            var steps: [AgentStep] = []
            var turnStartedAt: Date?
            var waitingFor: String?
            var subagents: [SubagentRecord] = []
        }

        var main: SessionDotState = .idle
        var tickets: [TicketSource] = []
        var nextJob: (job: ScheduledJob, due: Date)?
        var live: [LiveAgentRegistry.Session] = []
    }

    /// 等后续的工单只画最近被唤醒的几张,在跑与等你处理的全画。
    static let restingTicketLimit = 6

    static func build(_ s: Sources) -> DispatchGraph {
        var rows: [[DispatchNode]] = []
        var edges: [DispatchEdge] = []

        let tickets = visibleTickets(s.tickets)
        for source in tickets {
            let t = source.ticket
            let node = ticketNode(source)
            var row = [node]
            edges.append(DispatchEdge(from: .main, to: node.id, style: edgeStyle(node.status)))
            for sub in source.subagents.filter(\.state.isActive).sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
                let subNode = DispatchNode(id: .subagent(ticket: t.id, thread: sub.id), kind: .subagent,
                                           status: sub.state == .waiting ? .waiting : .running,
                                           title: sub.name, step: sub.current.map(SubagentRecord.stripEllipsis),
                                           stepCount: sub.externalStepCount ?? sub.steps.count,
                                           startedAt: sub.startedAt, cwd: t.directory)
                row.append(subNode)
                edges.append(DispatchEdge(from: node.id, to: subNode.id, style: edgeStyle(subNode.status)))
            }
            rows.append(row)
        }
        let externals = externalNodes(s)

        var hub: [DispatchNode] = []
        if let next = s.nextJob {
            hub.append(DispatchNode(id: .job(next.job.id), kind: .job, status: .scheduled,
                                    title: next.job.title, dueAt: next.due))
            edges.insert(DispatchEdge(from: .job(next.job.id), to: .main, style: .schedule), at: 0)
        }
        var main = DispatchNode(id: .main, kind: .main, status: mainStatus(s.main), title: "主会话")
        main.dispatched = tickets.count
        hub.append(main)

        let group = DispatchGroup(id: .all, rows: rows, externals: externals)
        return DispatchGraph(hub: hub, groups: group.isEmpty ? [] : [group], edges: edges)
    }

    private static func visibleTickets(_ sources: [Sources.TicketSource]) -> [Sources.TicketSource] {
        let open = sources.filter { $0.stage != .ended }
        let pressing: (Sources.TicketSource) -> Bool = { $0.stage.isTurnActive || $0.stage.needsYou }
        let resting = open.filter { !pressing($0) }
            .sorted { $0.ticket.lastWokenAt > $1.ticket.lastWokenAt }
            .prefix(restingTicketLimit)
        return (open.filter(pressing) + resting).sorted {
            ($0.ticket.createdAt, $0.ticket.id) < ($1.ticket.createdAt, $1.ticket.id)
        }
    }

    private static func ticketNode(_ w: Sources.TicketSource) -> DispatchNode {
        let status: DispatchNode.Status
        var waitingFor: String?
        switch w.stage {
        case .working, .queued: status = .running
        case .needsAnswer:
            status = .waiting
            waitingFor = w.waitingFor
        case .needsBlocked, .needsFailed:
            status = .waiting
            waitingFor = w.ticket.conclusion.map { NeedsYou.firstLine($0.summary) }
        case .idle, .ended: status = .idle
        }
        let last = w.steps.last.map { $0.isThinking ? "思考" : SubagentRecord.stripEllipsis($0.title) }
        let active = w.stage.isTurnActive
        return DispatchNode(id: .ticket(w.ticket.id), kind: .ticket, status: status,
                            title: w.ticket.title, step: active ? (last ?? "思考") : nil,
                            stepCount: active ? max(w.steps.count, 1) : 0,
                            startedAt: active ? w.turnStartedAt : nil,
                            waitingFor: waitingFor, cwd: w.ticket.directory)
    }

    private static func externalNodes(_ s: Sources) -> [DispatchNode] {
        var nodes: [DispatchNode] = []
        for session in s.live where session.state != .ended {
            let status: DispatchNode.Status
            switch session.state {
            case .running: status = .running
            case .waiting: status = .waiting
            default: status = .idle
            }
            nodes.append(DispatchNode(id: .external(session.source, session.sessionId), kind: .external,
                                      status: status, title: externalTitle(session),
                                      agent: session.source, place: placeLabel(session.entry),
                                      step: session.lastStep, startedAt: session.startedAt,
                                      waitingFor: session.waitingFor, cwd: session.cwd))
        }
        return nodes.sorted { a, b in
            switch (a.startedAt, b.startedAt) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return String(describing: a.id) < String(describing: b.id)
            }
        }
    }

    static func edgeStyle(_ status: DispatchNode.Status) -> DispatchEdge.Style {
        switch status {
        case .running: return .flowing
        case .waiting: return .waiting
        case .idle, .scheduled: return .resting
        }
    }

    private static func mainStatus(_ dot: SessionDotState) -> DispatchNode.Status {
        switch dot {
        case .running: return .running
        case .waiting: return .waiting
        default: return .idle
        }
    }

    static func externalTitle(_ s: LiveAgentRegistry.Session) -> String {
        if let title = s.title, !title.isEmpty { return title }
        if let cwd = s.cwd, !cwd.isEmpty {
            let name = (cwd as NSString).lastPathComponent
            if !name.isEmpty, name != "/" { return name }
        }
        return agentName(s.source) + " 会话"
    }

    static func agentName(_ source: HookSource) -> String {
        switch source {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .deepseek: return "DeepSeek"
        }
    }

    static func placeLabel(_ entry: LiveAgentRegistry.Entry) -> String {
        switch entry {
        case .claudeDesktop: return "Claude 桌面"
        case .cli: return "终端"
        case .ide: return "IDE"
        case .codexApp: return "Codex App"
        case .deepseekHarness: return "DeepSeek Harness"
        case .other: return "其它位置"
        }
    }
}
