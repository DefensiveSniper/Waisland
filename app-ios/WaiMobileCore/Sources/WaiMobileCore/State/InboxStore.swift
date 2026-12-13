import Foundation

/// 终态墓碑记录：防止 WatchConnectivity 乱序队列或陈旧快照让已消解的审批/问答卡复活。
public struct BridgeTerminalTombstone: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case approval
        case userInput
    }

    public let id: String
    public let kind: Kind
    public let settledAtMs: Int64
    public let settledBy: String?

    public init(id: String, kind: Kind, settledAtMs: Int64, settledBy: String? = nil) {
        self.id = id
        self.kind = kind
        self.settledAtMs = settledAtMs
        self.settledBy = settledBy
    }
}

public enum BridgeNeedsYouEntry: Equatable, Identifiable, Sendable {
    case approval(BridgeApprovalDTO)
    case question(BridgeUserInputDTO)
    case ticket(BridgeNeedsYouTicketDTO)
    case wikiHeld(BridgeWikiHeldDTO)
    case external(BridgeExternalAgentDTO)

    public var id: String {
        switch self {
        case .approval(let dto): return "approval:\(dto.id.uuidString)"
        case .question(let dto): return "question:\(dto.id.uuidString)"
        case .ticket(let dto): return "ticket:\(dto.ticketId)"
        case .wikiHeld(let dto): return "held:\(dto.id)"
        case .external(let dto): return "external:\(dto.id)"
        }
    }
}

/// Watch 引导载荷防重放校验：距今不超过 12 分钟、超前偏差不超过 2 分钟且签发时刻严格单调递增。
public struct WatchBootstrapValidator: Codable, Equatable, Sendable {
    public static let maxAgeMs: Int64 = 12 * 60 * 1000
    public static let maxFutureSkewMs: Int64 = 2 * 60 * 1000

    public private(set) var lastAcceptedIssuedAtMs: Int64

    public init(lastAcceptedIssuedAtMs: Int64 = 0) {
        self.lastAcceptedIssuedAtMs = lastAcceptedIssuedAtMs
    }

    public enum ValidationResult: Equatable, Sendable {
        case accepted
        case expired
        case futureClockSkew
        case replayed
        case invalidCode
    }

    public mutating func validate(_ dto: BridgeWatchBootstrapDTO, nowMs: Int64) -> ValidationResult {
        let normalized = MobileBridgeCrypto.normalizePairingCode(dto.code)
        guard normalized.count == MobileBridgeCrypto.pairingCodeLength else { return .invalidCode }
        if dto.issuedAtMs > nowMs + Self.maxFutureSkewMs { return .futureClockSkew }
        if nowMs - dto.issuedAtMs > Self.maxAgeMs || nowMs > dto.expiresAtMs { return .expired }
        if dto.issuedAtMs <= lastAcceptedIssuedAtMs { return .replayed }
        lastAcceptedIssuedAtMs = dto.issuedAtMs
        return .accepted
    }
}

/// 跨端共享的「等你处理」与全局状态归约器（纯值类型，iPhone 与 Watch 共用）。
public struct BridgeInboxState: Codable, Equatable, Sendable {
    public static let maxTombstones = 128
    public static let tombstoneLifetimeMs: Int64 = 24 * 60 * 60 * 1000

    public var sessions: [BridgeSessionInfo] = []
    public var approvals: [BridgeApprovalDTO] = []
    public var questions: [BridgeUserInputDTO] = []
    public var stuckTickets: [BridgeNeedsYouTicketDTO] = []
    public var wikiHeld: [BridgeWikiHeldDTO] = []
    public var externalAgents: [BridgeExternalAgentDTO] = []
    public var liveRuns: [BridgeLiveRunDTO] = []
    /// 已点击但等待 Mac 权威回执的审批卡（attemptId），防止重复提交。
    public var resolvingApprovals: [UUID: String] = [:]
    /// 已点击但等待 Mac 完成收录/拒绝的 Wiki 投稿，防止重复点击。
    public var resolvingWikiHeld: Set<String> = []
    /// 受限凭证卡在移动端点了「回 Mac 处理」后仅本地静默，不上行拒绝。
    public var locallyDeferredQuestions: Set<UUID> = []
    public var tombstones: [BridgeTerminalTombstone] = []
    public var lastSnapshotAtMs: Int64 = 0

    public init() {}

    public var pendingCount: Int {
        approvals.count
            + visibleQuestions.count
            + stuckTickets.count
            + wikiHeld.count
            + externalAgents.count
    }

    public var visibleQuestions: [BridgeUserInputDTO] {
        questions.filter { !locallyDeferredQuestions.contains($0.id) }
    }

    /// 按统一优先级输出收件箱列表：待审批 > 待回答 > 受阻工单 > 待收录投稿 > 外部智能体。
    public var orderedNeedsYou: [BridgeNeedsYouEntry] {
        approvals.map(BridgeNeedsYouEntry.approval)
            + visibleQuestions.map(BridgeNeedsYouEntry.question)
            + stuckTickets.map(BridgeNeedsYouEntry.ticket)
            + wikiHeld.map(BridgeNeedsYouEntry.wikiHeld)
            + externalAgents.map(BridgeNeedsYouEntry.external)
    }

    public func isResolvingApproval(_ id: UUID) -> Bool {
        resolvingApprovals[id] != nil
    }

    public func isResolvingWikiHeld(_ id: String) -> Bool {
        resolvingWikiHeld.contains(id)
    }

    @discardableResult
    public mutating func markWikiHeldResolving(id: String) -> Bool {
        guard wikiHeld.contains(where: { $0.id == id }), !resolvingWikiHeld.contains(id) else { return false }
        resolvingWikiHeld.insert(id)
        return true
    }

    @discardableResult
    public mutating func markApprovalResolving(id: UUID, attemptId: String) -> Bool {
        guard approvals.contains(where: { $0.id == id }), resolvingApprovals[id] == nil else { return false }
        resolvingApprovals[id] = attemptId
        return true
    }

    /// 网络明确失败且未送达时释放按钮锁，允许用户重试。
    public mutating func releaseApprovalAttempt(id: UUID, attemptId: String) {
        if resolvingApprovals[id] == attemptId {
            resolvingApprovals.removeValue(forKey: id)
        }
    }

    public var tombstonedApprovalIDs: [UUID] {
        tombstones.compactMap { entry in
            entry.kind == .approval ? UUID(uuidString: entry.id) : nil
        }
    }

    public mutating func mergeApprovalTombstones(_ ids: [UUID], nowMs: Int64) {
        pruneTombstones(nowMs: nowMs)
        for id in ids {
            approvals.removeAll { $0.id == id }
            resolvingApprovals.removeValue(forKey: id)
            if !hasTombstone(id: id.uuidString, kind: .approval) {
                recordTombstone(BridgeTerminalTombstone(
                    id: id.uuidString, kind: .approval, settledAtMs: nowMs, settledBy: "sync"
                ))
            }
        }
    }

    /// 移动端「回 Mac 处理」：仅本地隐藏问答/凭证卡，保留 Mac 端卡片待处理。
    public mutating func deferQuestionLocally(_ id: UUID) {
        locallyDeferredQuestions.insert(id)
    }

    public mutating func apply(_ event: IslandEvent, nowMs: Int64) {
        pruneTombstones(nowMs: nowMs)
        switch event {
        case .snapshot(let snap):
            lastSnapshotAtMs = max(lastSnapshotAtMs, snap.serverTimeMs)
            sessions = snap.sessions
            approvals = snap.needsYou.approvals.filter { !hasTombstone(id: $0.id.uuidString, kind: .approval) }
            questions = snap.needsYou.questions.filter { !hasTombstone(id: $0.id.uuidString, kind: .userInput) }
            stuckTickets = snap.needsYou.stuckTickets
            wikiHeld = snap.needsYou.wikiHeld
            externalAgents = snap.needsYou.external
            liveRuns = snap.liveRuns
            let liveApprovalIDs = Set(approvals.map(\.id))
            resolvingApprovals = resolvingApprovals.filter { liveApprovalIDs.contains($0.key) }
            let liveQuestionIDs = Set(questions.map(\.id))
            locallyDeferredQuestions = locallyDeferredQuestions.intersection(liveQuestionIDs)
            let liveWikiIDs = Set(wikiHeld.map(\.id))
            resolvingWikiHeld = resolvingWikiHeld.intersection(liveWikiIDs)

        case .sessionList(let list):
            sessions = list

        case .approvalRequested(let dto):
            guard !hasTombstone(id: dto.id.uuidString, kind: .approval) else { return }
            if let index = approvals.firstIndex(where: { $0.id == dto.id }) {
                approvals[index] = dto
            } else {
                approvals.append(dto)
            }

        case .approvalSettled(let id, _, let settledBy):
            approvals.removeAll { $0.id == id }
            resolvingApprovals.removeValue(forKey: id)
            recordTombstone(BridgeTerminalTombstone(
                id: id.uuidString, kind: .approval, settledAtMs: nowMs, settledBy: settledBy
            ))

        case .userInputRequested(let dto):
            guard !hasTombstone(id: dto.id.uuidString, kind: .userInput) else { return }
            if let index = questions.firstIndex(where: { $0.id == dto.id }) {
                questions[index] = dto
            } else {
                questions.append(dto)
            }

        case .userInputSettled(let id):
            questions.removeAll { $0.id == id }
            locallyDeferredQuestions.remove(id)
            recordTombstone(BridgeTerminalTombstone(
                id: id.uuidString, kind: .userInput, settledAtMs: nowMs
            ))

        case .wikiHeldUpdated(let items):
            wikiHeld = items
            let liveWikiIDs = Set(items.map(\.id))
            resolvingWikiHeld = resolvingWikiHeld.intersection(liveWikiIDs)

        case .externalUpdated(let items):
            externalAgents = items

        case .liveRunsUpdated(let runs):
            liveRuns = runs

        default:
            break
        }
    }

    private func hasTombstone(id: String, kind: BridgeTerminalTombstone.Kind) -> Bool {
        tombstones.contains { $0.id == id && $0.kind == kind }
    }

    private mutating func recordTombstone(_ entry: BridgeTerminalTombstone) {
        tombstones.removeAll { $0.id == entry.id && $0.kind == entry.kind }
        tombstones.append(entry)
        if tombstones.count > Self.maxTombstones {
            tombstones.removeFirst(tombstones.count - Self.maxTombstones)
        }
    }

    private mutating func pruneTombstones(nowMs: Int64) {
        let cutoff = nowMs - Self.tombstoneLifetimeMs
        tombstones.removeAll { $0.settledAtMs < cutoff }
    }
}
