import Foundation

/// 工单此刻在等谁,工具结果、任务卡、侧边栏共用;原始值就是协议里的字符串。
/// 判定自上而下取第一条命中的,见 `BotCluster.stage(of:turnRunning:hasCard:)`。
enum TicketStage: String {
    case needsAnswer = "needs_you/answer"
    case needsBlocked = "needs_you/blocked"
    case needsFailed = "needs_you/failed"
    case working
    case queued = "working/queued"
    case idle
    case ended

    /// 在等用户处理。
    var needsYou: Bool { self == .needsAnswer || self == .needsBlocked || self == .needsFailed }
    /// 一轮还没结束(在跑,或挂着卡等用户)。
    var isTurnActive: Bool { self == .working || self == .needsAnswer }

    /// 侧边栏与画布上的阶段文案。
    var label: String {
        switch self {
        case .needsAnswer: return "等你回答"
        case .needsBlocked: return "受阻"
        case .needsFailed: return "失败"
        case .working: return "进行中"
        case .queued: return "排队中"
        case .idle: return "等后续"
        case .ended: return "已结束"
        }
    }
}

/// 一轮的结果;原始值就是登记表与协议里的字符串。
enum TurnOutcome: String {
    case completed, error, aborted
}

/// bot 汇报的状态;`ready` 与 `dropped` 结束工单。
enum ReportState: String, Codable {
    case progress, waiting, ready, blocked, failed, dropped

    var endsTicket: Bool { self == .ready || self == .dropped }
}

struct TicketReport: Codable, Equatable {
    var state: ReportState
    var summary: String
    var at: Date
}

/// 工单的结束记录:谁结束的、结果是什么。
struct TicketEnd: Codable, Equatable {
    enum Outcome: String, Codable { case completed, dropped, stopped }
    enum Actor: String, Codable { case bot, main, person }

    var at: Date
    var by: Actor
    var outcome: Outcome
}

struct TicketToolSummary: Codable, Equatable {
    var name: String
    var summary: String
    var isError: Bool
}

/// 一张工单在登记表 `~/.wai/tickets/tickets.json` 里的一项:一件交出去的事,配一个 bot 执行。
/// bot 的进程与会话对象是运行时的(`BotCluster.chats`),这里只存跨重启要留的东西。
struct Ticket: Codable, Equatable {
    var id: String
    var title: String
    var task: String
    var directory: String
    var model: String?
    var effort: String?
    var permission: String
    var thread: String?
    var createdAt: Date
    /// 最近一次被唤醒(新的一轮开始)。
    var lastWokenAt: Date
    var lastTurnStartedAt: Date?
    var lastTurnEndedAt: Date?
    /// `TurnOutcome` 的原始值;按字符串存,认不出的值不影响整张表读入。
    var lastOutcome: String?
    var lastTools: [TicketToolSummary]?
    /// ticket_read 读到的最后一条记录序号。
    var cursor: Int?
    /// 汇报历史,旧的在前;只留最近 `Ticket.reportLimit` 条。
    var reports: [TicketReport] = []
    var ended: TicketEnd?
    /// 最近一次有输入送达 bot;`blocked`、`failed` 的工单据此离开 needs_you。
    var lastInputAt: Date?

    static let reportLimit = 30

    var recoveryPending: Bool?
    var outcome: TurnOutcome? { lastOutcome.flatMap(TurnOutcome.init) }
    var latestReport: TicketReport? { reports.last }
    /// 最近一条不是进展的汇报:工单的结论以它为准。
    var conclusion: TicketReport? { reports.last { $0.state != .progress } }

    init(id: String, title: String, task: String, directory: String, model: String?, effort: String?,
         permission: String, createdAt: Date) {
        self.id = id
        self.title = title
        self.task = task
        self.directory = directory
        self.model = model
        self.effort = effort
        self.permission = permission
        self.createdAt = createdAt
        lastWokenAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        task = try c.decode(String.self, forKey: .task)
        directory = try c.decode(String.self, forKey: .directory)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        permission = try c.decode(String.self, forKey: .permission)
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        lastWokenAt = try c.decodeIfPresent(Date.self, forKey: .lastWokenAt) ?? createdAt
        lastTurnStartedAt = try c.decodeIfPresent(Date.self, forKey: .lastTurnStartedAt)
        lastTurnEndedAt = try c.decodeIfPresent(Date.self, forKey: .lastTurnEndedAt)
        recoveryPending = try c.decodeIfPresent(Bool.self, forKey: .recoveryPending)
        lastOutcome = try c.decodeIfPresent(String.self, forKey: .lastOutcome)
        lastTools = try c.decodeIfPresent([TicketToolSummary].self, forKey: .lastTools)
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor)
        reports = try c.decodeIfPresent([TicketReport].self, forKey: .reports) ?? []
        ended = try c.decodeIfPresent(TicketEnd.self, forKey: .ended)
        lastInputAt = try c.decodeIfPresent(Date.self, forKey: .lastInputAt)
    }
}

/// 私人 bot 集群:工单登记表,加每张工单的 bot(会话对象 `ChatSession`,角色 `.bot`)。
/// bot 不进会话条,只挂在这里;起轮、审批、休眠沿用侧聊那套。
@MainActor
final class BotCluster: ObservableObject {
    /// `WAI_TICKETS_DIR` 给冒烟测试用,不碰用户的登记表。
    static let shared = BotCluster(directory: ProcessInfo.processInfo.environment["WAI_TICKETS_DIR"]
        .map { URL(fileURLWithPath: $0) } ?? defaultDirectory, migratingLegacy: true)

    nonisolated static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wai/tickets")
    }

    /// 任务卡与侧边栏观察它:登记表或运行态有变就加一。
    @Published private(set) var revision = 0
    private(set) var tickets: [String: Ticket] = [:]
    /// 已建出会话对象的 bot;重启后用到时才建。
    private(set) var chats: [String: ChatSession] = [:]
    /// 读入时发现上一轮被应用退出打断的工单:启动后自动接着做,做过一张移走一张。
    private(set) var interrupted: Set<String> = []
    /// 本轮是主会话发起的(否则是用户直接在工单里说的)。
    var turnFromMain: [String: Bool] = [:]
    var turnStartedAt: [String: Date] = [:]
    /// 本轮开始前会话里有几条消息:轮尾据此取本轮的工具调用。
    var turnFirstMessage: [String: Int] = [:]
    /// 用户直接在工单里说的那句话(轮尾给主会话的通知里带上)。
    var turnUserText: [String: String] = [:]
    /// 这一轮是主会话 ticket_end 叫停的:它自己知道,不再投通知。
    var turnEndedByMain: Set<String> = []
    /// 这一轮是岛投给它的通知轮(技能修订;不算唤醒,当没发生)。
    var noticeTurns: Set<String> = []
    /// 本轮里 bot 写下的最后一条非进展汇报;轮尾以它为准,没有就由岛代记。
    var turnReport: [String: TicketReport] = [:]
    /// 问进度:插话已发出、等内核吸走;吸走后下一条完成的回复就是回答。
    var progressSent: Set<String> = []
    var progressArmed: Set<String> = []
    /// 检查提醒:本轮已提醒过「没动静」时的最近条目时间;已提醒过几次「跑满 30 分钟」。
    var stalledNotifiedAt: [String: Date] = [:]
    var longRunningCount: [String: Int] = [:]
    /// bot 已交还过的请求,同一条只交还一次。
    var handedBack: [String: Set<String>] = [:]
    /// 主会话任务卡上收起的行。
    var undocked: Set<String> = []

    static let sleepAfter: TimeInterval = 3600
    static let stalledAfter: TimeInterval = 600
    static let longRunningEvery: TimeInterval = 1800
    /// 被打断超过这么久的一轮不再自动接着做,等有人再发消息。
    static let recoverWithin: TimeInterval = 86_400

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent("tickets.json") }

    init(directory: URL = BotCluster.defaultDirectory, migratingLegacy: Bool = false) {
        self.directory = directory
        load()
        if migratingLegacy, tickets.isEmpty { migrateLegacyRegistry() }
    }

    // MARK: - 登记表

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? Self.decoder.decode([Ticket].self, from: data) else { return }
        tickets = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        settleInterruptedTurns()
    }

    /// 刚读入时没有任何 bot 在跑:开始了却没结束的一轮是被应用退出打断的。
    /// 打断前已汇报做完的就此结束,其余记成中止;一天内被打断的排进恢复名单。只改内存,下一次登记更新时随之落盘。
    private func settleInterruptedTurns() {
        for (id, t) in tickets {
            if t.recoveryPending == true, t.ended == nil { interrupted.insert(id) }
            guard let started = t.lastTurnStartedAt, (t.lastTurnEndedAt ?? .distantPast) < started else { continue }
            var fixed = t
            fixed.lastTurnEndedAt = started
            fixed.lastTools = nil
            if t.ended == nil, let report = t.conclusion, report.at >= started, report.state.endsTicket {
                fixed.lastOutcome = TurnOutcome.completed.rawValue
                fixed.ended = TicketEnd(at: report.at, by: .bot,
                                        outcome: report.state == .ready ? .completed : .dropped)
            } else {
                fixed.lastOutcome = TurnOutcome.aborted.rawValue
                if t.ended == nil, Date().timeIntervalSince(started) < Self.recoverWithin {
                    fixed.recoveryPending = true
                    interrupted.insert(id)
                }
            }
            tickets[id] = fixed
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let list = tickets.values.sorted { $0.createdAt < $1.createdAt }
        guard let data = try? encoder.encode(list) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 旧登记表(每项是一个执行会话)转成工单后删除;已关闭的记为已完成。
    private func migrateLegacyRegistry() {
        struct Legacy: Decodable {
            var handle: String
            var title: String
            var task: String
            var cwd: String
            var model: String?
            var effort: String?
            var permission: String
            var thread: String?
            var createdAt: Date
            var lastWokenAt: Date?
            var lastTurnStartedAt: Date?
            var lastTurnEndedAt: Date?
            var lastOutcome: String?
            var lastConclusion: String?
            var cursor: Int?
            var closed: Bool?
        }
        let legacy = directory.deletingLastPathComponent().appendingPathComponent("workers/workers.json")
        guard let data = try? Data(contentsOf: legacy),
              let list = try? Self.decoder.decode([Legacy].self, from: data) else { return }
        for old in list {
            var t = Ticket(id: old.handle, title: old.title, task: old.task, directory: old.cwd,
                           model: old.model, effort: old.effort, permission: old.permission,
                           createdAt: old.createdAt)
            t.thread = old.thread
            t.lastWokenAt = old.lastWokenAt ?? old.createdAt
            t.lastTurnStartedAt = old.lastTurnStartedAt
            t.lastTurnEndedAt = old.lastTurnEndedAt ?? old.lastTurnStartedAt
            t.lastOutcome = old.lastOutcome
            t.cursor = old.cursor
            let ended = t.lastTurnEndedAt ?? old.createdAt
            if let text = old.lastConclusion, !text.isEmpty {
                let failed = old.lastOutcome == TurnOutcome.error.rawValue
                t.reports = [TicketReport(state: failed ? .failed : .waiting, summary: text, at: ended)]
            }
            if old.closed == true { t.ended = TicketEnd(at: ended, by: .main, outcome: .completed) }
            tickets[t.id] = t
        }
        guard !tickets.isEmpty else { return }
        save()
        // 新表确实落盘了才删旧表。
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try? FileManager.default.removeItem(at: legacy)
    }

    func ticket(_ id: String) -> Ticket? { tickets[id] }
    func chat(_ id: String) -> ChatSession? { chats[id] }

    func update(_ id: String, _ mutate: (inout Ticket) -> Void) {
        guard var t = tickets[id] else { return }
        mutate(&t)
        tickets[id] = t
        save()
        bump()
    }

    func insert(_ ticket: Ticket, chat: ChatSession) {
        tickets[ticket.id] = ticket
        chats[ticket.id] = chat
        save()
        bump()
    }

    func attach(_ chat: ChatSession, to id: String) {
        chats[id] = chat
        bump()
    }

    func detach(_ id: String) {
        chats[id] = nil
        bump()
    }

    func bump() { revision &+= 1 }

    /// 取走一张待恢复的工单;恢复名单只在启动后用一次。
    var recovering: Set<String> = []

    func acknowledgeRecovery(_ id: String) {
        guard interrupted.remove(id) != nil else { return }
        update(id) { $0.recoveryPending = nil }
    }

    func pendingRecoveries() -> [Ticket] {
        return interrupted.compactMap { tickets[$0] }.sorted { $0.createdAt < $1.createdAt }
    }

    /// 全部工单的线程 id:侧聊列表与会话选择器据此把它们排除在外。
    var threadIDs: Set<String> {
        Set(tickets.values.compactMap(\.thread))
    }

    static func newID() -> String {
        "t-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
    }

    /// 没指定目录的工单各有一个自己的空目录。
    func workDirectory(for id: String) -> URL {
        directory.appendingPathComponent("work").appendingPathComponent(id)
    }

    // MARK: - 阶段

    /// 工单在等谁。自上而下取第一条命中的:已结束 > 等你回答 > 受阻或失败 > 进行中 > 排队中 > 等后续。
    nonisolated static func stage(of t: Ticket, turnRunning: Bool, hasCard: Bool) -> TicketStage {
        if t.ended != nil { return .ended }
        if hasCard { return .needsAnswer }
        if let report = t.conclusion, report.state == .blocked || report.state == .failed,
           (t.lastInputAt ?? .distantPast) < report.at {
            return report.state == .blocked ? .needsBlocked : .needsFailed
        }
        if turnRunning { return .working }
        if t.lastTurnStartedAt == nil { return .queued }
        return .idle
    }

    func stage(_ id: String) -> TicketStage {
        guard let t = tickets[id] else { return .ended }
        let chat = chats[id]
        let hasCard = chat?.phase == .awaitingUser
        let running = chat.map { $0.phase == .running || $0.phase == .reconfiguring } ?? false
        return Self.stage(of: t, turnRunning: running || turnStartedAt[id] != nil, hasCard: hasCard)
    }

    func isTurnActive(_ id: String) -> Bool { stage(id).isTurnActive || turnStartedAt[id] != nil }
}
