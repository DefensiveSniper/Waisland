import Foundation

extension AppServerBridge {
    // MARK: - 子线程(后台工作)事件

    /// 本线程派生的子智能体线程(spawn_agent)的生命周期事件。它们与本线程的 turn 流分开:
    /// 父轮结束后子线程仍在跑,事件没有 turn 可挂,改走会话级订阅。
    enum BackgroundEvent: Sendable {
        /// 子线程出现或起了新一轮。`turnID` 用于单独叫停它。
        case started(thread: String, title: String?, turnID: String?)
        /// 子线程的一步处理过程(同 id 重复推送 = 更新该步)。
        case step(thread: String, AgentStep)
        case progress(thread: String, text: String)
        case message(thread: String, text: String)
        case finished(thread: String)
        case stopped(thread: String)
        case failed(thread: String, message: String)
        case approval(thread: String, ApprovalRequest)
        case userInput(thread: String, UserInputRequest)
        /// 内核进程没了(重配置/休眠/退出):它派出的子线程随之消失。
        case processEnded
        /// 内核自己起了一轮(后台命令结束报告):岛按普通回复消费这条流。
        case kernelTurnStarted(AsyncStream<AgentEvent>)
        /// 转到后台的命令结束了:按 id 回填它原来那一步。
        case commandEnded(AgentStep)
        /// 结束报告被内核记进历史,但不在岛看着的回合里(计划模式下不起轮):挂到下一条回复上。
        case execReport(ExecReport)
    }

    /// 订阅子线程事件;流随订阅方取消而注销。
    func backgroundEvents() -> AsyncStream<BackgroundEvent> {
        AsyncStream { continuation in
            let key = UUID()
            withLock { backgroundListeners[key] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.withLock { _ = self.backgroundListeners.removeValue(forKey: key) }
            }
        }
    }

    @discardableResult
    func emitBackground(_ event: BackgroundEvent) -> Bool {
        let listeners = withLock { Array(backgroundListeners.values) }
        var delivered = false
        for listener in listeners {
            if case .enqueued = listener.yield(event) { delivered = true }
        }
        return delivered
    }

    /// 事件属于别的线程(= 本线程派生的子智能体)时返回其线程 id。本线程 id 未知时不判子线程。
    func childThread(in params: [String: Any]) -> String? {
        let eventThread = EventIdentity(params).thread
        guard let eventThread, !eventThread.isEmpty,
              let mine = withLock({ threadID ?? pendingResumeThreadID }), eventThread != mine
        else { return nil }
        return eventThread
    }

    /// 根线程与子线程共用：仅对真实 spawnAgent 派生的子/孙线程建立路由与活跃状态。
    func registerCollabSpawnChildren(in item: [String: Any], parentThread: String) {
        guard item["type"] as? String == "collabAgentToolCall",
              (item["tool"] as? String) == "spawnAgent",
              let receivers = item["receiverThreadIds"] as? [String], !receivers.isEmpty,
              let daemon = withLock({ attachedDaemon })
        else { return }
        let failed = (item["status"] as? String)?.lowercased() == "failed"
        guard !failed else { return }
        var sawEarlyTerminal = false
        for childID in receivers where !childID.isEmpty {
            daemon.registerChildThread(childID, parent: parentThread)
            let alreadyFinished = daemon.consumeEarlyTerminalThread(childID)
            withLock {
                if alreadyFinished {
                    finishedChildThreads.insert(childID)
                    activeChildThreads.remove(childID)
                    sawEarlyTerminal = true
                } else if !finishedChildThreads.contains(childID) {
                    activeChildThreads.insert(childID)
                }
            }
        }
        if sawEarlyTerminal { daemon.noteBridgeIdle() }
    }

    func handleChildThreadEvent(_ method: String, params: [String: Any], thread: String) {
        switch RPCMethod(rawValue: method) {
        case .threadStarted:
            withLock {
                finishedChildThreads.remove(thread)
                _ = activeChildThreads.insert(thread)
            }
            let info = params["thread"] as? [String: Any]
            let title = [(info?["name"] as? String), (info?["agentNickname"] as? String)]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            emitBackground(.started(thread: thread, title: title, turnID: nil))
        case .turnStarted:
            withLock {
                finishedChildThreads.remove(thread)
                _ = activeChildThreads.insert(thread)
            }
            let turnID = (params["turn"] as? [String: Any])?["id"] as? String
            if let turnID { withLock { childTurns[thread] = (turnID, turnPermission) } }
            emitBackground(.started(thread: thread, title: nil, turnID: turnID))
        case .itemStarted, .itemCompleted:
            guard let item = params["item"] as? [String: Any] else { break }
            registerCollabSpawnChildren(in: item, parentThread: thread)
            let completed = method == RPCMethod.itemCompleted.rawValue
            if !completed, let s = Self.statusText(forItem: item) {
                emitBackground(.progress(thread: thread, text: s))
            }
            if let step = Self.stepSnapshot(forItem: item, completed: completed) {
                emitBackground(.step(thread: thread, step))
            }
            if completed, item["type"] as? String == "agentMessage",
               let text = item["text"] as? String,
               !AgentTurnTextAssembler.isEllipsisPlaceholder(text) {
                emitBackground(.message(thread: thread, text: text))
            }
        case .turnCompleted:
            let turn = params["turn"] as? [String: Any]
            let daemon = withLock { () -> SharedAppServerDaemon? in
                if let current = childTurns[thread]?.id, let ended = turn?["id"] as? String,
                   current != ended { return nil }
                guard finishedChildThreads.insert(thread).inserted else { return nil }
                childTurns[thread] = nil
                activeChildThreads.remove(thread)
                return attachedDaemon
            }
            guard let daemon else { return }
            switch TurnTermination(params) {
            case .interrupted: emitBackground(.stopped(thread: thread))
            case .failed(let message): emitBackground(.failed(thread: thread, message: message))
            case .completed: emitBackground(.finished(thread: thread))
            }
            daemon.noteBridgeIdle()
        case .threadClosed:
            let (daemon, active) = withLock {
                childTurns[thread] = nil
                finishedChildThreads.insert(thread)
                return (attachedDaemon, activeChildThreads.remove(thread) != nil)
            }
            if active { emitBackground(.stopped(thread: thread)) }
            daemon?.noteBridgeIdle()
        default:
            break
        }
    }

    /// 先分流跨回合的命令结果和内核自启回合，再过滤过期事件。
    func routeBackgroundExec(_ method: String, params: [String: Any],
                                     turnID: String?, stale: Bool) -> Bool {
        switch RPCMethod(rawValue: method) {
        case .itemStarted, .itemCompleted:
            guard let item = params["item"] as? [String: Any],
                  item["type"] as? String == "commandExecution",
                  let itemID = item["id"] as? String else { return false }
            if method == RPCMethod.itemStarted.rawValue {
                if !stale, (item["processId"] as? String)?.isEmpty == false {
                    withLock { _ = openCommandIDs.insert(itemID) }
                }
                return false
            }
            let detached = withLock { () -> Bool in
                guard openCommandIDs.remove(itemID) != nil else { return false }
                return stale || activeTurn == nil
            }
            withLock { attachedDaemon }?.noteBridgeIdle()
            guard detached else { return false }
            if var step = Self.stepSnapshot(forItem: item, completed: true) {
                step.parentID = parentCallID(forNested: itemID, completed: true)
                emitBackground(.commandEnded(step))
            }
            return true
        case .rawResponseItemCompleted:
            // 原始 item 一律不进回合流(模型输出已有 item/* 系通知),这里只认结束报告。
            guard let report = Self.execReport(inRawItem: params["item"]) else { return true }
            let turn = withLock { () -> AsyncStream<AgentEvent>.Continuation? in
                guard !stale, let turn = activeTurn else { return nil }
                if let turnID, let current = activeTurnID, current != turnID { return nil }
                return turn
            }
            if let turn { turn.yield(.execReport(report)) } else { emitBackground(.execReport(report)) }
            return true
        case .turnStarted:
            guard let turnID, let stream = adoptKernelTurn(turnID) else { return false }
            emitBackground(.kernelTurnStarted(stream))
            return true
        default:
            return false
        }
    }

    /// 记下被中断的后台命令,下一轮开头告诉模型。
    func noteInterruptedBackground(_ labels: [String]) {
        guard !labels.isEmpty else { return }
        let list = labels.map { "- " + String($0.prefix(160)) }.joined(separator: "\n")
        let note = "上次内核进程结束时，这些后台命令还在跑，已经被中断，不会再有结果报告：\n\(list)"
        withLock { interruptedBackgroundNote = note }
    }

    /// 停一条后台命令(用户在界面上停的):内核停掉进程,结束时给模型报 `stopped`。
    func stopBackgroundTerminal(processID: String, thread threadID: String) async throws {
        guard !processID.isEmpty, !threadID.isEmpty,
              withLock({ self.threadID == threadID && attachedDaemon != nil }) else {
            throw AppServerError.rpc("命令所属线程已释放")
        }
        _ = try await request(.threadBackgroundTerminalsStop,
                              ["threadId": threadID, "processId": processID])
    }

    /// 内核自己起的一轮:岛这时没有在起的回合、没有在跑的回合、也没有手动压缩。
    /// 建一条回复流并把它记成活动轮,之后的事件照常流进来,停止按钮照常中断它。
    private func adoptKernelTurn(_ turnID: String) -> AsyncStream<AgentEvent>? {
        var continuation: AsyncStream<AgentEvent>.Continuation?
        let stream = AsyncStream<AgentEvent> { continuation = $0 }
        guard let continuation else { return nil }
        let adopted = withLock { () -> String? in
            guard activeTurn == nil, startingTurn == nil, manualCompaction == nil,
                  !endedTurnIDs.contains(turnID), let threadID else { return nil }
            activeTurn = continuation
            activeTurnID = turnID
            turnTextAssembler = AgentTurnTextAssembler()
            fileChangeBodies.removeAll()
            readOnlyTurn = false
            profileCommitPending = false
            return threadID
        }
        guard let threadID = adopted else { return nil }
        continuation.yield(.turnStarted(threadID: threadID, turnID: turnID))
        return stream
    }

    /// rawResponseItem 里的结束报告:内核注入的那条用户消息。
    static func execReport(inRawItem raw: Any?) -> ExecReport? {
        guard let item = raw as? [String: Any], item["type"] as? String == "message",
              item["role"] as? String == "user",
              let content = item["content"] as? [[String: Any]] else { return nil }
        for part in content {
            if let text = part["text"] as? String, let report = ExecReport(text: text) { return report }
        }
        return nil
    }
}
