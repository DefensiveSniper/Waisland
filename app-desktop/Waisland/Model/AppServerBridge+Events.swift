import Foundation

extension AppServerBridge {
    func handleNotification(_ method: String, params: [String: Any]) {
        Self.logEvent(method, params)

        // Token accounting arrives independently of the streamed turn — record it
        // even when no UI turn is active (e.g. a tail update after completion).
        if method == RPCMethod.threadTokenUsageUpdated.rawValue { recordContextUsage(params); return }
        // 子智能体线程的事件不属于本线程的 turn 流,分流到会话级后台通道。
        if let child = childThread(in: params) {
            handleChildThreadEvent(method, params: params, thread: child)
            return
        }

        // 回合 ID 返回前只检查已结束的回合，避免误丢首批事件。
        let eventTurnID = EventIdentity(params).turn
        let stale = eventTurnID.map { id in
            withLock { endedTurnIDs.contains(id) || (activeTurnID != nil && activeTurnID != id) }
        } ?? false

        // 后台命令与内核自起的回合:这几类事件可能不属于岛正看着的那一轮,要在旧回合过滤之前分流。
        if routeBackgroundExec(method, params: params, turnID: eventTurnID, stale: stale) { return }
        if stale { return }

        // 手动压缩没有 activeTurn，必须在普通回复 guard 之前消费；自动压缩则转成
        // AgentEvent 进入当前回答流，让两条路径共用同一套 UI 生命周期。
        if handleCompactionNotification(method, params: params) { return }

        let turn = withLock { activeTurn }
        guard let turn else { return }
        handleTurnEvent(method, params: params, eventTurnID: eventTurnID, turn: turn)
    }

    private func handleTurnEvent(_ method: String, params: [String: Any], eventTurnID: String?,
                                 turn: AsyncStream<AgentEvent>.Continuation) {
        switch RPCMethod(rawValue: method) {
        case .itemAgentMessageDelta:
            guard let delta = AgentDelta(params) else { break }
            let update = withLock { turnTextAssembler.appendDelta(delta.text, itemID: delta.itemID) }
            Self.yieldTextUpdate(update, to: turn)
        case .itemStarted:
            if let item = params["item"] as? [String: Any] {
                if let owner = withLock({ threadID }) {
                    registerCollabSpawnChildren(in: item, parentThread: owner)
                }
                // fileChange 审批的 params 里没有改动明细,只有 itemId;而内核请审批前
                // 必先发出本 item(begin 早于 run),这里存下正文供审批卡按 id 回查。
                if item["type"] as? String == "fileChange", let itemID = item["id"] as? String,
                   let body = Self.fileChangeApprovalBody(item["changes"] as? [[String: Any]] ?? []) {
                    withLock { fileChangeBodies[itemID] = body }
                }
                if !Self.isTellUser(item), let s = Self.statusText(forItem: item) { turn.yield(.status(s)) }
                // 工具类 item 同时喂给处理过程列表(状态行与步骤行来自同一事件,两个消费面)。
                if var step = Self.stepSnapshot(forItem: item, completed: false) {
                    step.parentID = parentCallID(forNested: step.id)
                    turn.yield(.step(step))
                }
            }
        case .itemCompleted:
            // 检索来源入表:正文引用只带 URL,站点标题只有这一处能拿到。必须在正文
            // 渲染前落表,否则首次 hover 查不到——completed 先于 agentMessage 到达。
            if let item = params["item"] as? [String: Any],
               item["type"] as? String == "webSearch" {
                Self.recordCitationSources(item)
            }
            // 图像类事件在完成时提供可内联显示的文件位置。
            if let item = params["item"] as? [String: Any],
               let type = item["type"] as? String {
                if let owner = withLock({ threadID }) {
                    registerCollabSpawnChildren(in: item, parentThread: owner)
                }
                // 完成快照带终态(done/failed)与失败原因,覆盖 started 时的 running 行。
                if let step = Self.stepSnapshot(forItem: item, completed: true) {
                    publishCompletedStep(step, to: turn)
                } else if let id = item["id"] as? String {
                    _ = parentCallID(forNested: id, completed: true)
                }
                let objects = Self.panelObjects(item)
                if !objects.isEmpty { turn.yield(.panelObjects(objects)) }
                if let text = Self.tellUserText(item) { turn.yield(.tellUser(text)) }
                switch type {
                case "userMessage":
                    // 内核记进历史的用户输入:本轮首条,或下一次模型请求前被吸走的插话 → 岛据此交接流式目标。
                    // 本轮带的画像同步也在这时才算送到。
                    withLock {
                        guard profileCommitPending else { return }
                        profileCommitPending = false
                        guard let to = profileCommitTo else { return }
                        profileSyncedSeq = max(profileSyncedSeq, to)
                        profileSyncIncludesOwn = false
                    }
                    let text = ((item["content"] as? [[String: Any]]) ?? [])
                        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                        .joined(separator: "\n")
                    turn.yield(.userMessage(text))
                case "imageGeneration":
                    if let path = Self.imagePath(from: item) { turn.yield(.image(path)) }
                case "imageView":
                    if let path = Self.imagePath(from: item, key: "path") { turn.yield(.image(path)) }
                case "agentMessage":
                    guard let itemID = item["id"] as? String,
                          let text = item["text"] as? String else { break }
                    let update = withLock { turnTextAssembler.complete(itemID: itemID, text: text) }
                    Self.yieldTextUpdate(update, to: turn)
                    // 正文段封板。被隐藏的省略号占位段不封板,
                    // 保证「封板序列 joined == 合并正文前缀」的渲染契约成立。
                    if !AgentTurnTextAssembler.isEllipsisPlaceholder(text) {
                        turn.yield(.segmentSealed(text))
                    }
                default:
                    break
                }
            }
        case .turnCompleted:
            // 先撤销本轮的工具授权，再让消费方收到结束事件。
            let daemon = withLock { () -> SharedAppServerDaemon? in
                profileCommitPending = false
                if let id = eventTurnID ?? activeTurnID {
                    recordEndedTurnLocked(id)
                }
                activeTurn = nil
                activeTurnID = nil
                startingTurn = nil
                return attachedDaemon
            }
            let termination = TurnTermination(params)
            switch termination {
            case .failed(let message): turn.yield(.error(message))
            case .interrupted: turn.yield(.interrupted)
            case .completed:
                DispatchQueue.global(qos: .utility).async { AXWakeStore.sync() }
            }
            if termination != .interrupted { turn.yield(.done) }
            turn.finish()
            daemon?.noteBridgeIdle()
        case .error:
            // 模型与工具的回合级错误必须传到回复流。
            let errObj = params["error"] as? [String: Any]
            let message = (errObj?["message"] as? String) ?? "出错了"
            if params["willRetry"] as? Bool == true {
                turn.yield(.status("出错重试中…"))       // transient; the turn continues
            } else {
                let details = errObj?["additionalDetails"] as? String
                turn.yield(.error(details.map { "\(message)\n\($0)" } ?? message))
            }
        default:
            break   // item/completed, hooks, raw-response items … (logged above, not surfaced)
        }
    }

    /// 识别 app-server 的 contextCompaction 生命周期，并路由到手动或自动压缩订阅。
    /// 返回 true 表示该通知已完整消费，调用方不应再按普通 turn/item 处理。
    private func handleCompactionNotification(_ method: String, params: [String: Any]) -> Bool {
        switch RPCMethod(rawValue: method) {
        case .turnStarted:
            let hasManualCompaction = withLock { manualCompaction != nil }
            guard hasManualCompaction,
                  let turnID = (params["turn"] as? [String: Any])?["id"] as? String else {
                return false
            }
            withLock { activeTurnID = turnID }
            return false

        case .itemStarted, .itemCompleted:
            guard let item = params["item"] as? [String: Any],
                  item["type"] as? String == "contextCompaction" else { return false }
            if method == RPCMethod.itemStarted.rawValue {
                let summarySeq = summaryBaseline()
                withLock {
                    compactionInProgress = true
                    compactionSummarySeq = summarySeq
                }
                _ = emitCompactionEvent(.started, terminal: false)
            } else {
                // 压缩丢掉了历史里的同步消息,内核重新注入了当时的摘要:从开始压缩时的序号起重发之后的变化。
                withLock {
                    profileBaseSeq = compactionSummarySeq
                    profileSyncedSeq = compactionSummarySeq ?? 0
                    profileSyncIncludesOwn = true
                    profileCommitPending = false   // 这一轮带的同步可能被压缩掉了,下一轮从基线重发
                }
                // 手动压缩独占回合，最终结果由回合状态决定。自动压缩在当前回复中完成。
                if !withLock({ manualCompaction != nil }) {
                    _ = emitCompactionEvent(.completed, terminal: true)
                }
            }
            return true

        case .error:
            guard params["willRetry"] as? Bool != true else { return false }
            let hasCompaction = withLock { compactionInProgress || manualCompaction != nil }
            guard hasCompaction else { return false }
            let routedToManual = emitCompactionEvent(
                .failed(Self.compactionFailureMessage(params: params)),
                terminal: true
            )
            return routedToManual

        case .turnCompleted:
            guard withLock({ compactionInProgress || manualCompaction != nil }) else { return false }
            let event: CompactionEvent
            switch TurnTermination(params) {
            case .failed(let message): event = .failed(message)
            case .interrupted: event = .failed("压缩已中断")
            case .completed: event = .completed
            }
            return emitCompactionEvent(event, terminal: true)

        default:
            return false
        }
    }

    /// 把压缩事件发给手动 `/compact` 流；没有手动订阅时转发给当前自动回答流。
    /// 终态会原子清理压缩状态，确保后续普通错误不会被重复标成压缩失败。
    @discardableResult
    private func emitCompactionEvent(_ event: CompactionEvent, terminal: Bool) -> Bool {
        let (manual, turn): (AsyncStream<CompactionEvent>.Continuation?,
                             AsyncStream<AgentEvent>.Continuation?) = withLock {
            let turn = activeTurn
            guard terminal else { return (manualCompaction?.continuation, turn) }
            let manual = takeCompactionLocked()
            if manual != nil {
                if let id = activeTurnID { recordEndedTurnLocked(id) }
                activeTurnID = nil
            }
            return (manual, turn)
        }
        if let manual {
            manual.yield(event)
            if terminal {
                manual.finish()
                withLock { attachedDaemon }?.noteBridgeIdle()
            }
            return true
        }
        turn?.yield(.compaction(event))
        return false
    }

    private static func compactionFailureMessage(params: [String: Any]) -> String {
        let error = params["error"] as? [String: Any]
        return (error?["additionalDetails"] as? String)
            ?? (error?["message"] as? String)
            ?? "压缩任务失败"
    }

    // MARK: - Context usage

    /// `thread/tokenUsage/updated`:只取本线程上一请求的占用 ≈ 当前上下文大小,
    /// 岛据此在内核压缩(九成)之前先做记忆 flush。
    private func recordContextUsage(_ params: [String: Any]) {
        guard let usage = ContextUsage(params) else { return }
        let turn = withLock { usage.threadID == threadID ? activeTurn : nil }
        turn?.yield(.contextUsage(active: usage.active, window: usage.window))
    }

    /// 把纯模型组装器的文本更新映射为对 UI 的流事件。
    private static func yieldTextUpdate(
        _ update: AgentTurnTextAssembler.Update?,
        to turn: AsyncStream<AgentEvent>.Continuation
    ) {
        switch update {
        case .append(let text): turn.yield(.token(text))
        case .replace(let text): turn.yield(.replaceText(text))
        case nil: break
        }
    }

    // MARK: - Event tracing (diagnostics)

    private static let debugEvents = ProcessInfo.processInfo.environment["WAI_DEBUG_EVENTS"] != nil

    /// 调试日志只记录通知方法和步骤摘要。
    private static func logEvent(_ method: String, _ params: [String: Any]) {
        guard debugEvents else { return }
        var detail = ""
        if let item = params["item"] as? [String: Any] {
            let type = item["type"] as? String ?? "?"
            detail = " item=\(type)"
            if let tool = item["tool"] as? String { detail += " tool=\(tool)" }
            if let status = item["status"] as? String { detail += " status=\(status)" }
        }
        guard let data = "\(method)\(detail)\n".data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: "/tmp/wai-events.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data); _ = try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
