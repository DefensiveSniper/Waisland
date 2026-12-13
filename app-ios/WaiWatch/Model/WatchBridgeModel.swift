import Foundation
import Observation
import WaiMobileCore
import WatchKit
import WidgetKit

/// Apple Watch 双模协同中枢：完成一次免输入引导后前台默认经 HTTPS 长轮询直连 Mac，无需打开 iPhone 端。
@MainActor
@Observable
final class WatchBridgeModel {
    enum TransportChannel: Equatable {
        case companion
        case direct
        case standby
    }

    private(set) var directProfile: PairedWatchProfile?
    private(set) var directState: BridgeWSClient.ConnectionState = .disconnected
    private(set) var directTransportError: String?
    private(set) var companionIslandOnline = false
    private(set) var companionFingerprint: String?
    private(set) var inbox = BridgeInboxState()
    private(set) var transcripts = BridgeTranscriptReducer()
    private(set) var hasReceivedAnySync = false

    private(set) var isBootstrappingDirect = false
    private(set) var bootstrapStatusMessage: String?
    private(set) var bootstrapFailed = false
    private(set) var isTranscribingVoice = false
    private(set) var lastErrorMessage: String?
    private(set) var lastConnectDurationMs: Int?

    private static let cachedChatDefaultsKey = "wai.watch.cachedMainChat.v1"
    private static let backgroundDisconnectGraceNs: UInt64 = 10_000_000_000

    private struct CachedMainChat: Codable {
        let session: BridgeSessionInfo
        let messages: [BridgeHistoryMessage]
    }

    private var voiceTranscribeTimeoutTask: Task<Void, Never>?
    private var backgroundDisconnectTask: Task<Void, Never>?
    private var historyFallbackTask: Task<Void, Never>?
    private var connectStartedAt: Date?

    /// 前台自动直连开关（默认开启）：亮屏进前台直接经蓝牙代理 / Wi-Fi / 蜂窝 HTTPS 直连 Mac，退后台自动断开省电。
    var preferDirectWhenForeground = true {
        didSet { evaluateTransportMode() }
    }

    let deviceId: String
    let receiver = WatchConnectivityReceiver()

    private let directClient: BridgeWSClient
    private var bootstrapValidator: WatchBootstrapValidator
    private var isForeground = false
    private var lastSnapshotAtMs: Int64 = 0
    private var knownApprovalIDs: Set<UUID> = []
    private var knownQuestionIDs: Set<UUID> = []

    init() {
        let id = WaiWatchKeychain.deviceID()
        self.deviceId = id
        self.directProfile = WaiWatchKeychain.loadProfile()
        // 使用 default 配置保留跨冷启动的 TLS 1.3 会话票据与 DNS 缓存，同时禁用 HTTP 缓存确保实时性。
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 2
        config.waitsForConnectivity = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        let watchSession = URLSession(configuration: config)
        self.directClient = BridgeWSClient(
            deviceId: id,
            deviceKind: .watch,
            session: watchSession,
            transportMode: .httpLongPoll
        )
        self.bootstrapValidator = WatchBootstrapValidator(
            lastAcceptedIssuedAtMs: WaiWatchKeychain.loadBootstrapWatermark()
        )

        #if DEBUG
        if GalleryDemo.isEnabled {
            loadGalleryDemo()
            return
        }
        #endif
        restoreCachedMainChat()

        directClient.onStateChange = { [weak self] next in
            guard let self else { return }
            self.directState = next
            self.directTransportError = self.directClient.lastTransportError
            self.refreshComplication()
        }
        directClient.onEvent = { [weak self] event in
            self?.handleDirectEvent(event)
        }

        receiver.onSyncPayload = { [weak self] payload in
            self?.handleCompanionSync(payload)
        }
        receiver.onReachabilityChanged = { [weak self] _ in
            self?.evaluateTransportMode()
        }
        receiver.activate()

        // 冷启动不等 SwiftUI 首次 scenePhase 回调，立刻发起 1-RTT 握手缩短首包耗时。
        if let profile = directProfile, preferDirectWhenForeground, let keyData = profile.staticKeyData {
            isForeground = true
            connectStartedAt = Date()
            directClient.connect(relayURL: profile.relayURL, staticKeyData: keyData)
        }
    }

    var activeChannel: TransportChannel {
        #if DEBUG
        if GalleryDemo.isEnabled { return .companion }
        #endif
        if directProfile != nil, isForeground, (preferDirectWhenForeground || !receiver.isCompanionReachable) {
            return .direct
        }
        if receiver.isCompanionReachable {
            return .companion
        }
        return .standby
    }

    var isIslandOnline: Bool {
        switch activeChannel {
        case .direct:
            if case .live(let online) = directState { return online }
            return false
        case .companion:
            return companionIslandOnline
        case .standby:
            return false
        }
    }

    var statusLabel: String {
        switch activeChannel {
        case .direct:
            switch directState {
            case .live(true): return "直连 · 在线"
            case .live(false): return "直连 · Mac 离线"
            case .connecting, .handshaking, .pairing: return "直连协商中"
            case .disconnected: return "直连未启动"
            }
        case .companion:
            return companionIslandOnline ? "近场 · 在线" : "近场 · Mac 离线"
        case .standby:
            return directProfile != nil ? "后台待命" : "等待 iPhone"
        }
    }

    /// 手表端仅保留主会话，避免在小屏上切换旁聊或工单会话。
    var mainSession: BridgeSessionInfo? {
        inbox.sessions.first(where: { $0.role == .main })
    }

    var mainTargetId: String? {
        mainSession?.targetId
    }

    var activeRunningItems: [(targetId: String, title: String, subtitle: String)] {
        var result: [(String, String, String)] = []
        for run in inbox.liveRuns where run.outcome == "running" {
            result.append((run.targetId, run.title, run.line))
        }
        for session in inbox.sessions where session.busy && session.role != .job {
            let detail = session.ticketStage == "working" ? "工单执行中" : "正在处理中"
            result.append((session.targetId, session.title, detail))
        }
        return result
    }

    // MARK: - 生命周期与双模切换（前台按需直连防抖）

    func handleScenePhaseChanged(isActive: Bool) {
        #if DEBUG
        if GalleryDemo.isEnabled { return }
        #endif
        if isActive {
            backgroundDisconnectTask?.cancel()
            backgroundDisconnectTask = nil
            let wasForeground = isForeground
            isForeground = true
            let wasDisconnected = directState == .disconnected
            evaluateTransportMode()
            if wasForeground, !wasDisconnected, activeChannel == .direct {
                directClient.probeConnection()
            }
        } else {
            isForeground = false
            guard directProfile != nil, !isBootstrappingDirect, directState != .disconnected else { return }
            // 垂腕或系统弹窗引发的短暂 inactive 保留 10 秒热连接，避免反复重做冷 TLS 握手。
            backgroundDisconnectTask?.cancel()
            backgroundDisconnectTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.backgroundDisconnectGraceNs)
                guard let self, !Task.isCancelled, !self.isForeground else { return }
                self.backgroundDisconnectTask = nil
                self.evaluateTransportMode()
            }
        }
    }

    func evaluateTransportMode() {
        let shouldRunDirect = directProfile != nil
            && isForeground
            && !isBootstrappingDirect
            && (preferDirectWhenForeground || !receiver.isCompanionReachable)

        if shouldRunDirect {
            guard let profile = directProfile, let keyData = profile.staticKeyData else { return }
            if directState == .disconnected {
                connectStartedAt = Date()
                directClient.connect(relayURL: profile.relayURL, staticKeyData: keyData)
            }
        } else if !isBootstrappingDirect, directState != .disconnected {
            historyFallbackTask?.cancel()
            historyFallbackTask = nil
            directClient.disconnect()
        }
        refreshComplication()
    }

    // MARK: - 业务指令（按当前通道无缝路由）

    func decideApproval(_ approval: BridgeApprovalDTO, approve: Bool) {
        let attemptId = UUID().uuidString
        guard inbox.markApprovalResolving(id: approval.id, attemptId: attemptId) else { return }
        playHaptic(approve ? .click : .directionDown)
        sendCommand(.approvalDecision(id: approval.id, approve: approve, attemptId: attemptId))
    }

    func submitUserInput(_ question: BridgeUserInputDTO, answers: [String: [String]]) {
        guard !question.restrictedOnMobile else { return }
        playHaptic(.success)
        sendCommand(.userInputAnswer(id: question.id, answers: answers, decline: nil))
    }

    func deferQuestionToMac(_ question: BridgeUserInputDTO) {
        inbox.deferQuestionLocally(question.id)
        playHaptic(.click)
        refreshComplication()
    }

    func declineRestrictedQuestion(_ question: BridgeUserInputDTO) {
        playHaptic(.directionDown)
        sendCommand(.userInputAnswer(id: question.id, answers: [:], decline: true))
    }

    func decideWikiHeld(_ item: BridgeWikiHeldDTO, approve: Bool) {
        guard inbox.markWikiHeldResolving(id: item.id) else { return }
        playHaptic(.click)
        sendCommand(.wikiHeldDecision(id: item.id, approve: approve))
    }

    func sendMessage(to targetId: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastErrorMessage = nil
        transcripts.appendOptimisticUserMessage(targetId: targetId, text: trimmed, nowMs: Self.nowMs())
        playHaptic(.success)
        sendCommand(.userMessage(targetId: targetId, text: trimmed))
    }

    func sendVoiceMessage(to targetId: String, audioData: Data, durationMs: Int) {
        guard !audioData.isEmpty else { return }
        lastErrorMessage = nil
        isTranscribingVoice = true
        voiceTranscribeTimeoutTask?.cancel()
        voiceTranscribeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 14_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.isTranscribingVoice = false
        }
        sendCommand(.voiceMessage(
            targetId: targetId,
            audioBase64: audioData.base64EncodedString(),
            format: "m4a",
            durationMs: durationMs
        ))
    }

    func clearLastError() {
        lastErrorMessage = nil
    }

    func stopTurn(targetId: String) {
        playHaptic(.directionDown)
        sendCommand(.stopTurn(targetId: targetId))
    }

    func endTicket(ticketId: String) {
        playHaptic(.directionDown)
        sendCommand(.ticketEnd(ticketId: ticketId))
    }

    /// 正停留在会话页的目标；跑完时直接回报已读，与 iPhone 同一规则
    private var viewingTargetId: String?

    func beginViewing(targetId: String) {
        viewingTargetId = targetId
        sendCommand(.markRead(targetId: targetId))
    }

    func endViewing() {
        viewingTargetId = nil
    }

    func requestHistory(targetId: String) {
        guard activeChannel == .direct else { return }
        directClient.send(.historyRequest(targetId: targetId, limit: 24))
    }

    /// 方案 A：通过近场 iPhone 向 Mac 申请一枚 12 分钟一次性 Watch 直连引导码。
    func requestBootstrapFromPhone() {
        guard receiver.isCompanionReachable else {
            bootstrapFailed = true
            bootstrapStatusMessage = "请先在 iPhone 上打开一次 WAI 以便下发引导码"
            playHaptic(.failure)
            return
        }
        bootstrapFailed = false
        bootstrapStatusMessage = "已向 iPhone 请求直连引导…"
        let action = WatchActionEnvelope(
            watchDeviceId: deviceId,
            sentAtMs: Self.nowMs(),
            command: nil,
            requestBootstrap: true
        )
        _ = receiver.sendAction(action)
        playHaptic(.click)
    }

    func clearDirectPairing() {
        backgroundDisconnectTask?.cancel()
        backgroundDisconnectTask = nil
        historyFallbackTask?.cancel()
        historyFallbackTask = nil
        directClient.disconnect()
        WaiWatchKeychain.clearProfile()
        UserDefaults.standard.removeObject(forKey: Self.cachedChatDefaultsKey)
        directProfile = nil
        directTransportError = nil
        lastConnectDurationMs = nil
        bootstrapFailed = false
        bootstrapStatusMessage = "已解除手表独立直连"
        refreshComplication()
    }

    private func sendCommand(_ command: ClientCommand) {
        if activeChannel == .direct {
            directClient.send(command)
            return
        }
        let action = WatchActionEnvelope(
            watchDeviceId: deviceId,
            sentAtMs: Self.nowMs(),
            command: command,
            requestBootstrap: false
        )
        if !receiver.sendAction(action), directProfile != nil {
            evaluateTransportMode()
            directClient.send(command)
        }
    }

    // MARK: - 双通道入站归约与方案 A 自动配对

    private func handleCompanionSync(_ payload: WatchSyncPayload) {
        let now = Self.nowMs()
        hasReceivedAnySync = true
        companionIslandOnline = payload.islandOnline
        companionFingerprint = payload.islandFingerprint

        // 终态墓碑无论乱序与否一律合入，杜绝跨通道复活已消解审批卡。
        inbox.mergeApprovalTombstones(payload.tombstonedApprovalIDs, nowMs: now)

        if payload.sentAtMs >= lastSnapshotAtMs {
            lastSnapshotAtMs = payload.sentAtMs
            let prevApprovals = knownApprovalIDs
            let prevQuestions = knownQuestionIDs

            inbox.apply(.snapshot(BridgeSnapshot(
                sessions: payload.sessions,
                needsYou: payload.needsYou,
                liveRuns: payload.liveRuns,
                serverTimeMs: payload.sentAtMs
            )), nowMs: now)

            for (targetId, messages) in payload.recentMessages {
                transcripts.apply(.history(targetId: targetId, messages: messages))
            }

            triggerArrivalHapticsIfNeeded(prevApprovals: prevApprovals, prevQuestions: prevQuestions)
        }

        if let bootstrap = payload.bootstrap {
            consumeSchemeABootstrap(bootstrap)
        }
        refreshComplication()
    }

    private func handleDirectEvent(_ event: IslandEvent) {
        let now = Self.nowMs()
        let prevApprovals = knownApprovalIDs
        let prevQuestions = knownQuestionIDs

        inbox.apply(event, nowMs: now)
        transcripts.apply(event)
        if case .turnEnded(let targetId, _) = event, targetId == viewingTargetId {
            sendCommand(.markRead(targetId: targetId))
        }

        switch event {
        case .snapshot(let snapshot):
            hasReceivedAnySync = true
            lastSnapshotAtMs = max(lastSnapshotAtMs, snapshot.serverTimeMs)
            if let started = connectStartedAt {
                lastConnectDurationMs = max(1, Int(Date().timeIntervalSince(started) * 1000))
                connectStartedAt = nil
            }
            // Mac 新版握手后会自动附带主会话历史；仅在 300ms 内未收到历史时再兜底拉取。
            historyFallbackTask?.cancel()
            if let targetId = mainTargetId {
                historyFallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard let self, !Task.isCancelled, self.activeChannel == .direct else { return }
                    self.historyFallbackTask = nil
                    self.directClient.send(.historyRequest(targetId: targetId, limit: 24))
                }
            }
            persistCachedMainChat()
        case .history:
            historyFallbackTask?.cancel()
            historyFallbackTask = nil
            isTranscribingVoice = false
            voiceTranscribeTimeoutTask?.cancel()
            persistCachedMainChat()
        case .userText, .assistantText:
            isTranscribingVoice = false
            voiceTranscribeTimeoutTask?.cancel()
            persistCachedMainChat()
        case .approvalSettled:
            playHaptic(.success)
        case .userMessageRejected(_, let reason):
            isTranscribingVoice = false
            voiceTranscribeTimeoutTask?.cancel()
            lastErrorMessage = reason
            playHaptic(.failure)
        default:
            break
        }

        triggerArrivalHapticsIfNeeded(prevApprovals: prevApprovals, prevQuestions: prevQuestions)
        refreshComplication()
    }

    private func consumeSchemeABootstrap(_ dto: BridgeWatchBootstrapDTO) {
        guard !isBootstrappingDirect else { return }
        let previousWatermark = bootstrapValidator.lastAcceptedIssuedAtMs
        let check = bootstrapValidator.validate(dto, nowMs: Self.nowMs())
        switch check {
        case .accepted:
            break
        case .replayed:
            return
        case .expired:
            bootstrapFailed = true
            bootstrapStatusMessage = "引导码已过期，请在 iPhone 重新下发"
            playHaptic(.failure)
            return
        case .futureClockSkew, .invalidCode:
            bootstrapFailed = true
            bootstrapStatusMessage = "引导码校验失败，请重试"
            playHaptic(.failure)
            return
        }

        isBootstrappingDirect = true
        bootstrapFailed = false
        bootstrapStatusMessage = "正在与 Mac 建立手表独立加密通道…"
        Task { @MainActor in
            defer {
                isBootstrappingDirect = false
                evaluateTransportMode()
            }
            do {
                let priv = WaiWatchKeychain.identityPrivateKey()
                let result = try await directClient.pair(
                    relayURL: dto.relayURL,
                    code: dto.code,
                    expectedFingerprint: dto.islandFingerprint,
                    deviceName: WKInterfaceDevice.current().name,
                    privateKey: priv
                )
                let saved = PairedWatchProfile(
                    relayURL: dto.relayURL,
                    islandFingerprint: result.islandFingerprint,
                    staticKeyBase64: result.staticKey.base64EncodedString(),
                    pairedAt: Date()
                )
                _ = WaiWatchKeychain.saveProfile(saved)
                WaiWatchKeychain.saveBootstrapWatermark(bootstrapValidator.lastAcceptedIssuedAtMs)
                directProfile = saved
                directTransportError = nil
                bootstrapFailed = false
                bootstrapStatusMessage = "已就绪：前台自动直连，无需开手机"
                playHaptic(.success)
            } catch {
                // 配对失败时回滚单调水位，避免短暂网络抖动永久作废同一批引导码。
                bootstrapValidator = WatchBootstrapValidator(lastAcceptedIssuedAtMs: previousWatermark)
                bootstrapFailed = true
                let detail = directClient.lastTransportError ?? Self.describePairError(error)
                bootstrapStatusMessage = "直连配对失败：\(detail)"
                playHaptic(.failure)
            }
        }
    }

    private static func describePairError(_ error: Error) -> String {
        if let pairError = error as? BridgeWSClient.PairError {
            switch pairError {
            case .invalidRelayURL: return "中转地址无效"
            case .invalidPairingCode: return "引导码格式错误"
            case .fingerprintMismatch: return "Mac 指纹不匹配"
            case .transportClosed: return "连接已中断"
            case .handshakeFailed: return "密钥握手失败"
            }
        }
        return error.localizedDescription
    }

    private func triggerArrivalHapticsIfNeeded(prevApprovals: Set<UUID>, prevQuestions: Set<UUID>) {
        let currentApprovals = Set(inbox.approvals.map(\.id))
        let currentQuestions = Set(inbox.visibleQuestions.map(\.id))
        if !currentApprovals.subtracting(prevApprovals).isEmpty
            || !currentQuestions.subtracting(prevQuestions).isEmpty {
            playHaptic(.notification)
        }
        knownApprovalIDs = currentApprovals
        knownQuestionIDs = currentQuestions
    }

    private func refreshComplication() {
        let summary = WatchComplicationSummary.derive(
            inbox: inbox,
            isOnline: isIslandOnline,
            nowMs: Self.nowMs()
        )
        WatchComplicationStore.save(summary)
        WidgetCenter.shared.reloadAllTimelines()
    }

    #if DEBUG
    /// 图集演示：不连 iPhone 也不直连，按近场在线显示一组虚构数据
    private func loadGalleryDemo() {
        companionIslandOnline = true
        hasReceivedAnySync = true
        let now = Self.nowMs()
        for event in GalleryDemo.events(nowMs: now) {
            inbox.apply(event, nowMs: now)
            transcripts.apply(event)
        }
    }
    #endif

    private func restoreCachedMainChat() {
        guard let data = UserDefaults.standard.data(forKey: Self.cachedChatDefaultsKey),
              let cached = try? JSONDecoder().decode(CachedMainChat.self, from: data)
        else { return }
        inbox.sessions = [cached.session]
        transcripts.apply(.history(targetId: cached.session.targetId, messages: cached.messages))
    }

    private func persistCachedMainChat() {
        guard let main = mainSession else { return }
        let entries = transcripts.transcript(for: main.targetId).messages.suffix(12)
        let messages = entries.map {
            BridgeHistoryMessage(role: $0.role, text: String($0.text.prefix(800)), createdAtMs: $0.createdAtMs)
        }
        guard let data = try? JSONEncoder().encode(CachedMainChat(session: main, messages: messages)) else { return }
        UserDefaults.standard.set(data, forKey: Self.cachedChatDefaultsKey)
    }

    private func playHaptic(_ type: WKHapticType) {
        WKInterfaceDevice.current().play(type)
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
