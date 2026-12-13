import Foundation

public enum BridgeDeviceKind: String, Codable, Sendable, Equatable {
    case iphone
    case watch
}

public enum BridgeTargetRole: String, Codable, Sendable, Equatable {
    case main
    case side
    case bot
    case job
    case research
}

/// 跨重启稳定的会话/工单/任务寻址键，避免重启后内存 UUID 漂移导致工单失联。
public enum BridgeTargetID: Equatable, Hashable, Sendable {
    case chat(UUID)
    case ticket(String)
    case job(String)

    public var rawValue: String {
        switch self {
        case .chat(let id): return "chat:\(id.uuidString)"
        case .ticket(let id): return "ticket:\(id)"
        case .job(let key): return "job:\(key)"
        }
    }

    public init?(rawValue: String) {
        if rawValue.hasPrefix("chat:") {
            guard let id = UUID(uuidString: String(rawValue.dropFirst(5))) else { return nil }
            self = .chat(id)
        } else if rawValue.hasPrefix("ticket:") {
            let id = String(rawValue.dropFirst(7))
            guard !id.isEmpty else { return nil }
            self = .ticket(id)
        } else if rawValue.hasPrefix("job:") {
            let key = String(rawValue.dropFirst(4))
            guard !key.isEmpty else { return nil }
            self = .job(key)
        } else {
            return nil
        }
    }
}

// MARK: - 外层 Relay 路由信封（仅含路由元数据，业务载荷始终在 payload 密文中）

public enum RelayEnvelope: Equatable, Sendable {
    case pairHello(deviceId: String, connId: String?, payload: String)
    case pairAck(targetDeviceId: String, connId: String?, payload: String)
    case sessionHello(deviceId: String, connId: String?, payload: String)
    case sessionAck(targetDeviceId: String, connId: String?, payload: String)
    case enc(deviceId: String?, targetDeviceId: String?, payload: String)
    case sessionReset(targetDeviceId: String)
    case peerStatus(islandOnline: Bool, onlineDevices: [String])
    /// 岛 → 中转：存入该设备的历史首页缓存（payload 为空即删除）；中转 → 设备：下发缓存
    case historyCache(targetDeviceId: String, payload: String)
}

extension RelayEnvelope: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, deviceId, targetDeviceId, connId, payload, islandOnline, onlineDevices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "pairHello":
            self = .pairHello(
                deviceId: try c.decode(String.self, forKey: .deviceId),
                connId: try c.decodeIfPresent(String.self, forKey: .connId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "pairAck":
            self = .pairAck(
                targetDeviceId: try c.decode(String.self, forKey: .targetDeviceId),
                connId: try c.decodeIfPresent(String.self, forKey: .connId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "sessionHello":
            self = .sessionHello(
                deviceId: try c.decode(String.self, forKey: .deviceId),
                connId: try c.decodeIfPresent(String.self, forKey: .connId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "sessionAck":
            self = .sessionAck(
                targetDeviceId: try c.decode(String.self, forKey: .targetDeviceId),
                connId: try c.decodeIfPresent(String.self, forKey: .connId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "enc":
            self = .enc(
                deviceId: try c.decodeIfPresent(String.self, forKey: .deviceId),
                targetDeviceId: try c.decodeIfPresent(String.self, forKey: .targetDeviceId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "sessionReset":
            self = .sessionReset(
                targetDeviceId: try c.decode(String.self, forKey: .targetDeviceId)
            )
        case "historyCache":
            self = .historyCache(
                targetDeviceId: try c.decode(String.self, forKey: .targetDeviceId),
                payload: try c.decode(String.self, forKey: .payload)
            )
        case "peerStatus":
            self = .peerStatus(
                islandOnline: try c.decodeIfPresent(Bool.self, forKey: .islandOnline) ?? false,
                onlineDevices: try c.decodeIfPresent([String].self, forKey: .onlineDevices) ?? []
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Unknown relay envelope type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pairHello(let deviceId, let connId, let payload):
            try c.encode("pairHello", forKey: .type)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encodeIfPresent(connId, forKey: .connId)
            try c.encode(payload, forKey: .payload)
        case .pairAck(let targetDeviceId, let connId, let payload):
            try c.encode("pairAck", forKey: .type)
            try c.encode(targetDeviceId, forKey: .targetDeviceId)
            try c.encodeIfPresent(connId, forKey: .connId)
            try c.encode(payload, forKey: .payload)
        case .sessionHello(let deviceId, let connId, let payload):
            try c.encode("sessionHello", forKey: .type)
            try c.encode(deviceId, forKey: .deviceId)
            try c.encodeIfPresent(connId, forKey: .connId)
            try c.encode(payload, forKey: .payload)
        case .sessionAck(let targetDeviceId, let connId, let payload):
            try c.encode("sessionAck", forKey: .type)
            try c.encode(targetDeviceId, forKey: .targetDeviceId)
            try c.encodeIfPresent(connId, forKey: .connId)
            try c.encode(payload, forKey: .payload)
        case .enc(let deviceId, let targetDeviceId, let payload):
            try c.encode("enc", forKey: .type)
            try c.encodeIfPresent(deviceId, forKey: .deviceId)
            try c.encodeIfPresent(targetDeviceId, forKey: .targetDeviceId)
            try c.encode(payload, forKey: .payload)
        case .sessionReset(let targetDeviceId):
            try c.encode("sessionReset", forKey: .type)
            try c.encode(targetDeviceId, forKey: .targetDeviceId)
        case .historyCache(let targetDeviceId, let payload):
            try c.encode("historyCache", forKey: .type)
            try c.encode(targetDeviceId, forKey: .targetDeviceId)
            try c.encode(payload, forKey: .payload)
        case .peerStatus(let islandOnline, let onlineDevices):
            try c.encode("peerStatus", forKey: .type)
            try c.encode(islandOnline, forKey: .islandOnline)
            try c.encode(onlineDevices, forKey: .onlineDevices)
        }
    }
}

// MARK: - 握手内层明文载荷（经 pairingKey 或 staticKey 加密后放进 payload）

public struct PairHelloBody: Codable, Equatable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let deviceKind: BridgeDeviceKind
    public let publicKey: String

    public init(deviceId: String, deviceName: String, deviceKind: BridgeDeviceKind, publicKey: String) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.deviceKind = deviceKind
        self.publicKey = publicKey
    }
}

public struct PairAckBody: Codable, Equatable, Sendable {
    public let deviceId: String
    public let publicKey: String
    public let fingerprint: String

    public init(deviceId: String, publicKey: String, fingerprint: String) {
        self.deviceId = deviceId
        self.publicKey = publicKey
        self.fingerprint = fingerprint
    }
}

public struct SessionHelloBody: Codable, Equatable, Sendable {
    public let ephemeralPublicKey: String
    public let handshakeId: String?

    public init(ephemeralPublicKey: String, handshakeId: String? = nil) {
        self.ephemeralPublicKey = ephemeralPublicKey
        self.handshakeId = handshakeId
    }
}

public struct SessionAckBody: Codable, Equatable, Sendable {
    public let ephemeralPublicKey: String
    public let handshakeId: String?

    public init(ephemeralPublicKey: String, handshakeId: String? = nil) {
        self.ephemeralPublicKey = ephemeralPublicKey
        self.handshakeId = handshakeId
    }
}

// MARK: - 业务 DTO（内层扁平 JSON，经 liveSessionKey + 计数器加密）

public struct BridgeSessionInfo: Codable, Equatable, Identifiable, Sendable {
    public let targetId: String
    public let role: BridgeTargetRole
    public let title: String
    public let busy: Bool
    public let phase: String
    public let preview: String?
    public let ticketId: String?
    public let ticketStage: String?
    public let unread: Bool
    public let updatedAtMs: Int64

    public var id: String { targetId }

    public init(
        targetId: String,
        role: BridgeTargetRole,
        title: String,
        busy: Bool,
        phase: String,
        preview: String? = nil,
        ticketId: String? = nil,
        ticketStage: String? = nil,
        unread: Bool = false,
        updatedAtMs: Int64
    ) {
        self.targetId = targetId
        self.role = role
        self.title = title
        self.busy = busy
        self.phase = phase
        self.preview = preview
        self.ticketId = ticketId
        self.ticketStage = ticketStage
        self.unread = unread
        self.updatedAtMs = updatedAtMs
    }
}

public struct BridgeEmailPreview: Codable, Equatable, Sendable {
    public let to: [String]
    public let ccCount: Int
    public let bccCount: Int
    public let subject: String
    public let bodyExcerpt: String
    public let attachmentCount: Int
    public let isDraft: Bool

    public init(
        to: [String],
        ccCount: Int = 0,
        bccCount: Int = 0,
        subject: String,
        bodyExcerpt: String,
        attachmentCount: Int = 0,
        isDraft: Bool = false
    ) {
        self.to = to
        self.ccCount = ccCount
        self.bccCount = bccCount
        self.subject = subject
        self.bodyExcerpt = bodyExcerpt
        self.attachmentCount = attachmentCount
        self.isDraft = isDraft
    }
}

public struct BridgeApprovalDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let kind: String
    public let command: String
    public let cwd: String?
    public let reason: String?
    public let subject: String?
    public let emailPreview: BridgeEmailPreview?
    public let targetId: String?
    public let sourceName: String
    public let createdAtMs: Int64

    public init(
        id: UUID,
        kind: String,
        command: String,
        cwd: String? = nil,
        reason: String? = nil,
        subject: String? = nil,
        emailPreview: BridgeEmailPreview? = nil,
        targetId: String? = nil,
        sourceName: String,
        createdAtMs: Int64
    ) {
        self.id = id
        self.kind = kind
        self.command = command
        self.cwd = cwd
        self.reason = reason
        self.subject = subject
        self.emailPreview = emailPreview
        self.targetId = targetId
        self.sourceName = sourceName
        self.createdAtMs = createdAtMs
    }
}

public struct BridgeUserInputOption: Codable, Equatable, Sendable {
    public let label: String
    public let description: String

    public init(label: String, description: String = "") {
        self.label = label
        self.description = description
    }
}

public struct BridgeUserInputQuestion: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let header: String
    public let question: String
    public let secret: Bool
    public let options: [BridgeUserInputOption]

    public init(
        id: String,
        header: String,
        question: String,
        secret: Bool = false,
        options: [BridgeUserInputOption] = []
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.secret = secret
        self.options = options
    }
}

public struct BridgeUserInputDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let targetId: String?
    public let sourceName: String
    /// 凭证卡或含密文问题时置 true，移动端禁止采集真值，仅允许本地静默或显式拒绝。
    public let restrictedOnMobile: Bool
    public let restrictedReason: String?
    public let questions: [BridgeUserInputQuestion]
    public let createdAtMs: Int64

    public init(
        id: UUID,
        targetId: String? = nil,
        sourceName: String,
        restrictedOnMobile: Bool = false,
        restrictedReason: String? = nil,
        questions: [BridgeUserInputQuestion],
        createdAtMs: Int64
    ) {
        self.id = id
        self.targetId = targetId
        self.sourceName = sourceName
        self.restrictedOnMobile = restrictedOnMobile
        self.restrictedReason = restrictedReason
        self.questions = questions
        self.createdAtMs = createdAtMs
    }
}

public struct BridgeNeedsYouTicketDTO: Codable, Equatable, Identifiable, Sendable {
    public let ticketId: String
    public let targetId: String
    public let title: String
    public let stage: String
    public let summary: String
    public let updatedAtMs: Int64

    public var id: String { ticketId }

    public init(
        ticketId: String,
        targetId: String,
        title: String,
        stage: String,
        summary: String,
        updatedAtMs: Int64
    ) {
        self.ticketId = ticketId
        self.targetId = targetId
        self.title = title
        self.stage = stage
        self.summary = summary
        self.updatedAtMs = updatedAtMs
    }
}

public struct BridgeWikiHeldDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let target: String
    public let title: String
    public let agent: String
    public let summaryExcerpt: String
    public let changedLater: Bool
    public let createdAtMs: Int64?

    public init(
        id: String,
        target: String,
        title: String,
        agent: String,
        summaryExcerpt: String,
        changedLater: Bool = false,
        createdAtMs: Int64? = nil
    ) {
        self.id = id
        self.target = target
        self.title = title
        self.agent = agent
        self.summaryExcerpt = summaryExcerpt
        self.changedLater = changedLater
        self.createdAtMs = createdAtMs
    }
}

public struct BridgeExternalAgentDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let source: String
    public let agentName: String
    public let place: String
    public let waitingFor: String?

    public init(id: String, source: String, agentName: String, place: String, waitingFor: String? = nil) {
        self.id = id
        self.source = source
        self.agentName = agentName
        self.place = place
        self.waitingFor = waitingFor
    }
}

public struct BridgeLiveRunDTO: Codable, Equatable, Identifiable, Sendable {
    public let key: String
    public let targetId: String
    public let title: String
    public let outcome: String
    public let line: String
    public let lockLine: String
    public let stepCount: Int
    public let startedAtMs: Int64
    public let stalled: Bool

    public var id: String { key }

    public init(
        key: String,
        targetId: String,
        title: String,
        outcome: String,
        line: String,
        lockLine: String,
        stepCount: Int,
        startedAtMs: Int64,
        stalled: Bool
    ) {
        self.key = key
        self.targetId = targetId
        self.title = title
        self.outcome = outcome
        self.line = line
        self.lockLine = lockLine
        self.stepCount = stepCount
        self.startedAtMs = startedAtMs
        self.stalled = stalled
    }
}

public struct BridgeNeedsYouSnapshot: Codable, Equatable, Sendable {
    public let approvals: [BridgeApprovalDTO]
    public let questions: [BridgeUserInputDTO]
    public let stuckTickets: [BridgeNeedsYouTicketDTO]
    public let wikiHeld: [BridgeWikiHeldDTO]
    public let external: [BridgeExternalAgentDTO]

    public init(
        approvals: [BridgeApprovalDTO] = [],
        questions: [BridgeUserInputDTO] = [],
        stuckTickets: [BridgeNeedsYouTicketDTO] = [],
        wikiHeld: [BridgeWikiHeldDTO] = [],
        external: [BridgeExternalAgentDTO] = []
    ) {
        self.approvals = approvals
        self.questions = questions
        self.stuckTickets = stuckTickets
        self.wikiHeld = wikiHeld
        self.external = external
    }
}

public struct BridgeSnapshot: Codable, Equatable, Sendable {
    public let sessions: [BridgeSessionInfo]
    public let needsYou: BridgeNeedsYouSnapshot
    public let liveRuns: [BridgeLiveRunDTO]
    public let serverTimeMs: Int64

    public init(
        sessions: [BridgeSessionInfo],
        needsYou: BridgeNeedsYouSnapshot,
        liveRuns: [BridgeLiveRunDTO],
        serverTimeMs: Int64
    ) {
        self.sessions = sessions
        self.needsYou = needsYou
        self.liveRuns = liveRuns
        self.serverTimeMs = serverTimeMs
    }
}

public struct BridgeStepDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let detail: String?
    public let note: String?

    public init(id: String, title: String, state: String, detail: String? = nil, note: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.note = note
    }
}

public struct BridgeHistoryMessage: Codable, Equatable, Sendable {
    public let role: String
    public let text: String
    public let createdAtMs: Int64
    public let segmentId: String?

    public init(role: String, text: String, createdAtMs: Int64, segmentId: String? = nil) {
        self.role = role
        self.text = text
        self.createdAtMs = createdAtMs
        self.segmentId = segmentId
    }
}

public struct BridgeArchiveEntry: Codable, Equatable, Identifiable, Sendable {
    public let threadId: String
    public let title: String
    public let subtitle: String?
    public let updatedAtMs: Int64
    public let live: Bool

    public var id: String { threadId }

    public init(threadId: String, title: String, subtitle: String? = nil, updatedAtMs: Int64, live: Bool) {
        self.threadId = threadId
        self.title = title
        self.subtitle = subtitle
        self.updatedAtMs = updatedAtMs
        self.live = live
    }
}

/// 历史翻页游标：按 (更新时间, 线程 id) 降序，同一毫秒的会话也不会漏或重
public struct BridgeArchiveCursor: Codable, Equatable, Sendable {
    public let updatedAtMs: Int64
    public let threadId: String

    public init(updatedAtMs: Int64, threadId: String) {
        self.updatedAtMs = updatedAtMs
        self.threadId = threadId
    }

    public init(after entry: BridgeArchiveEntry) {
        self.init(updatedAtMs: entry.updatedAtMs, threadId: entry.threadId)
    }

    /// entry 是否排在游标之后（更早）
    public func precedes(_ entry: BridgeArchiveEntry) -> Bool {
        entry.updatedAtMs < updatedAtMs || (entry.updatedAtMs == updatedAtMs && entry.threadId < threadId)
    }
}

/// 中转服务器预存的历史首页；用设备长期密钥派生的子密钥加密，中转方只见密文
public struct BridgeHistoryCache: Codable, Equatable, Sendable {
    public let generatedAtMs: Int64
    public let entries: [BridgeArchiveEntry]
    public let hasMore: Bool

    public init(generatedAtMs: Int64, entries: [BridgeArchiveEntry], hasMore: Bool) {
        self.generatedAtMs = generatedAtMs
        self.entries = entries
        self.hasMore = hasMore
    }
}

public struct BridgeWatchBootstrapDTO: Codable, Equatable, Sendable {
    public let code: String
    public let relayURL: String
    public let islandFingerprint: String
    public let issuedAtMs: Int64
    public let expiresAtMs: Int64

    public init(
        code: String,
        relayURL: String,
        islandFingerprint: String,
        issuedAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.code = code
        self.relayURL = relayURL
        self.islandFingerprint = islandFingerprint
        self.issuedAtMs = issuedAtMs
        self.expiresAtMs = expiresAtMs
    }
}

// MARK: - Island → Client 扁平事件

public enum IslandEvent: Equatable, Sendable {
    case snapshot(BridgeSnapshot)
    case sessionList([BridgeSessionInfo])
    case approvalRequested(BridgeApprovalDTO)
    case approvalSettled(id: UUID, approved: Bool?, settledBy: String)
    case userInputRequested(BridgeUserInputDTO)
    case userInputSettled(id: UUID)
    case wikiHeldUpdated([BridgeWikiHeldDTO])
    case externalUpdated([BridgeExternalAgentDTO])
    case liveRunsUpdated([BridgeLiveRunDTO])
    case activity(targetId: String, title: String?, phase: String, text: String?, lockText: String?)
    case step(targetId: String, step: BridgeStepDTO)
    case userText(targetId: String, text: String, createdAtMs: Int64)
    case assistantText(
        targetId: String,
        text: String,
        truncated: Bool,
        createdAtMs: Int64,
        segmentId: String? = nil,
        sealed: Bool = true
    )
    case turnEnded(targetId: String, error: String?)
    case history(targetId: String, messages: [BridgeHistoryMessage])
    /// 已关闭侧聊的一页；firstPage 为真时替换列表开头，hasMore 表示还能往下翻
    case archiveList([BridgeArchiveEntry], firstPage: Bool, hasMore: Bool)
    case sessionCreated(targetId: String)
    case sessionCreateFailed(reason: String)
    case userMessageRejected(targetId: String, reason: String)
    case watchBootstrapIssued(BridgeWatchBootstrapDTO)
    case watchBootstrapDenied(reason: String)
}

extension IslandEvent: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case sessions, needsYou, liveRuns, serverTimeMs
        case id, kind, command, cwd, reason, subject, emailPreview, targetId, sourceName, createdAtMs
        case approved, settledBy
        case restrictedOnMobile, restrictedReason, questions
        case items, runs
        case title, phase, text, lockText
        case state, detail, note
        case truncated, error, messages, segmentId, sealed
        case firstPage, hasMore
        case code, relayURL, islandFingerprint, issuedAtMs, expiresAtMs
        case archiveSessions = "entries"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "snapshot":
            self = .snapshot(BridgeSnapshot(
                sessions: try c.decode([BridgeSessionInfo].self, forKey: .sessions),
                needsYou: try c.decode(BridgeNeedsYouSnapshot.self, forKey: .needsYou),
                liveRuns: try c.decode([BridgeLiveRunDTO].self, forKey: .liveRuns),
                serverTimeMs: try c.decode(Int64.self, forKey: .serverTimeMs)
            ))
        case "sessionList":
            self = .sessionList(try c.decode([BridgeSessionInfo].self, forKey: .sessions))
        case "approvalRequested":
            self = .approvalRequested(BridgeApprovalDTO(
                id: try c.decode(UUID.self, forKey: .id),
                kind: try c.decode(String.self, forKey: .kind),
                command: try c.decode(String.self, forKey: .command),
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd),
                reason: try c.decodeIfPresent(String.self, forKey: .reason),
                subject: try c.decodeIfPresent(String.self, forKey: .subject),
                emailPreview: try c.decodeIfPresent(BridgeEmailPreview.self, forKey: .emailPreview),
                targetId: try c.decodeIfPresent(String.self, forKey: .targetId),
                sourceName: try c.decode(String.self, forKey: .sourceName),
                createdAtMs: try c.decode(Int64.self, forKey: .createdAtMs)
            ))
        case "approvalSettled":
            self = .approvalSettled(
                id: try c.decode(UUID.self, forKey: .id),
                approved: try c.decodeIfPresent(Bool.self, forKey: .approved),
                settledBy: try c.decodeIfPresent(String.self, forKey: .settledBy) ?? "desktop"
            )
        case "userInputRequested":
            self = .userInputRequested(BridgeUserInputDTO(
                id: try c.decode(UUID.self, forKey: .id),
                targetId: try c.decodeIfPresent(String.self, forKey: .targetId),
                sourceName: try c.decode(String.self, forKey: .sourceName),
                restrictedOnMobile: try c.decodeIfPresent(Bool.self, forKey: .restrictedOnMobile) ?? false,
                restrictedReason: try c.decodeIfPresent(String.self, forKey: .restrictedReason),
                questions: try c.decode([BridgeUserInputQuestion].self, forKey: .questions),
                createdAtMs: try c.decode(Int64.self, forKey: .createdAtMs)
            ))
        case "userInputSettled":
            self = .userInputSettled(id: try c.decode(UUID.self, forKey: .id))
        case "wikiHeldUpdated":
            self = .wikiHeldUpdated(try c.decode([BridgeWikiHeldDTO].self, forKey: .items))
        case "externalUpdated":
            self = .externalUpdated(try c.decode([BridgeExternalAgentDTO].self, forKey: .items))
        case "liveRunsUpdated":
            self = .liveRunsUpdated(try c.decode([BridgeLiveRunDTO].self, forKey: .runs))
        case "activity":
            self = .activity(
                targetId: try c.decode(String.self, forKey: .targetId),
                title: try c.decodeIfPresent(String.self, forKey: .title),
                phase: try c.decode(String.self, forKey: .phase),
                text: try c.decodeIfPresent(String.self, forKey: .text),
                lockText: try c.decodeIfPresent(String.self, forKey: .lockText)
            )
        case "step":
            self = .step(
                targetId: try c.decode(String.self, forKey: .targetId),
                step: BridgeStepDTO(
                    id: try c.decode(String.self, forKey: .id),
                    title: try c.decode(String.self, forKey: .title),
                    state: try c.decode(String.self, forKey: .state),
                    detail: try c.decodeIfPresent(String.self, forKey: .detail),
                    note: try c.decodeIfPresent(String.self, forKey: .note)
                )
            )
        case "userText":
            self = .userText(
                targetId: try c.decode(String.self, forKey: .targetId),
                text: try c.decode(String.self, forKey: .text),
                createdAtMs: try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
            )
        case "assistantText":
            self = .assistantText(
                targetId: try c.decode(String.self, forKey: .targetId),
                text: try c.decode(String.self, forKey: .text),
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
                createdAtMs: try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0,
                segmentId: try c.decodeIfPresent(String.self, forKey: .segmentId),
                sealed: try c.decodeIfPresent(Bool.self, forKey: .sealed) ?? true
            )
        case "turnEnded":
            self = .turnEnded(
                targetId: try c.decode(String.self, forKey: .targetId),
                error: try c.decodeIfPresent(String.self, forKey: .error)
            )
        case "history":
            self = .history(
                targetId: try c.decode(String.self, forKey: .targetId),
                messages: try c.decode([BridgeHistoryMessage].self, forKey: .messages)
            )
        case "archiveList":
            let entries = try c.decodeIfPresent([BridgeArchiveEntry].self, forKey: .sessions)
                ?? c.decode([BridgeArchiveEntry].self, forKey: .archiveSessions)
            self = .archiveList(
                entries,
                firstPage: try c.decodeIfPresent(Bool.self, forKey: .firstPage) ?? true,
                hasMore: try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
            )
        case "sessionCreated":
            self = .sessionCreated(targetId: try c.decode(String.self, forKey: .targetId))
        case "sessionCreateFailed":
            self = .sessionCreateFailed(reason: try c.decode(String.self, forKey: .reason))
        case "userMessageRejected":
            self = .userMessageRejected(
                targetId: try c.decode(String.self, forKey: .targetId),
                reason: try c.decode(String.self, forKey: .reason)
            )
        case "watchBootstrapIssued":
            self = .watchBootstrapIssued(BridgeWatchBootstrapDTO(
                code: try c.decode(String.self, forKey: .code),
                relayURL: try c.decode(String.self, forKey: .relayURL),
                islandFingerprint: try c.decode(String.self, forKey: .islandFingerprint),
                issuedAtMs: try c.decode(Int64.self, forKey: .issuedAtMs),
                expiresAtMs: try c.decode(Int64.self, forKey: .expiresAtMs)
            ))
        case "watchBootstrapDenied":
            self = .watchBootstrapDenied(reason: try c.decode(String.self, forKey: .reason))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Unknown IslandEvent type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let snap):
            try c.encode("snapshot", forKey: .type)
            try c.encode(snap.sessions, forKey: .sessions)
            try c.encode(snap.needsYou, forKey: .needsYou)
            try c.encode(snap.liveRuns, forKey: .liveRuns)
            try c.encode(snap.serverTimeMs, forKey: .serverTimeMs)
        case .sessionList(let sessions):
            try c.encode("sessionList", forKey: .type)
            try c.encode(sessions, forKey: .sessions)
        case .approvalRequested(let dto):
            try c.encode("approvalRequested", forKey: .type)
            try c.encode(dto.id, forKey: .id)
            try c.encode(dto.kind, forKey: .kind)
            try c.encode(dto.command, forKey: .command)
            try c.encodeIfPresent(dto.cwd, forKey: .cwd)
            try c.encodeIfPresent(dto.reason, forKey: .reason)
            try c.encodeIfPresent(dto.subject, forKey: .subject)
            try c.encodeIfPresent(dto.emailPreview, forKey: .emailPreview)
            try c.encodeIfPresent(dto.targetId, forKey: .targetId)
            try c.encode(dto.sourceName, forKey: .sourceName)
            try c.encode(dto.createdAtMs, forKey: .createdAtMs)
        case .approvalSettled(let id, let approved, let settledBy):
            try c.encode("approvalSettled", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(approved, forKey: .approved)
            try c.encode(settledBy, forKey: .settledBy)
        case .userInputRequested(let dto):
            try c.encode("userInputRequested", forKey: .type)
            try c.encode(dto.id, forKey: .id)
            try c.encodeIfPresent(dto.targetId, forKey: .targetId)
            try c.encode(dto.sourceName, forKey: .sourceName)
            try c.encode(dto.restrictedOnMobile, forKey: .restrictedOnMobile)
            try c.encodeIfPresent(dto.restrictedReason, forKey: .restrictedReason)
            try c.encode(dto.questions, forKey: .questions)
            try c.encode(dto.createdAtMs, forKey: .createdAtMs)
        case .userInputSettled(let id):
            try c.encode("userInputSettled", forKey: .type)
            try c.encode(id, forKey: .id)
        case .wikiHeldUpdated(let items):
            try c.encode("wikiHeldUpdated", forKey: .type)
            try c.encode(items, forKey: .items)
        case .externalUpdated(let items):
            try c.encode("externalUpdated", forKey: .type)
            try c.encode(items, forKey: .items)
        case .liveRunsUpdated(let runs):
            try c.encode("liveRunsUpdated", forKey: .type)
            try c.encode(runs, forKey: .runs)
        case .activity(let targetId, let title, let phase, let text, let lockText):
            try c.encode("activity", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encode(phase, forKey: .phase)
            try c.encodeIfPresent(text, forKey: .text)
            try c.encodeIfPresent(lockText, forKey: .lockText)
        case .step(let targetId, let step):
            try c.encode("step", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(step.id, forKey: .id)
            try c.encode(step.title, forKey: .title)
            try c.encode(step.state, forKey: .state)
            try c.encodeIfPresent(step.detail, forKey: .detail)
            try c.encodeIfPresent(step.note, forKey: .note)
        case .userText(let targetId, let text, let createdAtMs):
            try c.encode("userText", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(text, forKey: .text)
            try c.encode(createdAtMs, forKey: .createdAtMs)
        case .assistantText(let targetId, let text, let truncated, let createdAtMs, let segmentId, let sealed):
            try c.encode("assistantText", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(text, forKey: .text)
            try c.encode(truncated, forKey: .truncated)
            try c.encode(createdAtMs, forKey: .createdAtMs)
            try c.encodeIfPresent(segmentId, forKey: .segmentId)
            if !sealed { try c.encode(sealed, forKey: .sealed) }
        case .turnEnded(let targetId, let error):
            try c.encode("turnEnded", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encodeIfPresent(error, forKey: .error)
        case .history(let targetId, let messages):
            try c.encode("history", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(messages, forKey: .messages)
        case .archiveList(let entries, let firstPage, let hasMore):
            try c.encode("archiveList", forKey: .type)
            try c.encode(entries, forKey: .sessions)
            try c.encode(firstPage, forKey: .firstPage)
            try c.encode(hasMore, forKey: .hasMore)
        case .sessionCreated(let targetId):
            try c.encode("sessionCreated", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
        case .sessionCreateFailed(let reason):
            try c.encode("sessionCreateFailed", forKey: .type)
            try c.encode(reason, forKey: .reason)
        case .userMessageRejected(let targetId, let reason):
            try c.encode("userMessageRejected", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(reason, forKey: .reason)
        case .watchBootstrapIssued(let dto):
            try c.encode("watchBootstrapIssued", forKey: .type)
            try c.encode(dto.code, forKey: .code)
            try c.encode(dto.relayURL, forKey: .relayURL)
            try c.encode(dto.islandFingerprint, forKey: .islandFingerprint)
            try c.encode(dto.issuedAtMs, forKey: .issuedAtMs)
            try c.encode(dto.expiresAtMs, forKey: .expiresAtMs)
        case .watchBootstrapDenied(let reason):
            try c.encode("watchBootstrapDenied", forKey: .type)
            try c.encode(reason, forKey: .reason)
        }
    }
}

// MARK: - Client → Island 扁平指令

public enum ClientCommand: Equatable, Sendable {
    case hello(clientVersion: String, deviceKind: BridgeDeviceKind, capabilities: [String])
    case approvalDecision(id: UUID, approve: Bool, attemptId: String)
    case userInputAnswer(id: UUID, answers: [String: [String]], decline: Bool?)
    case wikiHeldDecision(id: String, approve: Bool)
    case userMessage(targetId: String, text: String)
    case voiceMessage(targetId: String, audioBase64: String, format: String, durationMs: Int)
    case stopTurn(targetId: String)
    case ticketEnd(ticketId: String)
    case historyRequest(targetId: String, limit: Int)
    /// 客户端正在看这条会话：Mac 清掉它的未读，三端圆点一起熄灭
    case markRead(targetId: String)
    case newSession
    /// 游标翻页：before 为空取第一页，否则取比该条更早的会话
    case archiveRequest(before: BridgeArchiveCursor?, limit: Int)
    case resumeRequest(threadId: String)
    case requestWatchBootstrap
}

extension ClientCommand: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case clientVersion, deviceKind, capabilities
        case id, approve, attemptId
        case answers, decline
        case targetId, text, ticketId, limit, threadId, before
        case audioBase64, format, durationMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(
                clientVersion: try c.decodeIfPresent(String.self, forKey: .clientVersion) ?? "2",
                deviceKind: try c.decodeIfPresent(BridgeDeviceKind.self, forKey: .deviceKind) ?? .iphone,
                capabilities: try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
            )
        case "approvalDecision":
            self = .approvalDecision(
                id: try c.decode(UUID.self, forKey: .id),
                approve: try c.decode(Bool.self, forKey: .approve),
                attemptId: try c.decodeIfPresent(String.self, forKey: .attemptId) ?? ""
            )
        case "userInputAnswer":
            self = .userInputAnswer(
                id: try c.decode(UUID.self, forKey: .id),
                answers: try c.decodeIfPresent([String: [String]].self, forKey: .answers) ?? [:],
                decline: try c.decodeIfPresent(Bool.self, forKey: .decline)
            )
        case "wikiHeldDecision":
            self = .wikiHeldDecision(
                id: try c.decode(String.self, forKey: .id),
                approve: try c.decode(Bool.self, forKey: .approve)
            )
        case "userMessage":
            self = .userMessage(
                targetId: try c.decode(String.self, forKey: .targetId),
                text: try c.decode(String.self, forKey: .text)
            )
        case "voiceMessage":
            self = .voiceMessage(
                targetId: try c.decode(String.self, forKey: .targetId),
                audioBase64: try c.decode(String.self, forKey: .audioBase64),
                format: try c.decodeIfPresent(String.self, forKey: .format) ?? "m4a",
                durationMs: try c.decodeIfPresent(Int.self, forKey: .durationMs) ?? 0
            )
        case "stopTurn":
            self = .stopTurn(targetId: try c.decode(String.self, forKey: .targetId))
        case "ticketEnd":
            self = .ticketEnd(ticketId: try c.decode(String.self, forKey: .ticketId))
        case "historyRequest":
            self = .historyRequest(
                targetId: try c.decode(String.self, forKey: .targetId),
                limit: try c.decodeIfPresent(Int.self, forKey: .limit) ?? 30
            )
        case "markRead":
            self = .markRead(targetId: try c.decode(String.self, forKey: .targetId))
        case "newSession":
            self = .newSession
        case "archiveRequest":
            self = .archiveRequest(
                before: try c.decodeIfPresent(BridgeArchiveCursor.self, forKey: .before),
                limit: try c.decodeIfPresent(Int.self, forKey: .limit) ?? 20
            )
        case "resumeRequest":
            self = .resumeRequest(threadId: try c.decode(String.self, forKey: .threadId))
        case "requestWatchBootstrap":
            self = .requestWatchBootstrap
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Unknown ClientCommand type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let clientVersion, let deviceKind, let capabilities):
            try c.encode("hello", forKey: .type)
            try c.encode(clientVersion, forKey: .clientVersion)
            try c.encode(deviceKind, forKey: .deviceKind)
            try c.encode(capabilities, forKey: .capabilities)
        case .approvalDecision(let id, let approve, let attemptId):
            try c.encode("approvalDecision", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(approve, forKey: .approve)
            try c.encode(attemptId, forKey: .attemptId)
        case .userInputAnswer(let id, let answers, let decline):
            try c.encode("userInputAnswer", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(answers, forKey: .answers)
            try c.encodeIfPresent(decline, forKey: .decline)
        case .wikiHeldDecision(let id, let approve):
            try c.encode("wikiHeldDecision", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(approve, forKey: .approve)
        case .userMessage(let targetId, let text):
            try c.encode("userMessage", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(text, forKey: .text)
        case .voiceMessage(let targetId, let audioBase64, let format, let durationMs):
            try c.encode("voiceMessage", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(audioBase64, forKey: .audioBase64)
            try c.encode(format, forKey: .format)
            try c.encode(durationMs, forKey: .durationMs)
        case .stopTurn(let targetId):
            try c.encode("stopTurn", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
        case .ticketEnd(let ticketId):
            try c.encode("ticketEnd", forKey: .type)
            try c.encode(ticketId, forKey: .ticketId)
        case .historyRequest(let targetId, let limit):
            try c.encode("historyRequest", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
            try c.encode(limit, forKey: .limit)
        case .markRead(let targetId):
            try c.encode("markRead", forKey: .type)
            try c.encode(targetId, forKey: .targetId)
        case .newSession:
            try c.encode("newSession", forKey: .type)
        case .archiveRequest(let before, let limit):
            try c.encode("archiveRequest", forKey: .type)
            try c.encodeIfPresent(before, forKey: .before)
            try c.encode(limit, forKey: .limit)
        case .resumeRequest(let threadId):
            try c.encode("resumeRequest", forKey: .type)
            try c.encode(threadId, forKey: .threadId)
        case .requestWatchBootstrap:
            try c.encode("requestWatchBootstrap", forKey: .type)
        }
    }
}
