import Foundation
import WaiMobileCore

/// 岛侧多设备转发中枢：直接投影 SessionCenter / NeedsYou / BotCluster / WikiHeld / RunTracker，不改内核。
@MainActor
final class MobileBridgeHub {
    static let shared = MobileBridgeHub(
        identity: .shared,
        pairing: .shared,
        offlinePush: .shared
    )

    private static let maxTextBytes = 8_000
    private static let maxHistoryMessages = 30
    private static let maxHistoryChars = 4_000
    private static let maxEmailBodyChars = 500
    private static let liveThrottleInterval: TimeInterval = 0.20
    private static let restrictedCredentialReason = "敏感凭证仅限在 Mac 本机填写或保存"

    var transport: MobileBridgeTransport?
    var offlinePush: MobileOfflinePushService?
    var relayURLProvider: () -> String = {
        UserDefaults.standard.string(forKey: SettingsKeys.mobileRelayURL) ?? SettingsKeys.defaultRelayURL
    }

    weak var center: SessionCenter?
    weak var services: DesktopServices?
    weak var runTracker: RunTracker?

    // 测试可注入覆写钩子，默认走 SessionCenter / DesktopServices / RunTracker 生产实现。
    var onApprovalResolved: ((ApprovalRequest, Bool) -> Void)?
    var onUserInputResolved: ((UserInputRequest, [String: [String]]) -> Void)?
    var onWikiHeldDecision: ((String, Bool) -> Void)?
    var onTicketEnded: ((String) -> Void)?

    private let identity: MobileBridgeIdentity
    private let pairing: MobileBridgePairing
    private var pendingApprovals: [UUID: (request: ApprovalRequest, dto: BridgeApprovalDTO)] = [:]
    private var pendingUserInputs: [UUID: (request: UserInputRequest, dto: BridgeUserInputDTO)] = [:]
    private var lastLiveBroadcastAt: [String: Date] = [:]
    private var pendingLiveTask: [String: Task<Void, Never>] = [:]
    private var pendingLivePayload: [String: (segmentId: String?, text: String)] = [:]
    private var lastInitialSyncAt: [String: Date] = [:]

    init(
        identity: MobileBridgeIdentity,
        pairing: MobileBridgePairing,
        offlinePush: MobileOfflinePushService? = nil
    ) {
        self.identity = identity
        self.pairing = pairing
        self.offlinePush = offlinePush
    }

    private var hasActiveLiveDevice: Bool {
        transport?.hasActiveLiveDevice ?? false
    }

    func bind(center: SessionCenter, services: DesktopServices, runTracker: RunTracker) {
        self.center = center
        self.services = services
        self.runTracker = runTracker
    }

    // MARK: - 岛 → 客户端广播

    func publishApproval(_ req: ApprovalRequest, chat: ChatSession) {
        publishApproval(req, targetId: Self.targetID(of: chat), sourceName: Self.sourceName(of: chat))
    }

    func publishApproval(_ req: ApprovalRequest, targetId: String?, sourceName: String, now: Date = Date()) {
        // forwardBotApproval 会把同一张卡同时挂到工单与前台会话，按 card.id 幂等去重。
        guard pendingApprovals[req.id] == nil else { return }
        let dto = Self.makeApprovalDTO(req, targetId: targetId, sourceName: sourceName, now: now)
        pendingApprovals[req.id] = (req, dto)
        transport?.broadcast(.approvalRequested(dto))
        offlinePush?.notifyApproval(dto, hasLiveDevice: hasActiveLiveDevice)
    }

    func settleApproval(_ id: UUID, approved: Bool? = nil, settledBy: String = "Mac") {
        guard pendingApprovals.removeValue(forKey: id) != nil else { return }
        transport?.broadcast(.approvalSettled(id: id, approved: approved, settledBy: settledBy))
        offlinePush?.withdrawApproval(id)
    }

    func publishUserInput(_ req: UserInputRequest, chat: ChatSession) {
        publishUserInput(req, targetId: Self.targetID(of: chat), sourceName: Self.sourceName(of: chat))
    }

    func publishUserInput(_ req: UserInputRequest, targetId: String?, sourceName: String, now: Date = Date()) {
        guard pendingUserInputs[req.id] == nil else { return }
        let dto = Self.makeUserInputDTO(req, targetId: targetId, sourceName: sourceName, now: now)
        pendingUserInputs[req.id] = (req, dto)
        transport?.broadcast(.userInputRequested(dto))
        offlinePush?.notifyUserInput(dto, hasLiveDevice: hasActiveLiveDevice)
    }

    func settleUserInput(_ id: UUID) {
        guard pendingUserInputs.removeValue(forKey: id) != nil else { return }
        transport?.broadcast(.userInputSettled(id: id))
        offlinePush?.withdrawUserInput(id)
    }

    func publishActivity(chat: ChatSession, text: String?) {
        let targetId = Self.targetID(of: chat)
        let phase = Self.phaseString(of: chat.phase)
        let lockText = Self.lockSummary(for: text, phase: chat.phase)
        transport?.broadcast(.activity(
            targetId: targetId,
            title: chat.displayTitle,
            phase: phase,
            text: text,
            lockText: lockText
        ))
    }

    func publishStep(chat: ChatSession, step: AgentStep) {
        let dto = BridgeStepDTO(
            id: step.id,
            title: step.title,
            state: String(describing: step.state),
            detail: step.detail.map { Self.truncate($0, limit: 240) },
            note: step.failureNote.map { Self.truncate($0, limit: 240) }
        )
        transport?.broadcast(.step(targetId: Self.targetID(of: chat), step: dto))
    }

    func publishUserText(chat: ChatSession, text: String, now: Date = Date()) {
        let clipped = Self.truncate(text, limit: Self.maxTextBytes)
        transport?.broadcast(.userText(
            targetId: Self.targetID(of: chat),
            text: clipped,
            createdAtMs: Self.ms(now)
        ))
    }

    /// 推送单个内核助手段落：流式增量按 200ms 节流首尾合并，封板段落立即直推。
    func publishAssistantSegment(
        chat: ChatSession,
        segmentId: String?,
        text: String,
        sealed: Bool,
        now: Date = Date()
    ) {
        let targetId = Self.targetID(of: chat)
        if sealed {
            pendingLiveTask.removeValue(forKey: targetId)?.cancel()
            pendingLivePayload.removeValue(forKey: targetId)
            lastLiveBroadcastAt[targetId] = now
            broadcastAssistantSegment(targetId: targetId, segmentId: segmentId, text: text, sealed: true, now: now)
            return
        }

        let elapsed = now.timeIntervalSince(lastLiveBroadcastAt[targetId] ?? .distantPast)
        if elapsed >= Self.liveThrottleInterval {
            pendingLiveTask.removeValue(forKey: targetId)?.cancel()
            pendingLivePayload.removeValue(forKey: targetId)
            lastLiveBroadcastAt[targetId] = now
            broadcastAssistantSegment(targetId: targetId, segmentId: segmentId, text: text, sealed: false, now: now)
            return
        }

        pendingLivePayload[targetId] = (segmentId, text)
        guard pendingLiveTask[targetId] == nil else { return }
        let wait = max(0.02, Self.liveThrottleInterval - elapsed)
        pendingLiveTask[targetId] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.pendingLiveTask.removeValue(forKey: targetId)
            guard let payload = self.pendingLivePayload.removeValue(forKey: targetId) else { return }
            let flushNow = Date()
            self.lastLiveBroadcastAt[targetId] = flushNow
            self.broadcastAssistantSegment(
                targetId: targetId,
                segmentId: payload.segmentId,
                text: payload.text,
                sealed: false,
                now: flushNow
            )
        }
    }

    private func broadcastAssistantSegment(
        targetId: String,
        segmentId: String?,
        text: String,
        sealed: Bool,
        now: Date
    ) {
        let truncated = text.count > Self.maxTextBytes
        let clipped = truncated ? String(text.prefix(Self.maxTextBytes)) : text
        transport?.broadcast(.assistantText(
            targetId: targetId,
            text: clipped,
            truncated: truncated,
            createdAtMs: Self.ms(now),
            segmentId: segmentId,
            sealed: sealed
        ))
    }

    func publishTurnEnded(chat: ChatSession, error: String?) {
        let targetId = Self.targetID(of: chat)
        pendingLiveTask.removeValue(forKey: targetId)?.cancel()
        pendingLivePayload.removeValue(forKey: targetId)
        lastLiveBroadcastAt.removeValue(forKey: targetId)
        transport?.broadcast(.turnEnded(
            targetId: targetId,
            error: error.map { Self.truncate($0, limit: 400) }
        ))
        let lastAssistant = chat.messages.last(where: { $0.role == .assistant })?.text
        offlinePush?.notifyTurnEnded(
            targetId: targetId,
            sessionTitle: chat.displayTitle,
            replyText: lastAssistant,
            error: error,
            hasLiveDevice: hasActiveLiveDevice
        )
        publishSessionList()
    }

    func publishSessionList(now: Date = Date()) {
        transport?.broadcast(.sessionList(makeSessionList(now: now)))
    }

    func publishWikiHeld() {
        let items = makeWikiHeldDTOs()
        transport?.broadcast(.wikiHeldUpdated(items))
        offlinePush?.reconcileWikiHeld(items, hasLiveDevice: hasActiveLiveDevice)
    }

    func publishExternalAgents() {
        transport?.broadcast(.externalUpdated(makeExternalDTOs()))
    }

    func publishLiveRuns(now: Date = Date()) {
        let runs = makeLiveRunDTOs(now: now)
        transport?.broadcast(.liveRunsUpdated(runs))
        offlinePush?.reconcileLiveRuns(runs, hasLiveDevice: hasActiveLiveDevice)
    }

    func sendSnapshot(to deviceId: String, now: Date = Date()) {
        transport?.send(.snapshot(makeSnapshot(now: now)), to: deviceId)
    }

    /// 握手完成即主动推送初始快照（Watch 额外附带主会话历史），将冷启动压缩为单次往返。
    func sendInitialSync(to device: PairedDevice, now: Date = Date()) {
        lastInitialSyncAt[device.id] = now
        sendSnapshot(to: device.id, now: now)
        if device.kind == .watch,
           let mainChat = center?.chatSessions.first(where: { $0.role == .main }) {
            let targetId = Self.targetID(of: mainChat)
            let messages = Self.historyDTOs(from: mainChat, limit: 24)
            transport?.send(.history(targetId: targetId, messages: messages), to: device.id)
        }
    }

    // MARK: - 客户端 → 岛指令分发

    func handle(_ command: ClientCommand, from device: PairedDevice, now: Date = Date()) {
        switch command {
        case .hello:
            if let last = lastInitialSyncAt[device.id], now.timeIntervalSince(last) < 2 {
                return
            }
            sendSnapshot(to: device.id, now: now)

        case .approvalDecision(let id, let approve, _):
            applyRemoteApproval(id: id, approve: approve, device: device)

        case .userInputAnswer(let id, let answers, let decline):
            applyRemoteUserInput(id: id, answers: answers, decline: decline ?? false, device: device)

        case .wikiHeldDecision(let id, let approve):
            if let onWikiHeldDecision {
                onWikiHeldDecision(id, approve)
            } else if approve {
                services?.wikiHeld.approve(id)
            } else {
                services?.wikiHeld.reject(id)
            }

        case .userMessage(let targetId, let text):
            applyRemoteUserMessage(targetId: targetId, text: text, to: device.id)

        case .voiceMessage(let targetId, let audioBase64, let format, _):
            applyRemoteVoiceMessage(targetId: targetId, audioBase64: audioBase64, format: format, to: device.id)

        case .stopTurn(let targetId):
            applyRemoteStopTurn(targetId: targetId)

        case .ticketEnd(let ticketId):
            if let onTicketEnded {
                onTicketEnded(ticketId)
            } else {
                center?.endTicket(ticketId, outcome: .stopped, by: .person)
            }
            publishSessionList(now: now)

        case .historyRequest(let targetId, let limit):
            sendHistory(targetId: targetId, limit: min(max(limit, 1), Self.maxHistoryMessages), to: device.id)

        case .markRead(let targetId):
            applyRemoteMarkRead(targetId: targetId)

        case .newSession:
            createSideSession(for: device.id)

        case .archiveRequest(let before, let limit):
            sendArchive(before: before, limit: min(max(limit, 1), 50), to: device.id)

        case .resumeRequest(let threadId):
            resumeArchivedSession(threadId: threadId, for: device.id)

        case .requestWatchBootstrap:
            handleWatchBootstrapRequest(from: device, now: now)
        }
    }

    // MARK: - 审批与问答裁决

    @discardableResult
    func applyRemoteApproval(id: UUID, approve: Bool, device: PairedDevice) -> Bool {
        guard let request = removeOrFindApproval(id: id) else {
            // 卡片已在本机或其他端消解：仍回传 settled 以解除客户端按钮冻结锁。
            transport?.send(.approvalSettled(id: id, approved: nil, settledBy: "settled"), to: device.id)
            return false
        }
        if let onApprovalResolved {
            onApprovalResolved(request, approve)
        } else if let center {
            center.resolveCard(request, approve: approve)
        } else {
            request.respond(approve: approve)
        }
        transport?.broadcast(.approvalSettled(id: id, approved: approve, settledBy: device.name))
        offlinePush?.withdrawApproval(id)
        return true
    }

    @discardableResult
    func applyRemoteUserInput(
        id: UUID,
        answers: [String: [String]],
        decline: Bool,
        device: PairedDevice
    ) -> Bool {
        guard let entry = removeOrFindUserInput(id: id) else {
            transport?.send(.userInputSettled(id: id), to: device.id)
            return false
        }
        let restricted = Self.isRestrictedOnMobile(entry.request)
        if restricted && !decline {
            // 凭证卡严禁接受移动端提交的值：放回待决表，保持 Mac 端原卡片等待。
            pendingUserInputs[id] = entry
            return false
        }
        let finalAnswers = restricted ? CredentialDecision.decline.answers : answers
        if let onUserInputResolved {
            onUserInputResolved(entry.request, finalAnswers)
        } else if let center {
            center.resolveCard(entry.request, answers: finalAnswers)
        } else {
            entry.request.respond(finalAnswers)
        }
        transport?.broadcast(.userInputSettled(id: id))
        offlinePush?.withdrawUserInput(id)
        return true
    }

    private func handleWatchBootstrapRequest(from device: PairedDevice, now: Date) {
        guard device.kind == .iphone else {
            transport?.send(.watchBootstrapDenied(reason: "仅已配对的 iPhone 可发起 Watch 引导"), to: device.id)
            return
        }
        let relayURL = relayURLProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relayURL.isEmpty else {
            transport?.send(.watchBootstrapDenied(reason: "Mac 端尚未配置中转地址"), to: device.id)
            return
        }
        let dto = pairing.issueWatchBootstrap(relayURL: relayURL, now: now)
        transport?.send(.watchBootstrapIssued(dto), to: device.id)
    }

    // MARK: - 会话 / 工单操作

    private func applyRemoteVoiceMessage(targetId: String, audioBase64: String, format: String, to deviceId: String) {
        guard let audioData = Data(base64Encoded: audioBase64), !audioData.isEmpty else {
            transport?.send(.userMessageRejected(targetId: targetId, reason: "语音数据为空"), to: deviceId)
            return
        }
        guard audioData.count <= 2 * 1024 * 1024 else {
            transport?.send(.userMessageRejected(targetId: targetId, reason: "语音过长，请控制在 45 秒内"), to: deviceId)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let text = await MobileVoiceTranscriber.transcribe(audioData: audioData, format: format),
                  !text.isEmpty
            else {
                self.transport?.send(.userMessageRejected(targetId: targetId, reason: "未听清语音，请重试"), to: deviceId)
                return
            }
            self.applyRemoteUserMessage(targetId: targetId, text: text, to: deviceId)
        }
    }

    private func applyRemoteUserMessage(targetId: String, text: String, to deviceId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let center else {
            transport?.send(.userMessageRejected(targetId: targetId, reason: "桌面端尚未就绪"), to: deviceId)
            return
        }
        guard let parsed = BridgeTargetID(rawValue: targetId) else {
            transport?.send(.userMessageRejected(targetId: targetId, reason: "无效的目标标识"), to: deviceId)
            return
        }

        switch parsed {
        case .chat(let id):
            guard let chat = center.chatSessions.first(where: { $0.id == id }) else {
                transport?.send(.userMessageRejected(targetId: targetId, reason: "会话已关闭或不存在"), to: deviceId)
                return
            }
            if chat.isDormant { center.wake(chat) }
            if chat.isBusy || chat.isReconfiguring || !chat.isIdle {
                center.sendWhileBusy(text: trimmed, attached: [], on: chat) { [weak self] in
                    self?.transport?.send(.userMessageRejected(targetId: targetId, reason: "当前回合未接收插话"), to: deviceId)
                }
            } else {
                let payload = center.agentPayload(text: trimmed, attached: [])
                center.runAgentTurn(on: chat, userBubble: trimmed, agentInput: payload.input)
            }

        case .ticket(let ticketId):
            guard center.botCluster.ticket(ticketId) != nil else {
                transport?.send(.userMessageRejected(targetId: targetId, reason: "工单不存在"), to: deviceId)
                return
            }
            Task { @MainActor in
                await center.interjectTicket(ticketId, text: trimmed) { [weak self] in
                    self?.transport?.send(.userMessageRejected(targetId: targetId, reason: "工单未接收插话"), to: deviceId)
                }
            }

        case .job:
            transport?.send(.userMessageRejected(targetId: targetId, reason: "定时任务运行不支持直接发送消息"), to: deviceId)
        }
    }

    private func applyRemoteMarkRead(targetId: String) {
        switch BridgeTargetID(rawValue: targetId) {
        case .chat(let id)?:
            guard let chat = center?.chatSessions.first(where: { $0.id == id }) else { return }
            SessionReadMarks.markViewed(chat.threadID)
            // 列表由 unread 变化的订阅统一推送
            chat.unread = false
        case .ticket(let ticketId)?:
            guard let chat = center?.botCluster.chat(ticketId), chat.unread else { return }
            chat.unread = false
            publishSessionList()
        case .job?, nil:
            return
        }
    }

    private func applyRemoteStopTurn(targetId: String) {
        guard let parsed = BridgeTargetID(rawValue: targetId) else { return }
        switch parsed {
        case .chat(let id):
            if let chat = center?.chatSessions.first(where: { $0.id == id }) {
                center?.cancel(chat)
            }
        case .ticket(let ticketId):
            center?.abortTicketTurn(ticketId)
        case .job(let runKey):
            runTracker?.stop(runKey)
        }
    }

    private func sendHistory(targetId: String, limit: Int, to deviceId: String) {
        guard let parsed = BridgeTargetID(rawValue: targetId), let center else {
            transport?.send(.history(targetId: targetId, messages: []), to: deviceId)
            return
        }
        switch parsed {
        case .chat(let id):
            guard let chat = center.chatSessions.first(where: { $0.id == id }) else {
                transport?.send(.history(targetId: targetId, messages: []), to: deviceId)
                return
            }
            transport?.send(.history(targetId: targetId, messages: Self.historyDTOs(from: chat, limit: limit)), to: deviceId)

        case .ticket(let ticketId):
            Task { @MainActor [weak self] in
                guard let self else { return }
                let chat = await center.ensureBotChat(ticketId)
                let messages = chat.map { Self.historyDTOs(from: $0, limit: limit) } ?? []
                self.transport?.send(.history(targetId: targetId, messages: messages), to: deviceId)
            }

        case .job:
            transport?.send(.history(targetId: targetId, messages: []), to: deviceId)
        }
    }

    private func createSideSession(for deviceId: String) {
        guard let center else {
            transport?.send(.sessionCreateFailed(reason: "桌面端尚未就绪"), to: deviceId)
            return
        }
        guard let chat = center.makeSession(for: nil) else {
            transport?.send(.sessionCreateFailed(reason: "并发侧聊已满，请先等待空闲或关闭一条侧聊"), to: deviceId)
            return
        }
        publishSessionList()
        transport?.send(.sessionCreated(targetId: Self.targetID(of: chat)), to: deviceId)
    }

    static let historyFirstPage = 20

    /// 已关闭的侧聊，与桌面侧边栏「侧聊」同源同过滤，按最近活动降序
    private func closedSideChats() -> [BridgeArchiveEntry] {
        guard let center, let services else { return [] }
        let excluded = center.nonSideChatThreadIDs()
        let archived = SideChatArchive.shared.ids
        let open = Set(center.chatSessions.compactMap(\.threadID))
        return services.sideChats.closed
            .filter { !excluded.contains($0.id) && !archived.contains($0.id) && !open.contains($0.id) }
            .map { BridgeArchiveEntry(threadId: $0.id, title: $0.title, updatedAtMs: Self.ms($0.lastActivityAt), live: false) }
            .sorted { ($0.updatedAtMs, $0.threadId) > ($1.updatedAtMs, $1.threadId) }
    }

    private func historyPage(before: BridgeArchiveCursor?, limit: Int) -> (entries: [BridgeArchiveEntry], hasMore: Bool) {
        let all = closedSideChats()
        let rest = before.map { cursor in all.filter { cursor.precedes($0) } } ?? all
        return (Array(rest.prefix(limit)), rest.count > limit)
    }

    private func sendArchive(before: BridgeArchiveCursor?, limit: Int, to deviceId: String) {
        let page = historyPage(before: before, limit: limit)
        transport?.send(.archiveList(page.entries, firstPage: before == nil, hasMore: page.hasMore), to: deviceId)
    }

    private var historyRefreshTask: Task<Void, Never>?
    private var lastHistoryFirstPage: [BridgeArchiveEntry]?

    /// 侧聊开关、改名、新增后重算首页：推给在线设备，并按设备加密存到中转供冷启动秒开
    func scheduleHistoryRefresh(force: Bool = false) {
        historyRefreshTask?.cancel()
        historyRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            let page = self.historyPage(before: nil, limit: Self.historyFirstPage)
            guard force || page.entries != self.lastHistoryFirstPage else { return }
            self.lastHistoryFirstPage = page.entries
            self.transport?.broadcast(.archiveList(page.entries, firstPage: true, hasMore: page.hasMore))
            self.putHistoryCache(entries: page.entries, hasMore: page.hasMore)
        }
    }

    private func putHistoryCache(entries: [BridgeArchiveEntry], hasMore: Bool) {
        let cache = BridgeHistoryCache(generatedAtMs: Self.ms(Date()), entries: entries, hasMore: hasMore)
        guard let transport, let plain = try? JSONEncoder().encode(cache) else { return }
        for device in identity.devices() where device.kind == .iphone {
            guard let staticKey = identity.staticKey(for: device.id),
                  let sealed = try? MobileBridgeCrypto.seal(plain, using: MobileBridgeCrypto.historyCacheKey(staticKey: staticKey))
            else { continue }
            transport.putHistoryCache(sealed.base64EncodedString(), for: device.id)
        }
    }

    private func resumeArchivedSession(threadId: String, for deviceId: String) {
        guard let center else {
            transport?.send(.sessionCreateFailed(reason: "桌面端尚未就绪"), to: deviceId)
            return
        }
        if let existing = center.liveSession(forThread: threadId) {
            if existing.isDormant { center.wake(existing) }
            publishSessionList()
            transport?.send(.sessionCreated(targetId: Self.targetID(of: existing)), to: deviceId)
            return
        }
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> (SessionSummary, [SessionMessage])? in
                guard let summary = SessionStore.listMeta().first(where: { $0.id == threadId }) else { return nil }
                return (SessionStore.enrich(summary), SessionStore.transcript(of: summary.fileURL))
            }.value
            guard let self else { return }
            guard let (summary, transcript) = loaded else {
                self.transport?.send(.sessionCreateFailed(reason: "未找到该历史会话"), to: deviceId)
                return
            }
            SideChatArchive.shared.restore(threadId)
            guard let chat = center.makeSession(for: nil) else {
                self.transport?.send(.sessionCreateFailed(reason: "并发侧聊已满，无法恢复历史会话"), to: deviceId)
                return
            }
            chat.messages = SessionCenter.rebuildTranscript(transcript)
            chat.customTitle = summary.title
            if let bridge = chat.agent as? AppServerBridge {
                bridge.beginResume(id: threadId)
            }
            self.publishSessionList()
            self.transport?.send(.sessionCreated(targetId: Self.targetID(of: chat)), to: deviceId)
        }
    }

    // MARK: - 快照构建（直接复用桌面端 NeedsYou / BotCluster / RunTracker 模型）

    func makeSnapshot(now: Date = Date()) -> BridgeSnapshot {
        syncPendingCardsFromCenter(now: now)
        let sessions = makeSessionList(now: now)
        let approvals = pendingApprovals.values.map(\.dto).sorted { $0.createdAtMs < $1.createdAtMs }
        let questions = pendingUserInputs.values.map(\.dto).sorted { $0.createdAtMs < $1.createdAtMs }
        let stuckTickets = makeStuckTicketDTOs()
        let wikiHeld = makeWikiHeldDTOs()
        let external = makeExternalDTOs()
        let liveRuns = makeLiveRunDTOs(now: now)

        return BridgeSnapshot(
            sessions: sessions,
            needsYou: BridgeNeedsYouSnapshot(
                approvals: approvals,
                questions: questions,
                stuckTickets: stuckTickets,
                wikiHeld: wikiHeld,
                external: external
            ),
            liveRuns: liveRuns,
            serverTimeMs: Self.ms(now)
        )
    }

    private func syncPendingCardsFromCenter(now: Date) {
        guard let center else { return }
        var seenApprovals = Set<UUID>()
        var seenInputs = Set<UUID>()
        for entry in NeedsYou.chatCards(center: center) {
            let targetId: String? = switch entry.target {
            case .ticket(let id)?: BridgeTargetID.ticket(id).rawValue
            case .chat(let uuid)?: BridgeTargetID.chat(uuid).rawValue
            case nil: nil
            }
            if let card = entry.approval, seenApprovals.insert(card.id).inserted {
                if pendingApprovals[card.id] == nil {
                    pendingApprovals[card.id] = (card, Self.makeApprovalDTO(card, targetId: targetId, sourceName: entry.source, now: now))
                }
            }
            if let card = entry.question, seenInputs.insert(card.id).inserted {
                if pendingUserInputs[card.id] == nil {
                    pendingUserInputs[card.id] = (card, Self.makeUserInputDTO(card, targetId: targetId, sourceName: entry.source, now: now))
                }
            }
        }
        // 清理已从中心消失但本地缓存残留的卡片（保留仅通过单测 publish 注入的记录仅当 center == nil）。
        pendingApprovals = pendingApprovals.filter { seenApprovals.contains($0.key) }
        pendingUserInputs = pendingUserInputs.filter { seenInputs.contains($0.key) }
    }

    func makeSessionList(now: Date = Date()) -> [BridgeSessionInfo] {
        guard let center else { return [] }
        var items: [BridgeSessionInfo] = []

        for chat in center.chatSessions {
            let preview = chat.messages.last(where: { !$0.text.isEmpty })?.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let role = BridgeTargetRole(rawValue: chat.role.lane) ?? .side
            items.append(BridgeSessionInfo(
                targetId: Self.targetID(of: chat),
                role: role,
                title: chat.displayTitle,
                busy: chat.isBusy,
                phase: Self.phaseString(of: chat.phase),
                preview: preview.map { Self.truncate($0, limit: 120) },
                ticketId: nil,
                ticketStage: nil,
                unread: chat.unread,
                updatedAtMs: Self.ms(chat.lastActivityAt)
            ))
        }

        let cluster = center.botCluster
        let activeTickets = cluster.tickets.values
            .filter { $0.ended == nil }
            .sorted { $0.lastWokenAt > $1.lastWokenAt }
        for ticket in activeTickets {
            let stage = cluster.stage(ticket.id)
            let chat = cluster.chat(ticket.id)
            let preview = ticket.latestReport?.summary ?? ticket.task
            items.append(BridgeSessionInfo(
                targetId: BridgeTargetID.ticket(ticket.id).rawValue,
                role: .bot,
                title: ticket.title,
                busy: stage.isTurnActive,
                phase: stage.needsYou ? "awaitingUser" : (stage.isTurnActive ? "running" : "idle"),
                preview: Self.truncate(preview, limit: 120),
                ticketId: ticket.id,
                ticketStage: stage.rawValue,
                unread: chat?.unread ?? stage.needsYou,
                updatedAtMs: Self.ms(ticket.lastTurnEndedAt ?? ticket.lastWokenAt)
            ))
        }

        for run in makeLiveRunDTOs(now: now) where run.outcome == "running" {
            items.append(BridgeSessionInfo(
                targetId: run.targetId,
                role: .job,
                title: run.title,
                busy: true,
                phase: "running",
                preview: run.line,
                ticketId: nil,
                ticketStage: nil,
                unread: false,
                updatedAtMs: run.startedAtMs
            ))
        }

        return items
    }

    private func makeStuckTicketDTOs() -> [BridgeNeedsYouTicketDTO] {
        guard let center else { return [] }
        let cluster = center.botCluster
        return NeedsYou.stuckTickets(center: center).map { ticket in
            let stage = cluster.stage(ticket.id)
            let summary = ticket.conclusion.map { NeedsYou.firstLine($0.summary) } ?? ""
            return BridgeNeedsYouTicketDTO(
                ticketId: ticket.id,
                targetId: BridgeTargetID.ticket(ticket.id).rawValue,
                title: ticket.title,
                stage: stage.rawValue,
                summary: summary,
                updatedAtMs: Self.ms(ticket.conclusion?.at ?? ticket.lastTurnEndedAt ?? ticket.lastWokenAt)
            )
        }
    }

    private func makeWikiHeldDTOs() -> [BridgeWikiHeldDTO] {
        guard let queue = services?.wikiHeld else { return [] }
        return queue.items
            .filter { !queue.deferred.contains($0.id) }
            .map { item in
                let who = item.agent.map(WikiEventText.who) ?? "投稿"
                let page = NeedsYou.pageName(item.target)
                let excerpt = Self.truncate(item.preview ?? item.reason ?? "", limit: 300)
                return BridgeWikiHeldDTO(
                    id: item.id,
                    target: item.target ?? "",
                    title: page,
                    agent: who,
                    summaryExcerpt: excerpt,
                    changedLater: !(item.later ?? []).isEmpty,
                    createdAtMs: nil
                )
            }
    }

    private func makeExternalDTOs() -> [BridgeExternalAgentDTO] {
        guard let registry = services?.liveAgents else { return [] }
        return registry.sessions.values
            .filter { $0.state == .waiting }
            .sorted { $0.lastEventAt > $1.lastEventAt }
            .map { session in
                BridgeExternalAgentDTO(
                    id: "\(session.source.rawValue):\(session.sessionId)",
                    source: session.source.rawValue,
                    agentName: DispatchGraph.agentName(session.source),
                    place: DispatchGraph.placeLabel(session.entry),
                    waitingFor: session.waitingFor.map(NeedsYou.firstLine)
                )
            }
    }

    private func makeLiveRunDTOs(now: Date) -> [BridgeLiveRunDTO] {
        guard let tracker = runTracker else { return [] }
        return tracker.live.values
            .filter { $0.outcome == .running }
            .sorted { $0.startedAt > $1.startedAt }
            .map { run in
                let lockLine: String
                switch run.activity ?? .starting {
                case .starting: lockLine = "正在启动"
                case .thinking: lockLine = "正在思考"
                case .tool: lockLine = run.steps.isEmpty ? "正在执行步骤" : "第 \(run.steps.count) 步进行中"
                case .replying: lockLine = "正在整理回复"
                case .waiting: lockLine = "正在等你确认"
                }
                return BridgeLiveRunDTO(
                    key: run.key,
                    targetId: BridgeTargetID.job(run.key).rawValue,
                    title: run.title,
                    outcome: run.outcome.rawValue,
                    line: Self.truncate(run.line(now: now), limit: 140),
                    lockLine: lockLine,
                    stepCount: run.steps.count,
                    startedAtMs: Self.ms(run.startedAt),
                    stalled: run.stalled(now: now)
                )
            }
    }

    // MARK: - 转换与脱敏辅助

    private func removeOrFindApproval(id: UUID) -> ApprovalRequest? {
        if let entry = pendingApprovals.removeValue(forKey: id) {
            return entry.request
        }
        guard let center else { return nil }
        return NeedsYou.chatCards(center: center).compactMap(\.approval).first { $0.id == id }
    }

    private func removeOrFindUserInput(id: UUID) -> (request: UserInputRequest, dto: BridgeUserInputDTO)? {
        if let entry = pendingUserInputs.removeValue(forKey: id) {
            return entry
        }
        guard let center,
              let card = NeedsYou.chatCards(center: center).first(where: { $0.question?.id == id }),
              let req = card.question
        else { return nil }
        let targetId: String? = switch card.target {
        case .ticket(let tid)?: BridgeTargetID.ticket(tid).rawValue
        case .chat(let cid)?: BridgeTargetID.chat(cid).rawValue
        case nil: nil
        }
        return (req, Self.makeUserInputDTO(req, targetId: targetId, sourceName: card.source, now: Date()))
    }

    static func isRestrictedOnMobile(_ req: UserInputRequest) -> Bool {
        req.credential != nil || req.questions.contains(where: \.isSecret)
    }

    static func makeApprovalDTO(
        _ req: ApprovalRequest,
        targetId: String?,
        sourceName: String,
        now: Date = Date()
    ) -> BridgeApprovalDTO {
        let emailPreview: BridgeEmailPreview? = {
            guard case .email(let draft) = req.preview else { return nil }
            return BridgeEmailPreview(
                to: draft.to,
                ccCount: draft.cc.count,
                bccCount: draft.bcc.count,
                subject: truncate(draft.subject, limit: 200),
                bodyExcerpt: truncate(draft.body, limit: maxEmailBodyChars),
                attachmentCount: draft.attachments,
                isDraft: draft.isDraft
            )
        }()
        return BridgeApprovalDTO(
            id: req.id,
            kind: String(describing: req.kind),
            command: truncate(req.command, limit: 1_200),
            cwd: req.cwd,
            reason: req.reason.map { truncate($0, limit: 400) },
            subject: req.subject,
            emailPreview: emailPreview,
            targetId: targetId,
            sourceName: sourceName,
            createdAtMs: ms(now)
        )
    }

    static func makeUserInputDTO(
        _ req: UserInputRequest,
        targetId: String?,
        sourceName: String,
        now: Date = Date()
    ) -> BridgeUserInputDTO {
        if isRestrictedOnMobile(req) {
            let header = req.credential?.title ?? "涉及敏感凭证"
            let purpose = truncate(req.credential?.purpose ?? req.questions.first?.question ?? "需要本机确认凭证", limit: 240)
            return BridgeUserInputDTO(
                id: req.id,
                targetId: targetId,
                sourceName: sourceName,
                restrictedOnMobile: true,
                restrictedReason: restrictedCredentialReason,
                questions: [BridgeUserInputQuestion(id: "restricted", header: header, question: purpose, secret: true)],
                createdAtMs: ms(now)
            )
        }
        let questions = req.questions.map { q in
            BridgeUserInputQuestion(
                id: q.id,
                header: truncate(q.header, limit: 120),
                question: truncate(q.question, limit: 400),
                secret: false,
                options: q.options.map {
                    BridgeUserInputOption(label: truncate($0.label, limit: 120), description: truncate($0.description, limit: 200))
                }
            )
        }
        return BridgeUserInputDTO(
            id: req.id,
            targetId: targetId,
            sourceName: sourceName,
            restrictedOnMobile: false,
            restrictedReason: nil,
            questions: questions,
            createdAtMs: ms(now)
        )
    }

    static func targetID(of chat: ChatSession) -> String {
        if chat.role == .bot, let ticketID = chat.ticketID {
            return BridgeTargetID.ticket(ticketID).rawValue
        }
        return BridgeTargetID.chat(chat.id).rawValue
    }

    static func sourceName(of chat: ChatSession) -> String {
        switch chat.role.lane {
        case "main": return "主会话"
        case "bot": return chat.customTitle ?? chat.displayTitle
        case "job": return chat.customTitle ?? "定时任务"
        default: return chat.displayTitle
        }
    }

    /// 提取当前尚未封板的流式尾部正文，与 AgentTurnTextAssembler 的 `\n\n` 拼接契约一致。
    static func liveSegmentTail(fullText: String, sealedSegments: [String]) -> String {
        guard !sealedSegments.isEmpty else { return fullText }
        let prefix = sealedSegments.joined(separator: "\n\n")
        guard fullText.hasPrefix(prefix) else { return "" }
        var tail = String(fullText.dropFirst(prefix.count))
        while tail.hasPrefix("\n") { tail.removeFirst() }
        return tail
    }

    private static func historyDTOs(from chat: ChatSession, limit: Int) -> [BridgeHistoryMessage] {
        var expanded: [BridgeHistoryMessage] = []
        let activeMessageID = chat.isBusy ? chat.messages.last(where: { $0.role == .assistant })?.id : nil

        for msg in chat.messages where !msg.pendingNotice {
            let ts = ms(msg.createdAt ?? Date())
            if msg.role == .user {
                guard !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                expanded.append(BridgeHistoryMessage(
                    role: "user",
                    text: truncate(msg.text, limit: maxHistoryChars),
                    createdAtMs: ts
                ))
                continue
            }

            let isLiveMsg = (msg.id == activeMessageID)
            if !msg.sealedSegments.isEmpty {
                for (idx, seg) in msg.sealedSegments.enumerated() {
                    guard !seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    expanded.append(BridgeHistoryMessage(
                        role: "assistant",
                        text: truncate(seg, limit: maxHistoryChars),
                        createdAtMs: ts,
                        segmentId: isLiveMsg ? "\(msg.id.uuidString)#\(idx)" : nil
                    ))
                }
                let tail = liveSegmentTail(fullText: msg.text, sealedSegments: msg.sealedSegments)
                if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    expanded.append(BridgeHistoryMessage(
                        role: "assistant",
                        text: truncate(tail, limit: maxHistoryChars),
                        createdAtMs: ts,
                        segmentId: isLiveMsg ? "\(msg.id.uuidString)#\(msg.sealedSegments.count)" : nil
                    ))
                }
            } else if !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                expanded.append(BridgeHistoryMessage(
                    role: "assistant",
                    text: truncate(msg.text, limit: maxHistoryChars),
                    createdAtMs: ts,
                    segmentId: isLiveMsg ? "\(msg.id.uuidString)#0" : nil
                ))
            }
        }
        return Array(expanded.suffix(limit))
    }

    private static func phaseString(of phase: SessionPhase) -> String {
        switch phase {
        case .awaitingUser: return "awaitingUser"
        case .reconfiguring: return "reconfiguring"
        case .running: return "running"
        case .dormant: return "dormant"
        case .idle: return "idle"
        }
    }

    /// 锁屏摘要刻意脱敏，不暴露命令行、本机路径或私密正文。
    private static func lockSummary(for text: String?, phase: SessionPhase) -> String? {
        switch phase {
        case .awaitingUser: return "正在等待你确认"
        case .reconfiguring: return "正在切换模型配置"
        case .running: return text == nil ? "任务进行中" : "正在执行操作"
        case .dormant, .idle: return nil
        }
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

#if DEBUG
    func resetForTesting() {
        pendingApprovals.removeAll()
        pendingUserInputs.removeAll()
    }
#endif
}
