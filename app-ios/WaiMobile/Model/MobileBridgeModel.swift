import Foundation
import Observation
import UIKit
@preconcurrency import UserNotifications
import WaiMobileCore

/// WaiMobile 全局应用状态：封装加密传输、收件箱归约、会话追流、配对与 Watch 引导请求。
@MainActor
@Observable
final class MobileBridgeModel {
    private(set) var profile: PairedIslandProfile?
    private(set) var connectionState: BridgeWSClient.ConnectionState = .disconnected
    private(set) var inbox = BridgeInboxState()
    private(set) var transcripts = BridgeTranscriptReducer()
    private(set) var hasReceivedInitialSnapshot = false
    private(set) var lastEventAt: Date?
    /// 正停留在会话详情页的目标；这条会话跑完时直接回报已读
    private var viewingTargetId: String?

    /// 已关闭侧聊的历史；首页可能先来自中转缓存，再被 Mac 实时下发覆盖
    private(set) var historyEntries: [BridgeArchiveEntry] = []
    private(set) var historyHasMore = false
    private(set) var isLoadingMoreHistory = false
    private var historyFreshAtMs: Int64 = 0
    private(set) var loadingHistoryTargets: Set<String> = []
    private(set) var isPairingInFlight = false
    private(set) var pairingError: String?
    private(set) var lastBannerMessage: String?

    private(set) var latestWatchBootstrap: BridgeWatchBootstrapDTO?
    private(set) var isRequestingWatchBootstrap = false
    private(set) var watchBootstrapError: String?

    var pendingNavigationTargetId: String?
    var pendingSelectNeedsYouTab = false

    let deviceId: String
    let watchBridge = WatchConnectivityBridge()
    let liveActivity = LiveActivityCoordinator()
    let notifications = LocalNotificationCoordinator.shared
    private let client: BridgeWSClient
    private var backgroundGraceTaskID: UIBackgroundTaskIdentifier = .invalid
    private var snapshotWaiters: [CheckedContinuation<Bool, Never>] = []

    init() {
        let id = WaiMobileKeychain.deviceID()
        self.deviceId = id
        self.client = BridgeWSClient(deviceId: id, deviceKind: .iphone)
        self.profile = WaiMobileKeychain.loadProfile()

        client.onStateChange = { [weak self] next in
            guard let self else { return }
            self.connectionState = next
            self.syncWatchCompanion(urgent: false)
            self.syncLiveActivity()
        }
        client.onEvent = { [weak self] event in
            self?.handle(event)
        }
        client.onHistoryCache = { [weak self] cache in
            guard let self, cache.generatedAtMs > self.historyFreshAtMs else { return }
            self.historyFreshAtMs = cache.generatedAtMs
            self.applyHistoryFirstPage(cache.entries, hasMore: cache.hasMore)
        }

        watchBridge.onAction = { [weak self] envelope in
            self?.handleWatchAction(envelope)
        }
        watchBridge.onWatchBecameReachable = { [weak self] in
            self?.syncWatchCompanion(urgent: false)
        }
        watchBridge.activate()

        registerLiveActivityIntents()
        notifications.onAction = { [weak self] action in
            await self?.handleNotificationAction(action)
        }
        WaiMobileAppDelegate.refreshHandler = { [weak self] in
            await self?.performBackgroundRefresh() ?? false
        }
        APNsPushCoordinator.shared.registerIfEnabled()

        #if DEBUG
        if GalleryDemo.isEnabled {
            loadGalleryDemo()
            return
        }
        #endif
        if let profile, let keyData = profile.staticKeyData {
            client.connect(relayURL: profile.relayURL, staticKeyData: keyData)
        }
    }

    #if DEBUG
    /// 图集演示：不连中转，只在内存里放一份虚构的配对档案并回放演示事件
    private func loadGalleryDemo() {
        profile = PairedIslandProfile(relayURL: "wss://relay.example.com", islandFingerprint: "demo",
                                      staticKeyBase64: "", pairedAt: Date())
        connectionState = .live(islandOnline: true)
        let now = Self.nowMs()
        for event in GalleryDemo.events(nowMs: now) {
            inbox.apply(event, nowMs: now)
            transcripts.apply(event)
            if case .archiveList(let entries, _, let hasMore) = event { applyHistoryFirstPage(entries, hasMore: hasMore) }
        }
        hasReceivedInitialSnapshot = true
        lastEventAt = Date()
    }
    #endif

    var isPaired: Bool { profile != nil }

    var isIslandOnline: Bool {
        if case .live(let online) = connectionState { return online }
        return false
    }

    var isConnecting: Bool {
        guard isPaired else { return false }
        switch connectionState {
        case .connecting, .handshaking, .pairing: return true
        case .disconnected, .live: return false
        }
    }

    var statusLabel: String {
        guard isPaired else { return "未配对" }
        switch connectionState {
        case .disconnected: return "已断开"
        case .connecting: return "正在连接中转"
        case .pairing: return "正在配对"
        case .handshaking: return "正在协商密钥"
        case .live(let online): return online ? "Mac 在线" : "Mac 离线"
        }
    }

    /// 顶部「正在进行」状态条聚合：正在跑的定时任务 + 忙碌会话/工单。
    var activeRunningItems: [(targetId: String, title: String, subtitle: String)] {
        var result: [(String, String, String)] = []
        for run in inbox.liveRuns where run.outcome == "running" {
            result.append((run.targetId, run.title, run.line))
        }
        for session in inbox.sessions where session.busy && session.role != .job {
            let liveActivity = transcripts.transcript(for: session.targetId).activityText
            let detail = liveActivity ?? (session.ticketStage == "working" ? "工单执行中" : "正在处理中")
            result.append((session.targetId, session.title, detail))
        }
        return result
    }

    // MARK: - 连接与配对

    func reconnectIfPaired() {
        guard let profile, let keyData = profile.staticKeyData else { return }
        client.disconnect()
        client.connect(relayURL: profile.relayURL, staticKeyData: keyData)
    }

    func handleSceneDidBecomeActive() {
        #if DEBUG
        if GalleryDemo.isEnabled { return }
        #endif
        endBackgroundGraceTask()
        liveActivity.refreshSystemAuthorization()
        Task {
            await notifications.refreshAuthorizationStatus()
            if isPaired, notifications.isEnabled, notifications.authorizationStatus == .notDetermined {
                _ = await notifications.requestAuthorizationIfNeeded()
            }
            notifications.updateBadge(count: inbox.pendingCount)
        }
        guard let profile, let keyData = profile.staticKeyData else { return }
        if connectionState == .disconnected {
            client.connect(relayURL: profile.relayURL, staticKeyData: keyData)
        } else {
            client.probeConnection()
        }
        syncLiveActivity()
    }

    func handleSceneDidEnterBackground() {
        #if DEBUG
        if GalleryDemo.isEnabled { return }
        #endif
        guard isPaired else { return }
        if notifications.isEnabled {
            WaiMobileAppDelegate.scheduleBackgroundRefresh()
        }
        // 锁屏后申请短暂后台宽限期，保持 E2EE 连接存活以便即时接收事件并镜像至 Apple Watch。
        endBackgroundGraceTask()
        backgroundGraceTaskID = UIApplication.shared.beginBackgroundTask(withName: "wai.mobile.bridge.grace") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundGraceTask()
            }
        }
    }

    private func endBackgroundGraceTask() {
        guard backgroundGraceTaskID != .invalid else { return }
        let id = backgroundGraceTaskID
        backgroundGraceTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    func performBackgroundRefresh() async -> Bool {
        guard let profile, let keyData = profile.staticKeyData else { return false }
        await notifications.refreshAuthorizationStatus()
        if connectionState == .disconnected {
            client.connect(relayURL: profile.relayURL, staticKeyData: keyData)
        } else {
            client.probeConnection()
        }

        let gotSnapshot = await waitForNextSnapshot(timeoutSeconds: 10)
        if gotSnapshot {
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return gotSnapshot
    }

    func pair(relayURL: String, code: String, expectedFingerprint: String?) async -> Bool {
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCode = MobileBridgeCrypto.normalizePairingCode(code)
        guard !trimmedURL.isEmpty else {
            pairingError = "请填写中转服务器地址"
            return false
        }
        guard normalizedCode.count == MobileBridgeCrypto.pairingCodeLength else {
            pairingError = "配对码须为 20 位字符"
            return false
        }

        isPairingInFlight = true
        pairingError = nil
        defer { isPairingInFlight = false }

        do {
            let privateKey = WaiMobileKeychain.identityPrivateKey()
            let result = try await client.pair(
                relayURL: trimmedURL,
                code: normalizedCode,
                expectedFingerprint: expectedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
                    ? nil : expectedFingerprint,
                deviceName: UIDevice.current.name,
                privateKey: privateKey
            )
            let saved = PairedIslandProfile(
                relayURL: trimmedURL,
                islandFingerprint: result.islandFingerprint,
                staticKeyBase64: result.staticKey.base64EncodedString(),
                pairedAt: Date()
            )
            _ = WaiMobileKeychain.saveProfile(saved)
            profile = saved
            hasReceivedInitialSnapshot = false
            notifyHaptic(.success)
            if notifications.isEnabled {
                Task { _ = await notifications.requestAuthorizationIfNeeded() }
            }
            return true
        } catch let error as BridgeWSClient.PairError {
            pairingError = Self.describePairError(error)
            notifyHaptic(.error)
            return false
        } catch {
            pairingError = "配对失败：\(error.localizedDescription)"
            notifyHaptic(.error)
            return false
        }
    }

    func pairFromURI(_ uriString: String) async -> Bool {
        guard let parsed = MobileBridgeCrypto.parsePairingURI(uriString) else {
            pairingError = "无法识别的 WAI 配对二维码"
            return false
        }
        return await pair(relayURL: parsed.relayURL, code: parsed.code, expectedFingerprint: parsed.fingerprint)
    }

    func unpair() {
        client.disconnect()
        WaiMobileKeychain.clearProfile()
        profile = nil
        inbox = BridgeInboxState()
        transcripts = BridgeTranscriptReducer()
        hasReceivedInitialSnapshot = false
        latestWatchBootstrap = nil
        historyEntries = []
        historyHasMore = false
        historyFreshAtMs = 0
        liveActivity.endImmediately()
        notifications.resetOnUnpair()
        syncWatchCompanion(urgent: false)
    }

    // MARK: - 业务指令

    func decideApproval(_ approval: BridgeApprovalDTO, approve: Bool) {
        let attemptId = UUID().uuidString
        guard inbox.markApprovalResolving(id: approval.id, attemptId: attemptId) else { return }
        impactHaptic(.medium)
        client.send(.approvalDecision(id: approval.id, approve: approve, attemptId: attemptId))
        notifications.removeNotification(identifier: WaiNotificationPlanner.approvalIdentifier(approval.id))
        syncWatchCompanion(urgent: true)
        syncLiveActivity()
    }

    func submitUserInput(_ question: BridgeUserInputDTO, answers: [String: [String]]) {
        guard !question.restrictedOnMobile else { return }
        impactHaptic(.light)
        client.send(.userInputAnswer(id: question.id, answers: answers, decline: nil))
        notifications.removeNotification(identifier: WaiNotificationPlanner.questionIdentifier(question.id))
        syncLiveActivity()
    }

    /// 凭证卡默认动作：「回 Mac 处理」仅本地静默，绝不上行拒绝打断桌面端任务。
    func deferQuestionToMac(_ question: BridgeUserInputDTO) {
        inbox.deferQuestionLocally(question.id)
        impactHaptic(.soft)
        notifications.removeNotification(identifier: WaiNotificationPlanner.questionIdentifier(question.id))
        notifications.updateBadge(count: inbox.pendingCount)
        syncLiveActivity()
    }

    /// 凭证卡破坏性动作：「拒绝提供」显式告知桌面端拒绝凭证请求。
    func declineRestrictedQuestion(_ question: BridgeUserInputDTO) {
        impactHaptic(.medium)
        client.send(.userInputAnswer(id: question.id, answers: [:], decline: true))
        notifications.removeNotification(identifier: WaiNotificationPlanner.questionIdentifier(question.id))
        syncLiveActivity()
    }

    func decideWikiHeld(_ item: BridgeWikiHeldDTO, approve: Bool) {
        guard inbox.markWikiHeldResolving(id: item.id) else { return }
        impactHaptic(.light)
        client.send(.wikiHeldDecision(id: item.id, approve: approve))
        notifications.removeNotification(identifier: WaiNotificationPlanner.wikiHeldIdentifier(item.id))
        syncLiveActivity()
    }

    func sendMessage(to targetId: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcripts.appendOptimisticUserMessage(targetId: targetId, text: trimmed, nowMs: Self.nowMs())
        impactHaptic(.light)
        client.send(.userMessage(targetId: targetId, text: trimmed))
    }

    func stopTurn(targetId: String) {
        impactHaptic(.medium)
        client.send(.stopTurn(targetId: targetId))
    }

    func endTicket(ticketId: String) {
        impactHaptic(.medium)
        client.send(.ticketEnd(ticketId: ticketId))
    }

    func requestHistory(targetId: String, limit: Int = 30) {
        loadingHistoryTargets.insert(targetId)
        client.send(.historyRequest(targetId: targetId, limit: limit))
    }

    func beginViewing(targetId: String) {
        viewingTargetId = targetId
        client.send(.markRead(targetId: targetId))
    }

    func endViewing(targetId: String) {
        if viewingTargetId == targetId { viewingTargetId = nil }
    }

    func createSideSession() {
        client.send(.newSession)
    }

    static let historyFirstPage = 20
    static let historyNextPage = 10

    func loadMoreHistory() {
        guard historyHasMore, !isLoadingMoreHistory, let last = historyEntries.last else { return }
        isLoadingMoreHistory = true
        client.send(.archiveRequest(before: BridgeArchiveCursor(after: last), limit: Self.historyNextPage))
    }

    /// 首页替换开头；已翻到的更早条目只要比新首页末尾更早就保留，避免刷新后滚动位置塌掉
    private func applyHistoryFirstPage(_ entries: [BridgeArchiveEntry], hasMore: Bool) {
        let ids = Set(entries.map(\.threadId))
        let tail: [BridgeArchiveEntry]
        if let last = entries.last {
            let cursor = BridgeArchiveCursor(after: last)
            tail = historyEntries.filter { cursor.precedes($0) && !ids.contains($0.threadId) }
        } else {
            tail = []
        }
        historyEntries = entries + tail
        if tail.isEmpty { historyHasMore = hasMore }
    }

    func resumeArchive(threadId: String) {
        client.send(.resumeRequest(threadId: threadId))
    }

    /// 方案 A：经已认证 iPhone 通道向 Mac 申请 12 分钟一次性 Watch 引导码。
    func requestWatchBootstrap() {
        guard isIslandOnline else {
            watchBootstrapError = "请先确保 Mac 在线后再发起 Watch 引导"
            return
        }
        isRequestingWatchBootstrap = true
        watchBootstrapError = nil
        client.send(.requestWatchBootstrap)
    }

    func dismissBanner() {
        lastBannerMessage = nil
    }

    // MARK: - 下行事件归约

    private func handle(_ event: IslandEvent) {
        let now = Self.nowMs()
        lastEventAt = Date()
        inbox.apply(event, nowMs: now)
        transcripts.apply(event)

        let isBackground = UIApplication.shared.applicationState == .background
        notifications.process(
            event: event,
            inbox: inbox,
            transcripts: transcripts,
            isBackgroundWake: isBackground,
            nowMs: now
        )

        switch event {
        case .snapshot:
            hasReceivedInitialSnapshot = true
            isLoadingMoreHistory = false
            client.send(.archiveRequest(before: nil, limit: Self.historyFirstPage))
            // 断线期间跑完的轮次 Mac 记了未读，重连时人仍停在这页就补报已读
            if let viewingTargetId { client.send(.markRead(targetId: viewingTargetId)) }
            resumeSnapshotWaiters(success: true)
            syncWatchCompanion(urgent: !inbox.approvals.isEmpty)

        case .approvalRequested:
            notifyHaptic(.warning)
            syncWatchCompanion(urgent: true)

        case .approvalSettled:
            notifyHaptic(.success)
            syncWatchCompanion(urgent: true)

        case .userInputRequested, .userInputSettled:
            syncWatchCompanion(urgent: true)

        case .sessionList, .wikiHeldUpdated, .externalUpdated, .liveRunsUpdated,
             .userText, .assistantText, .turnEnded, .history:
            if case .history(let targetId, _) = event {
                loadingHistoryTargets.remove(targetId)
            }
            syncWatchCompanion(urgent: false)

        case .archiveList(let entries, let firstPage, let hasMore):
            if firstPage {
                historyFreshAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                applyHistoryFirstPage(entries, hasMore: hasMore)
            } else {
                let known = Set(historyEntries.map(\.threadId))
                historyEntries += entries.filter { !known.contains($0.threadId) }
                historyHasMore = hasMore
                isLoadingMoreHistory = false
            }

        case .sessionCreated(let targetId):
            pendingNavigationTargetId = targetId
            notifyHaptic(.success)

        case .sessionCreateFailed(let reason):
            lastBannerMessage = reason
            notifyHaptic(.error)

        case .userMessageRejected(_, let reason):
            lastBannerMessage = reason
            notifyHaptic(.error)

        case .watchBootstrapIssued(let dto):
            isRequestingWatchBootstrap = false
            watchBootstrapError = nil
            latestWatchBootstrap = dto
            notifyHaptic(.success)
            syncWatchCompanion(urgent: true, bootstrap: dto)

        case .watchBootstrapDenied(let reason):
            isRequestingWatchBootstrap = false
            watchBootstrapError = reason
            notifyHaptic(.error)

        default:
            break
        }

        if case .turnEnded(let targetId, let error) = event {
            if targetId == viewingTargetId { client.send(.markRead(targetId: targetId)) }
            syncLiveActivity(lastTurnError: error)
        } else {
            syncLiveActivity()
        }
    }

    // MARK: - 锁屏与灵动岛实时活动联动

    private func registerLiveActivityIntents() {
        WaiLiveActivityActionBus.onApproval = { [weak self] id, approve in
            guard let self else { return }
            self.ensureConnectedForBackgroundAction()
            if let approval = self.inbox.approvals.first(where: { $0.id == id }) {
                self.decideApproval(approval, approve: approve)
            } else {
                self.client.send(.approvalDecision(id: id, approve: approve, attemptId: UUID().uuidString))
                self.notifications.removeNotification(identifier: WaiNotificationPlanner.approvalIdentifier(id))
            }
            await self.waitForDeliveryFlush()
        }
        WaiLiveActivityActionBus.onQuickAnswer = { [weak self] requestId, questionId, answer in
            guard let self else { return }
            self.ensureConnectedForBackgroundAction()
            if let question = self.inbox.questions.first(where: { $0.id == requestId }) {
                self.submitUserInput(question, answers: [questionId: [answer]])
            } else {
                self.client.send(.userInputAnswer(id: requestId, answers: [questionId: [answer]], decline: nil))
                self.notifications.removeNotification(identifier: WaiNotificationPlanner.questionIdentifier(requestId))
            }
            await self.waitForDeliveryFlush()
        }
        WaiLiveActivityActionBus.onWikiHeld = { [weak self] heldId, approve in
            guard let self else { return }
            self.ensureConnectedForBackgroundAction()
            if let held = self.inbox.wikiHeld.first(where: { $0.id == heldId }) {
                self.decideWikiHeld(held, approve: approve)
            } else {
                self.client.send(.wikiHeldDecision(id: heldId, approve: approve))
                self.notifications.removeNotification(identifier: WaiNotificationPlanner.wikiHeldIdentifier(heldId))
            }
            await self.waitForDeliveryFlush()
        }
    }

    private func syncLiveActivity(lastTurnError: String? = nil) {
        guard isPaired else {
            liveActivity.endImmediately()
            return
        }
        liveActivity.sync(
            inbox: inbox,
            transcripts: transcripts,
            isOnline: isIslandOnline,
            lastTurnError: lastTurnError
        )
    }

    // MARK: - 系统通知与 Watch 镜像动作回调

    private func handleNotificationAction(_ action: NotificationResponseAction) async {
        switch action.actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            if action.categoryIdentifier == WaiNotificationCategory.reply.rawValue,
               let targetId = action.targetId, !targetId.isEmpty {
                pendingNavigationTargetId = targetId
            } else {
                pendingSelectNeedsYouTab = true
            }

        case LocalNotificationCoordinator.ActionID.approvalAllow,
             LocalNotificationCoordinator.ActionID.approvalDeny:
            guard let raw = action.entityId, let id = UUID(uuidString: raw) else { return }
            let approve = action.actionIdentifier == LocalNotificationCoordinator.ActionID.approvalAllow
            ensureConnectedForBackgroundAction()
            if let approval = inbox.approvals.first(where: { $0.id == id }) {
                decideApproval(approval, approve: approve)
            } else {
                // 冷启动后台响应时快照可能尚未到达，直接按 ID 发送裁决由 BridgeWSClient outbox 在握手后发出。
                client.send(.approvalDecision(id: id, approve: approve, attemptId: UUID().uuidString))
                notifications.removeNotification(identifier: WaiNotificationPlanner.approvalIdentifier(id))
            }
            await waitForDeliveryFlush()

        case LocalNotificationCoordinator.ActionID.wikiApprove,
             LocalNotificationCoordinator.ActionID.wikiReject:
            guard let heldID = action.entityId, !heldID.isEmpty else { return }
            let approve = action.actionIdentifier == LocalNotificationCoordinator.ActionID.wikiApprove
            ensureConnectedForBackgroundAction()
            if let held = inbox.wikiHeld.first(where: { $0.id == heldID }) {
                decideWikiHeld(held, approve: approve)
            } else {
                client.send(.wikiHeldDecision(id: heldID, approve: approve))
                notifications.removeNotification(identifier: WaiNotificationPlanner.wikiHeldIdentifier(heldID))
            }
            await waitForDeliveryFlush()

        case LocalNotificationCoordinator.ActionID.credentialDefer:
            guard let raw = action.entityId, let id = UUID(uuidString: raw) else { return }
            inbox.deferQuestionLocally(id)
            notifications.removeNotification(identifier: WaiNotificationPlanner.questionIdentifier(id))
            notifications.updateBadge(count: inbox.pendingCount)
            syncLiveActivity()

        case LocalNotificationCoordinator.ActionID.quickReply:
            let text = (action.replyText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let targetId = action.targetId
                ?? inbox.sessions.first(where: { $0.role == .main })?.targetId
                ?? inbox.sessions.first?.targetId
            guard let targetId, !targetId.isEmpty else { return }
            ensureConnectedForBackgroundAction()
            sendMessage(to: targetId, text: text)
            await waitForDeliveryFlush()

        default:
            break
        }
    }

    private func ensureConnectedForBackgroundAction() {
        guard let profile, let keyData = profile.staticKeyData else { return }
        if connectionState == .disconnected {
            client.connect(relayURL: profile.relayURL, staticKeyData: keyData)
        } else {
            client.probeConnection()
        }
    }

    private func waitForDeliveryFlush() async {
        if isIslandOnline {
            try? await Task.sleep(nanoseconds: 350_000_000)
            return
        }
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if isIslandOnline {
                try? await Task.sleep(nanoseconds: 450_000_000)
                return
            }
        }
    }

    private func waitForNextSnapshot(timeoutSeconds: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            snapshotWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                self?.resumeSnapshotWaiters(success: false)
            }
        }
    }

    private func resumeSnapshotWaiters(success: Bool) {
        guard !snapshotWaiters.isEmpty else { return }
        let waiters = snapshotWaiters
        snapshotWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: success)
        }
    }

    // MARK: - Apple Watch 近场联动

    private func syncWatchCompanion(urgent: Bool, bootstrap: BridgeWatchBootstrapDTO? = nil) {
        let topSessions = Array(inbox.sessions.prefix(12))
        var recentMessages: [String: [BridgeHistoryMessage]] = [:]
        for session in topSessions.prefix(4) {
            let entries = transcripts.transcript(for: session.targetId).messages.suffix(8)
            if !entries.isEmpty {
                recentMessages[session.targetId] = entries.map {
                    BridgeHistoryMessage(role: $0.role, text: String($0.text.prefix(800)), createdAtMs: $0.createdAtMs)
                }
            }
        }

        let payload = WatchSyncPayload(
            sentAtMs: Self.nowMs(),
            islandOnline: isIslandOnline,
            islandFingerprint: profile?.islandFingerprint,
            needsYou: BridgeNeedsYouSnapshot(
                approvals: inbox.approvals,
                questions: inbox.questions,
                stuckTickets: inbox.stuckTickets,
                wikiHeld: inbox.wikiHeld,
                external: inbox.externalAgents
            ),
            liveRuns: inbox.liveRuns,
            sessions: topSessions,
            recentMessages: recentMessages,
            tombstonedApprovalIDs: inbox.tombstonedApprovalIDs,
            bootstrap: bootstrap
        )
        watchBridge.push(payload, urgent: urgent)
    }

    private func handleWatchAction(_ envelope: WatchActionEnvelope) {
        if envelope.requestBootstrap {
            requestWatchBootstrap()
            return
        }
        guard let command = envelope.command else { return }
        switch command {
        case .approvalDecision(let id, _, let attemptId):
            guard inbox.markApprovalResolving(id: id, attemptId: attemptId) else { return }
            client.send(command)
            syncWatchCompanion(urgent: true)

        case .userInputAnswer(let id, _, let decline):
            if let q = inbox.questions.first(where: { $0.id == id }), q.restrictedOnMobile, decline != true {
                return
            }
            client.send(command)

        case .userMessage(let targetId, let text):
            sendMessage(to: targetId, text: text)
            syncWatchCompanion(urgent: false)

        case .wikiHeldDecision, .stopTurn, .ticketEnd, .historyRequest, .markRead:
            client.send(command)

        default:
            break
        }
    }

    private static func describePairError(_ error: BridgeWSClient.PairError) -> String {
        switch error {
        case .invalidRelayURL: return "中转地址格式无效（需以 ws:// 或 wss:// 开头）"
        case .invalidPairingCode: return "配对码格式无效"
        case .fingerprintMismatch(let expected, let actual):
            return "本机指纹不一致（期望 \(expected)，实际 \(actual)），已中止配对"
        case .transportClosed: return "与中转服务器的连接已断开，请检查地址与网络"
        case .handshakeFailed: return "配对码已过期或无效，请在 Mac 端重新生成"
        }
    }

    private func notifyHaptic(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(type)
    }

    private func impactHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
