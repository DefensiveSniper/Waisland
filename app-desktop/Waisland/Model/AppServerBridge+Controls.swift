import Foundation

extension AppServerBridge {
    // MARK: - 控制面操作（「/」指令面板）
    // 都用现成的 app-server 方法；需要线程的操作先确保线程存在，没有则报错（而非静默）。

    /// 确保已启动且有活动线程，返回 threadId（无则抛错，让 UI 提示"没有会话"）。
    private func requireThread() async throws -> String {
        try await ensureStarted()
        try? await awaitResume()   // 同 ensureThread：等后台恢复，失败则由下面这次重试兜底
        if let pendingResume = withLock({ pendingResumeThreadID }) {
            try await resumeThread(id: pendingResume)
        }
        let tid = withLock { threadID }
        guard let tid, !tid.isEmpty else { throw AppServerError.rpc("当前没有活动会话") }
        return tid
    }

    /// 启动手动压缩前先注册事件流，避免 app-server 在 RPC 响应前发出的 started 通知丢失。
    func compactThread() async throws -> AsyncStream<CompactionEvent> {
        let threadID = try await requireThread()
        let streamPair = AsyncStream<CompactionEvent>.makeStream()
        let subscriptionID = UUID()
        let registered = withLock { () -> Bool in
            guard manualCompaction == nil else { return false }
            manualCompaction = (subscriptionID, streamPair.continuation)
            return true
        }
        guard registered else { throw AppServerError.rpc("上下文压缩任务已在进行中") }

        do {
            _ = try await request(.threadCompactStart, ["threadId": threadID])
            return streamPair.stream
        } catch {
            let continuation = withLock { () -> AsyncStream<CompactionEvent>.Continuation? in
                guard manualCompaction?.id == subscriptionID else { return nil }
                let continuation = manualCompaction?.continuation
                manualCompaction = nil
                compactionInProgress = false
                return continuation
            }
            continuation?.finish()
            throw error
        }
    }

    @discardableResult func forkThread() async throws -> (sourceID: String, rollout: URL)? {
        let tid = try await requireThread()
        let (epoch, cfg, mode, daemon) = withLock { (threadEpoch, config, permissionMode, attachedDaemon) }
        let params = threadParameters(cfg, mode: mode, threadID: tid)
        let result = try await request(.threadFork, params)
        // 复刻出新线程 → 把后续对话切到副本上继续，并卸载旧线程避免共享进程残留订阅。
        if let newID = (result["thread"] as? [String: Any])?["id"] as? String, !newID.isEmpty {
            let switched = withLock { () -> Bool in
                guard threadEpoch == epoch else { return false }
                threadID = newID
                pendingResumeThreadID = nil
                appliedPermissionMode = mode
                childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
                finishedChildThreads.removeAll()
                return true
            }
            if switched {
                daemon?.releaseThread(tid, for: self)
                daemon?.registerThread(newID, for: self)
                daemon?.noteBridgeIdle()
                return ((result["thread"] as? [String: Any])?["path"] as? String).map { (tid, URL(fileURLWithPath: $0)) }
            } else {
                daemon?.releaseThread(newID, for: self)
            }
        }
        throw AppServerError.rpc("会话复刻未完成")
    }

    /// 分身复制配置和画像水位，原侧聊休眠后仍能独立完成整理。
    func wrapupFork(of thread: String, title: String) -> AgentBridge? {
        var cfg = configSnapshot()
        cfg.permission = withLock { permissionMode }
        let fork = AppServerBridge(config: cfg)
        let (key, lane, instructions, base, synced, round, includesOwn, wasPlan) = withLock {
            (sessionKey, sessionRole, developerInstructions, profileBaseSeq, profileSyncedSeq,
             profileSyncRound, profileSyncIncludesOwn, lastTurnWasPlan)
        }
        fork.withLock {
            fork.sessionKey = key
            fork.sessionRole = lane
            fork.developerInstructions = instructions
            fork.profileBaseSeq = base
            fork.profileSyncedSeq = synced
            fork.profileSyncRound = round
            fork.profileSyncIncludesOwn = includesOwn
            fork.lastTurnWasPlan = wasPlan
            fork.wrapupOf = (thread, title)
        }
        return fork
    }

    /// `ephemeral`:不写会话文件、不进线程表,列表、搜索与记忆抽取都看不到它。
    func startWrapupThread(from source: String) async throws {
        if let daemon = withLock({ attachedDaemon }) {
            try await daemon.awaitPendingUnload(for: source)
        }
        let (mode, cfg) = withLock { (permissionMode, config) }
        let params = threadParameters(cfg, mode: mode, threadID: source, ephemeral: true)
        let epoch = withLock { threadEpoch }
        let result = try await request(.threadFork, params)
        let tid = (result["thread"] as? [String: Any])?["id"] as? String
        let daemon = try withLock { () -> SharedAppServerDaemon? in
            guard threadEpoch == epoch else { throw AppServerError.rpc("会话已重置") }
            threadID = tid
            appliedPermissionMode = mode
            return attachedDaemon
        }
        if let tid { daemon?.registerThread(tid, for: self) }
    }

    func endProcess() { shutdown() }

    /// 给任意一条线程改名(没加载的、只在盘上的也行):侧边栏给关掉的侧聊改名走这里
    func renameThread(id: String, to name: String) async throws {
        try await ensureStarted()
        _ = try await request(.threadNameSet, ["threadId": id, "name": name])
    }

    /// 只把一条开发者消息记进当前线程的历史,不起轮(`thread/inject_items`)。没有线程时抛错。
    func injectDeveloperNote(_ text: String) async throws {
        let tid = try await requireThread()
        let item: [String: Any] = [
            "type": "message", "role": "developer",
            "content": [["type": "input_text", "text": text]],
        ]
        _ = try await request(.threadInjectItems, ["threadId": tid, "items": [item]])
    }

    func renameThread(_ name: String) async throws {
        _ = try await request(.threadNameSet, ["threadId": try await requireThread(), "name": name])
    }

    /// 内核撤完(上下文与 rollout 里记一笔 thread_rolled_back)才回响应
    func rollbackTurns(_ count: Int) async throws {
        _ = try await request(.threadRollback, ["threadId": try await requireThread(), "numTurns": count])
        // 撤掉的轮里可能有已送到的同步和自己写的记忆:从基线重发,多发一次无妨。
        withLock {
            profileSyncedSeq = profileBaseSeq ?? 0
            profileSyncIncludesOwn = true
            profileCommitPending = false
        }
    }

    func setGoal(_ objective: String) async throws {
        _ = try await request(.threadGoalSet, ["threadId": try await requireThread(), "objective": objective])
    }

    func clearGoal() async throws {
        _ = try await request(.threadGoalClear, ["threadId": try await requireThread()])
    }

    func currentGoal() async throws -> String? {
        let result = try await request(.threadGoalGet, ["threadId": try await requireThread()])
        let objective = (result["goal"] as? [String: Any])?["objective"] as? String
        return (objective?.isEmpty == false) ? objective : nil
    }

    func syncMemoryModeState(enabled: Bool) {
        withLock { memoryEnabled = enabled }
    }

    func setMemoryMode(enabled: Bool) async throws {
        try? await awaitResume()
        // 尚无线程时先记在本地，首轮 thread/start 直接带 generate_memories=false，隐私会话不必先发一轮再关。
        let hasThread = withLock { threadID != nil || pendingResumeThreadID != nil }
        guard hasThread else {
            withLock { memoryEnabled = enabled }
            return
        }
        _ = try await request(.threadMemoryModeSet,
                              ["threadId": try await requireThread(),
                               "mode": enabled ? "enabled" : "disabled"])  // ThreadMemoryMode = 小写
        withLock { memoryEnabled = enabled }
    }

    /// 改别的线程的记忆抽取开关(不用加载那条线程,内核直接改线程元数据)。
    func setMemoryMode(thread id: String, enabled: Bool) async throws {
        try await ensureStarted()
        _ = try await request(.threadMemoryModeSet, ["threadId": id, "mode": enabled ? "enabled" : "disabled"])
    }

    private func mcpServerStatusParams() -> [String: Any] {
        if let tid = withLock({ threadID }), !tid.isEmpty {
            return ["threadId": tid]
        }
        return [:]
    }

    func listMcpTools() async throws -> String {
        try await ensureStarted()
        let result = try await request(.mcpServerStatusList, mcpServerStatusParams())
        let data = (result["data"] as? [[String: Any]]) ?? []
        guard !data.isEmpty else { return "未配置任何 MCP 服务器。" }
        var lines: [String] = []
        for server in data {
            let name = (server["name"] as? String) ?? "?"
            let tools = ((server["tools"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
            lines.append("• \(name)（\(tools.count) 个工具）")
            for t in tools.prefix(20) { lines.append("    – \(t)") }
            if tools.count > 20 { lines.append("    … 其余 \(tools.count - 20) 个") }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 扩展管理（设置 ▸ 扩展 标签页）

    /// 查询 MCP 服务器及其连接状态（mcpServerStatus/list）。返回结构化数据。
    /// 响应结构：{ data: [McpServerStatus] }，每个含 name/serverInfo/tools/authStatus。
    func listExtensionsMcpServers() async throws -> [[String: Any]] {
        try await ensureStarted()
        let result = try await request(.mcpServerStatusList, mcpServerStatusParams())
        let data = (result["data"] as? [[String: Any]]) ?? []
        // 把 tools HashMap 的 key 数量算出来，方便 UI 直接展示工具数。
        return data.map { server in
            var s = server
            let toolCount = ((server["tools"] as? [String: Any])?.count) ?? 0
            s["toolCount"] = toolCount
            return s
        }
    }
}
