import Foundation

/// iPhone ↔ Apple Watch 之间的 WatchConnectivity 载荷与表盘状态共享契约。
public enum WatchWireKey {
    public static let syncPayload = "wai.sync.v1"
    public static let actionPayload = "wai.action.v1"
    public static let complicationKey = "wai.watch.complication.v1"
}

/// iPhone 下发给 Apple Watch 的最新全量收件箱、会话摘要、墓碑与方案 A 引导载荷。
public struct WatchSyncPayload: Codable, Equatable, Sendable {
    public let version: Int
    public let sentAtMs: Int64
    public let islandOnline: Bool
    public let islandFingerprint: String?
    public let needsYou: BridgeNeedsYouSnapshot
    public let liveRuns: [BridgeLiveRunDTO]
    public let sessions: [BridgeSessionInfo]
    public let recentMessages: [String: [BridgeHistoryMessage]]
    public let tombstonedApprovalIDs: [UUID]
    public let bootstrap: BridgeWatchBootstrapDTO?

    public init(
        version: Int = 1,
        sentAtMs: Int64,
        islandOnline: Bool,
        islandFingerprint: String? = nil,
        needsYou: BridgeNeedsYouSnapshot,
        liveRuns: [BridgeLiveRunDTO],
        sessions: [BridgeSessionInfo],
        recentMessages: [String: [BridgeHistoryMessage]] = [:],
        tombstonedApprovalIDs: [UUID] = [],
        bootstrap: BridgeWatchBootstrapDTO? = nil
    ) {
        self.version = version
        self.sentAtMs = sentAtMs
        self.islandOnline = islandOnline
        self.islandFingerprint = islandFingerprint
        self.needsYou = needsYou
        self.liveRuns = liveRuns
        self.sessions = sessions
        self.recentMessages = recentMessages
        self.tombstonedApprovalIDs = tombstonedApprovalIDs
        self.bootstrap = bootstrap
    }

    public func encodedDictionary() -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return [WatchWireKey.syncPayload: data]
    }

    public static func decode(from dictionary: [String: Any]) -> WatchSyncPayload? {
        guard let data = dictionary[WatchWireKey.syncPayload] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchSyncPayload.self, from: data)
    }
}

/// Apple Watch 近场上行给 iPhone 的单次业务指令或方案 A 引导申请。
public struct WatchActionEnvelope: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let watchDeviceId: String
    public let sentAtMs: Int64
    public let command: ClientCommand?
    public let requestBootstrap: Bool

    public init(
        id: UUID = UUID(),
        watchDeviceId: String,
        sentAtMs: Int64,
        command: ClientCommand? = nil,
        requestBootstrap: Bool = false
    ) {
        self.id = id
        self.watchDeviceId = watchDeviceId
        self.sentAtMs = sentAtMs
        self.command = command
        self.requestBootstrap = requestBootstrap
    }

    public func encodedDictionary() -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return [WatchWireKey.actionPayload: data]
    }

    public static func decode(from dictionary: [String: Any]) -> WatchActionEnvelope? {
        guard let data = dictionary[WatchWireKey.actionPayload] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchActionEnvelope.self, from: data)
    }
}

/// 表盘复杂功能展示快照：仅包含四状态语义色、待决数与脱敏短标题。
public struct WatchComplicationSummary: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable, Equatable {
        case running
        case waiting
        case done
        case standby
        case offline
    }

    public let status: Status
    public let pendingCount: Int
    public let runningCount: Int
    public let headline: String
    public let updatedAtMs: Int64

    public init(
        status: Status,
        pendingCount: Int,
        runningCount: Int,
        headline: String,
        updatedAtMs: Int64
    ) {
        self.status = status
        self.pendingCount = pendingCount
        self.runningCount = runningCount
        self.headline = headline
        self.updatedAtMs = updatedAtMs
    }

    public static let placeholder = WatchComplicationSummary(
        status: .standby,
        pendingCount: 0,
        runningCount: 0,
        headline: "WAI 待命",
        updatedAtMs: 0
    )

    public static func derive(
        inbox: BridgeInboxState,
        isOnline: Bool,
        nowMs: Int64
    ) -> WatchComplicationSummary {
        let pending = inbox.pendingCount
        let runningRuns = inbox.liveRuns.filter { $0.outcome == "running" }.count
        let busySessions = inbox.sessions.filter { $0.busy && $0.role != .job }.count
        let running = runningRuns + busySessions

        if pending > 0 {
            let firstLabel: String
            if let approval = inbox.approvals.first {
                firstLabel = "待审批 · \(approval.sourceName)"
            } else if let q = inbox.visibleQuestions.first {
                firstLabel = q.restrictedOnMobile ? "回 Mac 填凭证" : "等你回答"
            } else if let t = inbox.stuckTickets.first {
                firstLabel = "工单受阻 · \(t.title)"
            } else {
                firstLabel = "\(pending) 项待处理"
            }
            return WatchComplicationSummary(
                status: .waiting,
                pendingCount: pending,
                runningCount: running,
                headline: firstLabel,
                updatedAtMs: nowMs
            )
        }

        if running > 0 {
            let title = inbox.liveRuns.first(where: { $0.outcome == "running" })?.title
                ?? inbox.sessions.first(where: { $0.busy })?.title
                ?? "执行中"
            return WatchComplicationSummary(
                status: .running,
                pendingCount: 0,
                runningCount: running,
                headline: title,
                updatedAtMs: nowMs
            )
        }

        if isOnline {
            return WatchComplicationSummary(
                status: .standby,
                pendingCount: 0,
                runningCount: 0,
                headline: "Mac 在线",
                updatedAtMs: nowMs
            )
        }

        return WatchComplicationSummary(
            status: .offline,
            pendingCount: 0,
            runningCount: 0,
            headline: "待连接",
            updatedAtMs: nowMs
        )
    }
}

/// 轻量化表盘快照存取：支持 App Group，个人免费签名无 App Group 时平滑退回本地默认容器。
public enum WatchComplicationStore {
    private static func defaults(suiteName: String?) -> UserDefaults {
        if let suiteName, !suiteName.isEmpty, let shared = UserDefaults(suiteName: suiteName) {
            return shared
        }
        return .standard
    }

    public static func save(_ summary: WatchComplicationSummary, suiteName: String? = nil) {
        guard let data = try? JSONEncoder().encode(summary) else { return }
        defaults(suiteName: suiteName).set(data, forKey: WatchWireKey.complicationKey)
    }

    public static func load(suiteName: String? = nil) -> WatchComplicationSummary {
        guard let data = defaults(suiteName: suiteName).data(forKey: WatchWireKey.complicationKey),
              let summary = try? JSONDecoder().decode(WatchComplicationSummary.self, from: data)
        else { return .placeholder }
        return summary
    }
}
