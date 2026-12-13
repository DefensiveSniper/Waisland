import Foundation

/// 首页「等你处理」的一行:WAI 各会话的审批与提问、受阻或失败的工单、知识库待收录的投稿、在外部智能体里等你确认的会话。
struct NeedsYouItem: Identifiable {
    enum Kind: Equatable {
        case approval, question, ticket, held, external
    }

    let id: String
    let kind: Kind
    /// 「整理冒烟脚本」「主会话」、投稿方或智能体名
    let source: String
    let text: String
    /// 等宽显示的那一段(命令、工具)
    var code: String?
    var approval: ApprovalRequest?
    var question: UserInputRequest?
    /// 受阻或失败的工单 id
    var ticket: String?
    var held: WikiBridge.HeldItem?
    var external: LiveAgentRegistry.Session?
    /// 审批与提问挂在哪条会话上:「去回答」跳过去
    var target: NeedsYou.Target?
}

extension NeedsYouItem: Equatable {
    static func == (a: NeedsYouItem, b: NeedsYouItem) -> Bool {
        a.id == b.id && a.kind == b.kind && a.source == b.source && a.text == b.text && a.code == b.code
            && a.ticket == b.ticket && a.held == b.held && a.external == b.external && a.target == b.target
    }
}

enum NeedsYou {
    /// 卡挂着的会话:工单进它自己的会话,其余是侧边栏里的一条会话
    enum Target: Equatable {
        case ticket(String)
        case chat(UUID)
    }

    /// 一条会话此刻挂着的卡,`source` 是卡的来源名。
    struct ChatCards {
        var source: String
        var approval: ApprovalRequest?
        var question: UserInputRequest?
        var target: Target? = nil
    }

    /// 工单与定时任务在前:转来的卡同时挂在它们与用户正看着的会话上,先遇到它们才能标对来源。
    @MainActor
    static func chatCards(center: SessionCenter) -> [ChatCards] {
        let cluster = center.botCluster
        let tickets = cluster.tickets.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .compactMap { t -> ChatCards? in
                guard let chat = cluster.chat(t.id) else { return nil }
                return ChatCards(source: t.title, approval: chat.pendingApproval, question: chat.pendingUserInput,
                                 target: .ticket(t.id))
            }
        // 定时任务的会话不在侧边栏:跳去转挂着同一张卡的那条会话
        let jobs = center.jobRuns.values.sorted { ($0.customTitle ?? "") < ($1.customTitle ?? "") }.map { chat in
            let card = chat.pendingUserInput?.id
            let host = card.flatMap { id in center.chatSessions.first { $0.pendingUserInput?.id == id } }
            return ChatCards(source: chat.customTitle ?? "定时任务", approval: chat.pendingApproval,
                             question: chat.pendingUserInput, target: host.map { .chat($0.id) })
        }
        let sessions = center.chatSessions.map { chat in
            ChatCards(source: chat.role == .main ? "主会话" : chat.displayTitle,
                      approval: chat.pendingApproval, question: chat.pendingUserInput, target: .chat(chat.id))
        }
        return tickets + jobs + sessions
    }

    /// 受阻或失败、在等你介入的工单,旧的在前。
    @MainActor
    static func stuckTickets(center: SessionCenter) -> [Ticket] {
        let cluster = center.botCluster
        return cluster.tickets.values
            .filter { [.needsBlocked, .needsFailed].contains(cluster.stage($0.id)) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    static func collect(chats: [ChatCards], stuck: [Ticket] = [], held: [WikiBridge.HeldItem], deferred: Set<String>,
                        waiting: [LiveAgentRegistry.Session]) -> [NeedsYouItem] {
        var items: [NeedsYouItem] = []
        var seen = Set<UUID>()
        for chat in chats {
            if let card = chat.approval, seen.insert(card.id).inserted {
                items.append(approvalItem(card, source: chat.source))
            }
            if let card = chat.question, seen.insert(card.id).inserted {
                let ask = card.questions.first.map { $0.question.isEmpty ? $0.header : $0.question } ?? ""
                items.append(NeedsYouItem(id: "question:\(card.id)", kind: .question, source: chat.source,
                                          text: "「\(chat.source)」问你：\(firstLine(ask))", question: card,
                                          target: chat.target))
            }
        }
        for t in stuck {
            let failed = t.conclusion?.state == .failed
            let summary = t.conclusion.map { firstLine($0.summary) } ?? ""
            items.append(NeedsYouItem(id: "ticket:\(t.id)", kind: .ticket, source: t.title,
                                      text: "工单「\(t.title)」\(failed ? "没做成" : "受阻")：\(summary)", ticket: t.id))
        }
        for session in waiting where session.state == .waiting {
            let agent = DispatchGraph.agentName(session.source)
            let place = DispatchGraph.placeLabel(session.entry)
            items.append(NeedsYouItem(id: "external:\(session.source.rawValue):\(session.sessionId)", kind: .external,
                                      source: agent, text: "\(agent) 在 \(place) 里等你确认",
                                      code: session.waitingFor.map(firstLine), external: session))
        }
        for item in held where !deferred.contains(item.id) {
            let who = item.agent.map(WikiEventText.who) ?? "投稿"
            let changed = (item.later ?? []).isEmpty ? "" : "，这页后来已被别的投稿改过"
            items.append(NeedsYouItem(id: "held:\(item.id)", kind: .held, source: who,
                                      text: "投稿「\(pageName(item.target))」等你决定要不要收录\(changed)", held: item))
        }
        return items
    }

    private static func approvalItem(_ card: ApprovalRequest, source: String) -> NeedsYouItem {
        let verb: String
        var code: String? = firstLine(card.command)
        switch card.kind {
        case .command: verb = "想执行"
        case .fileChange: verb = "想改文件"
        case .permissions: verb = "想要额外权限"
        case .mcp:
            verb = "想调用 " + (card.subject ?? "工具")
            code = nil
        }
        return NeedsYouItem(id: "approval:\(card.id)", kind: .approval, source: source,
                            text: "「\(source)」\(verb)", code: code, approval: card)
    }

    /// 页面路径 → 页名:去目录与 `.md`。
    static func pageName(_ target: String?) -> String {
        guard let target, !target.isEmpty else { return "未命名" }
        let name = (target as NSString).lastPathComponent
        return name.hasSuffix(".md") ? String(name.dropLast(3)) : name
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 120 ? String(trimmed.prefix(120)) + "…" : trimmed
    }
}
