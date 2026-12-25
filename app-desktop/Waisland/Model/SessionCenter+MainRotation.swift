import Foundation

/// 主会话静置轮换:主会话不再一条线程一直用下去。用户满 6 小时没说话、主会话也闲着,就在旧线程里
/// 跑一轮静默收尾(写共享记忆、写交接),然后换一条新线程,新线程的第一轮就是这份交接。
/// 会话区照旧连续显示,旧线程的记录接在上面(时间分隔自然隔开)。
///
/// 这样每条主会话线程有头有尾:内核的记忆抽取(Phase 1)按「一条线程一场会话」整条读、整条抽,
/// 任务层按 3 小时间隔切任务,6 小时的门槛不会把一个任务切成两半。
/// 投递不受影响:岛内通知、工单与定时任务的汇报都投给主会话这个对象,不认线程 id。
@MainActor
extension SessionCenter {

    /// 用户多久没说话就换线程(与后台记忆抽取的闲置门槛一致)。
    static let mainRotateIdle: TimeInterval = 6 * 3600
    /// 收尾或交接失败后隔多久再试。
    static let mainRotateRetry: TimeInterval = 30 * 60
    /// 启动时会话区最多接回几条换下来的旧线程。
    static let mainHistoryShown = 30
    /// rollout 超过这么大的线程不交给内核整条抽取:整条读进来要截掉中间,一次请求也跑不完。
    static let memoryExtractMaxBytes = 16 << 20

    /// 分钟表驱动:该换就收尾并换线程;换完还没投出去的交接接着投。
    func rotateMainIfIdle(now: Date = Date()) {
        guard DisplayWake.isAwake else { return }   // 合盖时的短暂唤醒里不发请求,开盖后下一分钟再换
        let main = mainChat
        guard !schedulingPaused, !mainContextInFlight, main.isIdle, !main.isDormant, !main.hasRunningBackgroundWork else { return }
        guard BrowserTools.panel?.roll.waits.values.contains(where: { $0.chat == main.id }) != true else { return }
        if finishPendingMainRotation() { return }
        // 交接还没被一轮收下:等用户开口(或下一条通知轮)带过去,不再换线程
        if MainThreadHistory.pendingHandoff != nil { deliverMainHandoff(); return }
        guard pendingMainNotices.isEmpty, now >= MainThreadHistory.retryAt,
              let thread = main.threadID,
              let lastUser = main.messages.last(where: { $0.role == .user })?.createdAt,
              lastUser > MainThreadHistory.rotatedAt,
              now.timeIntervalSince(lastUser) >= Self.mainRotateIdle,
              now.timeIntervalSince(main.lastActivityAt) >= 10 * 60 else { return }
        let notice = main.memoryEnabled ? Self.mainRotateNotice : Self.mainRotateHandoffOnlyNotice
        runAgentTurn(on: main, userBubble: "主会话静置后换新线程，先收尾",
                     agentInput: [.text(notice)], islandNotice: true) { text, error in
            // 交接写在这一轮最后一段正文里。被停下时没有正文、没有报错:和出错一样算没收尾成功,过一会儿再试。
            let handoff = text.lastSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard error == nil, !handoff.isEmpty else {
                MainThreadHistory.retryAt = Date().addingTimeInterval(Self.mainRotateRetry)
                return
            }
            main.pendingRotation = (thread, handoff)
        }
    }

    /// 收尾轮结束后重新检查线程和后台工作，交接在下次起轮时注入。
    /// 返回是否起了新的一轮。
    func finishPendingMainRotation() -> Bool {
        let main = mainChat
        guard let rotation = main.pendingRotation else { return false }
        guard !schedulingPaused, !mainContextInFlight, main.isIdle, !main.hasRunningBackgroundWork, main.pendingKernelTurns.isEmpty else { return false }
        main.pendingRotation = nil
        guard main.threadID == rotation.thread else { return false }
        finishMainRotation(from: rotation.thread, handoff: rotation.handoff)
        return main.isBusy
    }

    /// 换线程:旧线程记进历史,桥上忘掉线程 id(进程不动),下一轮新开线程;交接马上投进去。
    private func finishMainRotation(from thread: String, handoff: String) {
        let main = mainChat
        MainThreadHistory.append(thread)
        MainThreadHistory.rotatedAt = Date()
        MainThreadHistory.pendingHandoff = handoff
        main.agent.reset()
        main.memoryEnabled = true
        main.agent.syncMemoryModeState(enabled: true)
        UserDefaults.standard.removeObject(forKey: SettingsKeys.mainThreadID)
        main.expectsNewThread = true
        main.compactionMessageID = nil
        main.contextTokens = 0
        retireOversizedFromExtraction(thread)
        deliverMainHandoff()
    }

    /// 交接不另起一轮:交给桥,主会话下一次 turn/start 作为开发者消息带上;那一轮正常结束才算交到。
    func deliverMainHandoff() {
        guard let handoff = MainThreadHistory.pendingHandoff,
              let bridge = mainChat.agent as? AppServerBridge else { return }
        if mainChat.threadID == nil { mainChat.expectsNewThread = true }   // 新线程是预期内的
        bridge.setPendingHandoff(Self.mainHandoffNotice(handoff, previous: MainThreadHistory.ids.last))
    }

    /// 主会话一轮正常结束:带着的交接已经进了新线程的历史。
    func mainTurnDidSucceed() {
        guard MainThreadHistory.pendingHandoff != nil else { return }
        MainThreadHistory.pendingHandoff = nil
        mainChat.expectsNewThread = false
        (mainChat.agent as? AppServerBridge)?.setPendingHandoff(nil)
    }

    /// 太大的旧线程(轮换上线前一直用着的那条)关掉内核的整条抽取,免得后台抽取反复发一份跑不完、
    /// 掐掉中间的请求。轮换与手动重置换下线程时都调。
    func retireOversizedFromExtraction(_ thread: String) {
        guard let bridge = mainChat.agent as? AppServerBridge else { return }
        Task {
            let size = await Task.detached(priority: .utility) { () -> Int in
                guard let url = SessionLookup.summary(forThread: thread)?.fileURL,
                      let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
                return (attrs[.size] as? NSNumber)?.intValue ?? 0
            }.value
            guard size > Self.memoryExtractMaxBytes else { return }
            do { try await bridge.setMemoryMode(thread: thread, enabled: false) } catch {
                NSLog("WAI main rotation: disable memory extraction for \(thread) failed: \(error)")
            }
        }
    }

    /// 启动时:换下来的旧线程按从近到远补到会话区最前面。`shown` 是已经显示的那条。
    func prependMainHistory(into chat: ChatSession, before shown: String) async {
        let ids = MainThreadHistory.ids
        let older = ids.firstIndex(of: shown).map { Array(ids[..<$0]) } ?? ids
        for id in older.suffix(Self.mainHistoryShown).reversed() {
            let messages = await Task.detached(priority: .utility) { () -> [SessionMessage] in
                guard let url = SessionLookup.summary(forThread: id)?.fileURL else { return [] }
                return SessionStore.transcript(of: url)
            }.value
            guard !messages.isEmpty else { continue }
            chat.transcript.prepend(Self.rebuildTranscript(messages))
        }
    }

    static let mainRotateNotice = """
        <island_notice kind="main_rotate" body="hidden">
        主会话已经静置了一段时间，岛要换一条新线程接着用，这条线程里的对话不会带过去。这是岛发起的后台收尾，\
        不是用户发言。按顺序做：
        1. 共享记忆：这条线程里跨聊天都适用、而且还没记过的东西，用 remember 写进共享记忆——用户的偏好与边界\
        （preference / communication）、长期在做的事与常用工具（context / tool）、用户拍板的决定与原因（decision）、\
        用户身边的人（person）。只记稳定的，不记一次性的任务细节；已经记过但有变化的，用同一个 key 再写一次。
        2. 交接：写给新线程里的自己看，只写接着聊需要知道的：还没做完的事和做到哪一步、在等回音的工单与定时任务、\
        用户最近在聊的话题和已经定下的结论。每条一行，最多 15 行；没有就不写。
        交接写在这一轮的最后一段正文里，只写交接，不写别的话。这一轮的正文用户看不到，不要调用 tell_user。
        </island_notice>
        """

    static let mainRotateHandoffOnlyNotice = """
        <island_notice kind="main_rotate" body="hidden">
        主会话已经静置了一段时间，岛要换一条新线程接着用，这条线程里的对话不会带过去。这是岛发起的后台收尾，\
        不是用户发言。本线程已关闭记忆生成，不要调用 remember 或写入共享记忆；只写交接给新线程里的自己看：\
        还没做完的事和做到哪一步、在等回音的工单与定时任务、用户最近在聊的话题和已经定下的结论。每条一行，\
        最多 15 行；没有就不写。交接写在这一轮的最后一段正文里，只写交接，不写别的话。这一轮的正文用户看不到，不要调用 tell_user。
        </island_notice>
        """

    static func mainHandoffNotice(_ handoff: String, previous: String?) -> String {
        let body = handoff.isEmpty ? "上一条线程收尾时没有留下要接着做的事。" : "上一条线程收尾时留下的交接：\n\(handoff)"
        let source = previous.map { "要翻上一条线程的原话，用 read_sidechat 读 id \($0)。" } ?? ""
        return """
            <main_handoff>
            主会话静置了一段时间，从这里起换了一条新线程，之前的对话不在你的上下文里。\(body)
            关于用户的共享记忆照常在上下文里。\(source)
            这是岛交给你的上下文，不是用户发言。
            </main_handoff>
            """
    }
}

/// 主会话轮换的持久状态(UserDefaults)。
enum MainThreadHistory {
    /// 换下来的旧线程,旧 → 新。只留最近 200 条。
    static var ids: [String] {
        UserDefaults.standard.stringArray(forKey: SettingsKeys.mainThreadHistory) ?? []
    }

    static func append(_ id: String) {
        var list = ids.filter { $0 != id }
        list.append(id)
        UserDefaults.standard.set(Array(list.suffix(200)), forKey: SettingsKeys.mainThreadHistory)
    }

    /// 重置主会话时:旧线程交还会话列表,交接作废。
    static func clear() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: SettingsKeys.mainThreadHistory)
        defaults.removeObject(forKey: SettingsKeys.mainHandoff)
        defaults.removeObject(forKey: SettingsKeys.mainRotateRetryAt)
    }

    static var rotatedAt: Date {
        get { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: SettingsKeys.mainRotatedAt)) }
        set { UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: SettingsKeys.mainRotatedAt) }
    }

    static var retryAt: Date {
        get { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: SettingsKeys.mainRotateRetryAt)) }
        set { UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: SettingsKeys.mainRotateRetryAt) }
    }

    static var pendingHandoff: String? {
        get { UserDefaults.standard.string(forKey: SettingsKeys.mainHandoff) }
        set {
            if let newValue { UserDefaults.standard.set(newValue, forKey: SettingsKeys.mainHandoff) }
            else { UserDefaults.standard.removeObject(forKey: SettingsKeys.mainHandoff) }
        }
    }
}
