import Foundation

public enum WaiNotificationCategory: String, Codable, Equatable, Sendable {
    case approval = "WAI_APPROVAL"
    case question = "WAI_QUESTION"
    case restrictedCredential = "WAI_CREDENTIAL"
    case wikiHeld = "WAI_WIKI_HELD"
    case reply = "WAI_REPLY"
    case ticket = "WAI_TICKET"
}

public struct WaiNotificationPreferences: Equatable, Sendable {
    public var isEnabled: Bool
    public var notifyApprovalsAndInputs: Bool
    public var notifyRepliesAndRuns: Bool

    public init(
        isEnabled: Bool = true,
        notifyApprovalsAndInputs: Bool = true,
        notifyRepliesAndRuns: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.notifyApprovalsAndInputs = notifyApprovalsAndInputs
        self.notifyRepliesAndRuns = notifyRepliesAndRuns
    }
}

public struct WaiNotificationDraft: Equatable, Sendable {
    public let identifier: String
    public let category: WaiNotificationCategory
    public let title: String
    public let subtitle: String?
    public let body: String
    public let targetId: String?
    public let entityId: String?
    public let threadIdentifier: String

    public init(
        identifier: String,
        category: WaiNotificationCategory,
        title: String,
        subtitle: String? = nil,
        body: String,
        targetId: String? = nil,
        entityId: String? = nil,
        threadIdentifier: String
    ) {
        self.identifier = identifier
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.targetId = targetId
        self.entityId = entityId
        self.threadIdentifier = threadIdentifier
    }
}

public struct WaiNotificationPlan: Equatable, Sendable {
    public var post: [WaiNotificationDraft]
    public var removeIdentifiers: [String]

    public init(post: [WaiNotificationDraft] = [], removeIdentifiers: [String] = []) {
        self.post = post
        self.removeIdentifiers = removeIdentifiers
    }
}

// 跨端纯逻辑通知规划器：将 Mac 下行事件归约为脱敏本地通知与撤回指令，去重防风暴。
public struct WaiNotificationPlanner: Equatable, Sendable {
    public static let maxNotifiedHistory = 160

    public private(set) var hasSeededBaseline = false
    public private(set) var notifiedIDs: [String]

    private var activeApprovalIDs: Set<UUID> = []
    private var activeQuestionIDs: Set<UUID> = []
    private var activeWikiHeldIDs: Set<String> = []
    private var activeTicketIDs: Set<String> = []
    private var runningRunKeys: Set<String> = []
    private var lastNotifiedAssistantKeyByTarget: [String: String] = [:]

    public init(persistedNotifiedIDs: [String] = []) {
        self.notifiedIDs = Array(persistedNotifiedIDs.suffix(Self.maxNotifiedHistory))
    }

    public static func approvalIdentifier(_ id: UUID) -> String { "wai.approval.\(id.uuidString)" }
    public static func questionIdentifier(_ id: UUID) -> String { "wai.question.\(id.uuidString)" }
    public static func wikiHeldIdentifier(_ id: String) -> String { "wai.wikiHeld.\(id)" }
    public static func ticketIdentifier(_ ticketId: String) -> String { "wai.ticket.\(ticketId)" }

    public mutating func reset() {
        hasSeededBaseline = false
        notifiedIDs.removeAll()
        activeApprovalIDs.removeAll()
        activeQuestionIDs.removeAll()
        activeWikiHeldIDs.removeAll()
        activeTicketIDs.removeAll()
        runningRunKeys.removeAll()
        lastNotifiedAssistantKeyByTarget.removeAll()
    }

    public mutating func plan(
        event: IslandEvent,
        inbox: BridgeInboxState,
        transcripts: BridgeTranscriptReducer,
        preferences: WaiNotificationPreferences,
        isBackgroundWake: Bool,
        nowMs: Int64
    ) -> WaiNotificationPlan {
        var result = WaiNotificationPlan()

        switch event {
        case .snapshot:
            let shouldPostUnseen = hasSeededBaseline || isBackgroundWake
            reconcileSnapshot(
                inbox: inbox,
                preferences: preferences,
                postUnseen: shouldPostUnseen,
                into: &result
            )
            hasSeededBaseline = true

        case .approvalRequested(let dto):
            guard inbox.approvals.contains(where: { $0.id == dto.id }) else { break }
            activeApprovalIDs.insert(dto.id)
            let id = Self.approvalIdentifier(dto.id)
            if preferences.isEnabled, preferences.notifyApprovalsAndInputs, recordIfNew(id) {
                result.post.append(makeApprovalDraft(dto))
            }

        case .approvalSettled(let id, _, _):
            activeApprovalIDs.remove(id)
            result.removeIdentifiers.append(Self.approvalIdentifier(id))

        case .userInputRequested(let dto):
            guard inbox.visibleQuestions.contains(where: { $0.id == dto.id }) else { break }
            activeQuestionIDs.insert(dto.id)
            let id = Self.questionIdentifier(dto.id)
            if preferences.isEnabled, preferences.notifyApprovalsAndInputs, recordIfNew(id) {
                result.post.append(makeQuestionDraft(dto))
            }

        case .userInputSettled(let id):
            activeQuestionIDs.remove(id)
            result.removeIdentifiers.append(Self.questionIdentifier(id))

        case .wikiHeldUpdated(let items):
            let currentIDs = Set(items.map(\.id))
            for removed in activeWikiHeldIDs.subtracting(currentIDs) {
                result.removeIdentifiers.append(Self.wikiHeldIdentifier(removed))
            }
            if hasSeededBaseline, preferences.isEnabled, preferences.notifyApprovalsAndInputs {
                for item in items where !activeWikiHeldIDs.contains(item.id) {
                    let id = Self.wikiHeldIdentifier(item.id)
                    if recordIfNew(id) {
                        result.post.append(makeWikiHeldDraft(item))
                    }
                }
            }
            activeWikiHeldIDs = currentIDs

        case .liveRunsUpdated(let runs):
            if hasSeededBaseline, preferences.isEnabled, preferences.notifyRepliesAndRuns {
                for run in runs where runningRunKeys.contains(run.key) && (run.outcome == "done" || run.outcome == "failed") {
                    let id = "wai.run.\(run.key).\(run.startedAtMs).\(run.outcome)"
                    if recordIfNew(id) {
                        result.post.append(makeLiveRunDraft(run, identifier: id))
                    }
                }
            }
            runningRunKeys = Set(runs.filter { $0.outcome == "running" }.map(\.key))

        case .turnEnded(let targetId, let error):
            guard hasSeededBaseline, preferences.isEnabled, preferences.notifyRepliesAndRuns else { break }
            if let draft = makeTurnEndedDraft(
                targetId: targetId,
                error: error,
                inbox: inbox,
                transcripts: transcripts,
                nowMs: nowMs
            ) {
                result.post.append(draft)
            }

        default:
            break
        }

        return result
    }

    // MARK: - 快照对账与撤回

    private mutating func reconcileSnapshot(
        inbox: BridgeInboxState,
        preferences: WaiNotificationPreferences,
        postUnseen: Bool,
        into plan: inout WaiNotificationPlan
    ) {
        let currentApprovals = Set(inbox.approvals.map(\.id))
        for gone in activeApprovalIDs.subtracting(currentApprovals) {
            plan.removeIdentifiers.append(Self.approvalIdentifier(gone))
        }
        activeApprovalIDs = currentApprovals

        let currentQuestions = Set(inbox.visibleQuestions.map(\.id))
        for gone in activeQuestionIDs.subtracting(currentQuestions) {
            plan.removeIdentifiers.append(Self.questionIdentifier(gone))
        }
        activeQuestionIDs = currentQuestions

        let currentWiki = Set(inbox.wikiHeld.map(\.id))
        for gone in activeWikiHeldIDs.subtracting(currentWiki) {
            plan.removeIdentifiers.append(Self.wikiHeldIdentifier(gone))
        }
        activeWikiHeldIDs = currentWiki

        let currentTickets = Set(inbox.stuckTickets.map(\.ticketId))
        for gone in activeTicketIDs.subtracting(currentTickets) {
            plan.removeIdentifiers.append(Self.ticketIdentifier(gone))
        }
        activeTicketIDs = currentTickets

        runningRunKeys = Set(inbox.liveRuns.filter { $0.outcome == "running" }.map(\.key))

        if !postUnseen {
            // 前台首次基线仅登记现有条目，避免打开 App 时对积压卡片重复弹窗。
            for item in inbox.approvals { _ = recordIfNew(Self.approvalIdentifier(item.id)) }
            for item in inbox.visibleQuestions { _ = recordIfNew(Self.questionIdentifier(item.id)) }
            for item in inbox.wikiHeld { _ = recordIfNew(Self.wikiHeldIdentifier(item.id)) }
            for item in inbox.stuckTickets { _ = recordIfNew(Self.ticketIdentifier(item.ticketId)) }
            return
        }

        guard preferences.isEnabled, preferences.notifyApprovalsAndInputs else { return }

        for item in inbox.approvals {
            if recordIfNew(Self.approvalIdentifier(item.id)) {
                plan.post.append(makeApprovalDraft(item))
            }
        }
        for item in inbox.visibleQuestions {
            if recordIfNew(Self.questionIdentifier(item.id)) {
                plan.post.append(makeQuestionDraft(item))
            }
        }
        for item in inbox.wikiHeld {
            if recordIfNew(Self.wikiHeldIdentifier(item.id)) {
                plan.post.append(makeWikiHeldDraft(item))
            }
        }
        for item in inbox.stuckTickets {
            if recordIfNew(Self.ticketIdentifier(item.ticketId)) {
                plan.post.append(makeTicketDraft(item))
            }
        }
    }

    // MARK: - 脱敏通知草稿构建

    private func makeApprovalDraft(_ dto: BridgeApprovalDTO) -> WaiNotificationDraft {
        let source = Self.truncateSingleLine(dto.sourceName, fallback: "WAI", maxLength: 18)
        let body: String
        if let email = dto.emailPreview {
            let subject = Self.truncateSingleLine(email.subject, fallback: "未命名邮件", maxLength: 52)
            body = "邮件发送审批：\(subject)"
        } else if let subject = dto.subject, let clean = Self.safeSummary(subject, maxLength: 72) {
            body = clean
        } else if let reason = dto.reason, let clean = Self.safeSummary(reason, maxLength: 72) {
            body = clean
        } else {
            body = dto.kind == "command" ? "等待命令执行审批" : "等待操作权限审批"
        }

        return WaiNotificationDraft(
            identifier: Self.approvalIdentifier(dto.id),
            category: .approval,
            title: "\(source) · 等待审批",
            body: body,
            targetId: dto.targetId,
            entityId: dto.id.uuidString,
            threadIdentifier: "wai.needsyou"
        )
    }

    private func makeQuestionDraft(_ dto: BridgeUserInputDTO) -> WaiNotificationDraft {
        let source = Self.truncateSingleLine(dto.sourceName, fallback: "WAI", maxLength: 18)
        if dto.restrictedOnMobile {
            return WaiNotificationDraft(
                identifier: Self.questionIdentifier(dto.id),
                category: .restrictedCredential,
                title: "\(source) · 需回 Mac 输入凭证",
                body: "涉及敏感凭证，请回到 Mac 端安全填写",
                targetId: dto.targetId,
                entityId: dto.id.uuidString,
                threadIdentifier: "wai.needsyou"
            )
        }

        let promptRaw = dto.questions.first.map { q in
            q.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? q.header : q.question
        } ?? ""
        let body = Self.safeSummary(promptRaw, maxLength: 76) ?? "WAI 正在等待你的回复"

        return WaiNotificationDraft(
            identifier: Self.questionIdentifier(dto.id),
            category: .question,
            title: "\(source) · 等待回复",
            body: body,
            targetId: dto.targetId,
            entityId: dto.id.uuidString,
            threadIdentifier: "wai.needsyou"
        )
    }

    private func makeWikiHeldDraft(_ item: BridgeWikiHeldDTO) -> WaiNotificationDraft {
        let agent = item.agent.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleText = Self.truncateSingleLine(item.title, fallback: "有新的知识库投稿等待确认", maxLength: 72)
        return WaiNotificationDraft(
            identifier: Self.wikiHeldIdentifier(item.id),
            category: .wikiHeld,
            title: "知识库投稿待收录",
            subtitle: agent.isEmpty ? nil : Self.truncateSingleLine(agent, fallback: "WAI", maxLength: 18),
            body: titleText,
            targetId: nil,
            entityId: item.id,
            threadIdentifier: "wai.needsyou"
        )
    }

    private func makeTicketDraft(_ ticket: BridgeNeedsYouTicketDTO) -> WaiNotificationDraft {
        let title = Self.truncateSingleLine(ticket.title, fallback: "工单", maxLength: 20)
        let body = Self.safeSummary(ticket.summary, maxLength: 76) ?? "工单需要你的介入"
        return WaiNotificationDraft(
            identifier: Self.ticketIdentifier(ticket.ticketId),
            category: .ticket,
            title: "\(title) · 需要处理",
            body: body,
            targetId: ticket.targetId,
            entityId: ticket.ticketId,
            threadIdentifier: "wai.needsyou"
        )
    }

    private func makeLiveRunDraft(_ run: BridgeLiveRunDTO, identifier: String) -> WaiNotificationDraft {
        let title = Self.truncateSingleLine(run.title, fallback: "定时任务", maxLength: 20)
        let failed = run.outcome == "failed"
        let rawLine = run.lockLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? run.line : run.lockLine
        let body = Self.safeSummary(rawLine, maxLength: 80) ?? (failed ? "定时任务执行失败" : "定时任务已完成")
        return WaiNotificationDraft(
            identifier: identifier,
            category: .reply,
            title: failed ? "\(title) · 任务失败" : "\(title) · 已完成",
            body: body,
            targetId: run.targetId,
            entityId: run.key,
            threadIdentifier: "wai.chat.\(run.targetId)"
        )
    }

    private mutating func makeTurnEndedDraft(
        targetId: String,
        error: String?,
        inbox: BridgeInboxState,
        transcripts: BridgeTranscriptReducer,
        nowMs: Int64
    ) -> WaiNotificationDraft? {
        let session = inbox.sessions.first(where: { $0.targetId == targetId })
        let title = Self.truncateSingleLine(session?.title ?? "WAI 主会话", fallback: "WAI 主会话", maxLength: 20)

        if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let id = "wai.reply.\(targetId).err.\(nowMs)"
            guard recordIfNew(id) else { return nil }
            let body = Self.safeSummary(error, maxLength: 84) ?? "本轮任务执行遇到异常，点此查看"
            return WaiNotificationDraft(
                identifier: id,
                category: .reply,
                title: "\(title) · 执行异常",
                body: body,
                targetId: targetId,
                entityId: nil,
                threadIdentifier: "wai.chat.\(targetId)"
            )
        }

        guard let lastReply = transcripts.transcript(for: targetId).messages.last(where: { $0.role == "assistant" }) else {
            return nil
        }
        let cleaned = Self.stripMarkdownToExcerpt(lastReply.text, maxLength: 96)
        guard !cleaned.isEmpty else { return nil }

        let dedupKey = "\(lastReply.createdAtMs):\(cleaned.prefix(40))"
        guard lastNotifiedAssistantKeyByTarget[targetId] != dedupKey else { return nil }
        lastNotifiedAssistantKeyByTarget[targetId] = dedupKey

        let id = "wai.reply.\(targetId).\(lastReply.createdAtMs)"
        guard recordIfNew(id) else { return nil }

        return WaiNotificationDraft(
            identifier: id,
            category: .reply,
            title: title,
            body: cleaned,
            targetId: targetId,
            entityId: nil,
            threadIdentifier: "wai.chat.\(targetId)"
        )
    }

    // MARK: - 去重与文本脱敏工具

    private mutating func recordIfNew(_ identifier: String) -> Bool {
        if notifiedIDs.contains(identifier) { return false }
        notifiedIDs.append(identifier)
        if notifiedIDs.count > Self.maxNotifiedHistory {
            notifiedIDs.removeFirst(notifiedIDs.count - Self.maxNotifiedHistory)
        }
        return true
    }

    // 过滤路径、命令行参数与疑似密钥片段，防止锁屏与手表横幅外泄敏感上下文。
    public static func safeSummary(_ raw: String, maxLength: Int) -> String? {
        let collapsed = collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.contains("/") || collapsed.contains("~") || collapsed.contains(" --")
            || collapsed.contains("sudo ") || collapsed.localizedCaseInsensitiveContains("token=")
            || collapsed.localizedCaseInsensitiveContains("password")
            || collapsed.localizedCaseInsensitiveContains("api_key") {
            return nil
        }
        return truncateSingleLine(collapsed, fallback: "", maxLength: maxLength)
    }

    public static func stripMarkdownToExcerpt(_ markdown: String, maxLength: Int) -> String {
        var text = markdown
        // 折叠围栏代码块，避免通知正文被代码噪音占满。
        text = text.replacingOccurrences(of: #"```[\s\S]*?```"#, with: "[代码片段]", options: .regularExpression)
        text = text.replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s{0,3}#{1,6}\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s*[-*+]\s+"#, with: "· ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[`*_~]"#, with: "", options: .regularExpression)
        let singleLine = collapseWhitespace(text)
        guard !singleLine.isEmpty else { return "" }
        return truncateSingleLine(singleLine, fallback: "", maxLength: maxLength)
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncateSingleLine(_ raw: String, fallback: String, maxLength: Int) -> String {
        let single = collapseWhitespace(raw)
        guard !single.isEmpty else { return fallback }
        guard single.count > maxLength else { return single }
        return String(single.prefix(max(1, maxLength - 1))) + "…"
    }
}
