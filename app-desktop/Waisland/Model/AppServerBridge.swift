import Foundation

/// Drives the agent through the long-running **wai-app-server** over JSON-RPC
/// (stdio). Unlike one-shot background app-server turns, this supports real
/// interactive approvals: when the agent needs permission (Ask tier), the
/// server sends an approval REQUEST and we surface it to the UI, then answer.
///
/// Protocol (verified): initialize → initialized → thread/start → turn/start,
/// streaming `item/agentMessage/delta` + `turn/completed`; approvals arrive as
/// `item/commandExecution/requestApproval` server requests answered with a
/// `{decision}`. All model traffic uses HTTP-based transports: Responses uses
/// HTTP SSE, while Anthropic/Gemini use their existing HTTP streaming paths.
final class AppServerBridge: @unchecked Sendable {

    /// 模型与协议随线程请求下发，切换时重载当前线程。
    private(set) var config: Config
    private let lock = NSLock()

    /// NSLock 在 async 上下文里直接 lock/unlock 会触发 Swift 6 "async-safe scoped locking"
    /// 警告(Swift 6 模式下是错误)。用此同步 helper 把临界区包成不跨 await 的闭包:
    /// 既消除警告,又从结构上保证锁不会跨 await 持有(body 是同步闭包,无法 await)。
    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// 读取一份不可变配置快照，供启动与请求参数生成使用。
    func configSnapshot() -> Config {
        withLock { config }
    }

    /// 内核进程的工作目录(会话的 cwd)。
    var workingDirectory: URL { configSnapshot().workingDirectory }

    /// 当前绑定的 wai 线程 id（含重配置期间待恢复的那条）。多会话并行时，
    /// 岛端用它做「点历史会话 → 命中活动会话则直接切换」的去重判定与未读打点。
    var currentThreadID: String? {
        withLock { threadID ?? pendingResumeThreadID }
    }

    // 扩展共享的会话状态只在 withLock 内访问，跨线程发送使用锁内取得的快照。
    var codeMode = CodeModeIndex()

    private(set) var attachedDaemon: SharedAppServerDaemon?
    private(set) var daemonGeneration: UInt64 = 0
    var threadID: String? {
        didSet {
            if threadID != oldValue { codeMode = CodeModeIndex() }
        }
    }
    /// Provider/model 重配置后尚未在线程中恢复的逻辑线程。只要它存在，
    /// `ensureThread` 必须优先 `thread/resume`，绝不能退回 `thread/start` 新建会话。
    var pendingResumeThreadID: String?
    /// 历史导入与首轮输入共用一次恢复任务。
    private var resumeWarmup: Task<Void, Error>?
    var activeTurnID: String?
    private(set) var permissionMode: PermissionMode
    /// 已在当前内核线程上生效的权限姿态。与 `permissionMode` 不等即下一轮 turn/start
    /// 带姿态覆盖（线程不动，上下文不丢）；nil = 尚无线程，由 start/resume 自带。
    var appliedPermissionMode: PermissionMode?
    private(set) var planMode = false          // 计划模式：开启时每轮 turn/start 带 plan 协作模式
    var lastTurnWasPlan = false   // 上一轮 turn/start 是否带了 plan（用于检测"退出 plan"那一轮）
    var memoryEnabled = true      // 线程记忆开关：首轮前关闭时随 thread/start 下发 generate_memories=false
    /// 下一轮是观察信号轮(见 `armSignalTurn`);只认输入以对应 `<island_notice kind="observed_signal">` 开头的那一轮。
    private var armedSignal: (id: String, brief: String)?
    /// 信号轮自动拒绝审批、连接器征询与插话。
    var readOnlyTurn = false
    /// 线程绑定代际:重置、停进程、进程退出时 +1。在飞的 start/resume/fork 回来时代际变了就不落 threadID。
    private(set) var threadEpoch: UInt64 = 0
    /// 每次显式 shutdown 递增，用于识别握手期间会话已关闭，避免把已关闭的桥重新挂回守护进程。
    private var shutdownEpoch: UInt64 = 0
    /// 起轮中的那一轮(从 reply 被调用到拿到轮 id)。停止落在这段里就置 stopped,
    /// 由起轮流程自己收:还没发 turn/start 就不发,已经发了就在拿到 id 后补发中断。
    var startingTurn: (serial: UInt64, stopped: Bool)?
    private var turnSerial: UInt64 = 0
    /// 起轮中被停掉的那些轮的流水号。起轮登记会被后一轮覆盖,补发中断只认这里记下的。
    private var stoppedTurnSerials: Set<UInt64> = []
    /// 所属会话的 key(`ChatSession.id`)。拼进岛内 MCP 地址 `/mcp/s/<key>`,岛据此认出工具的调用方。
    var sessionKey: String?
    var sessionRole: SessionRole?
    private(set) var jobID: String?
    private(set) var turnPermission: PermissionMode = .ask
    var childTurns: [String: (id: String, mode: PermissionMode)] = [:]
    /// 这条线程的角色说明(thread/start 与 thread/resume 的 developerInstructions);nil = 不加。
    var developerInstructions: String?
    /// 主会话换线程后的交接:在被一轮正常收下之前,每次 turn/start 都作为开发者消息带上。
    private(set) var pendingHandoff: String?
    /// 非空 = 这个桥是某条侧聊的收尾整理分身:不建新线程,从那条线程 fork 一条不落盘的。
    var wrapupOf: (thread: String, title: String)?
    /// 共享记忆同步水位(见 `ProfileHistory`):`profileBaseSeq` = 这条线程上下文里画像快照的序号(nil = 没注入画像,
    /// 不同步);`profileSyncedSeq` = 已经交给模型的最后一个序号;`profileSyncRound` 让每次同步正文都不同,
    /// 免得压缩后重发的同一段文字被内核按值去重吞掉。
    var profileBaseSeq: Int?
    var profileSyncedSeq = 0
    var profileSyncRound = 0
    /// 当前线程是否注入画像摘要。
    var kernelInjectsMemory = false
    /// 压缩开始时摘要的序号:内核在这之后才读文件,读到的不会比它旧。
    var compactionSummarySeq: Int?
    /// 上下文可能丢了本线程自己写过的记忆(压缩过,或恢复时没找到摘要):下一次同步不排除本线程。
    var profileSyncIncludesOwn = false
    /// 这一轮带的同步等内核记下用户输入才算送到:轮前压缩失败时,附加上下文不会进历史。
    var profileCommitPending = false
    private(set) var profileCommitTo: Int?
    /// 内核进程没了时还在后台跑的命令:下一轮开头告诉模型一次它们被中断了,送到即清。
    var interruptedBackgroundNote: String?
    /// 线程起来时摘要文件还没有:内核第一轮才读到它,水位从那一轮的序号算起。
    var awaitingSummary = false

    /// The turn currently streaming to the UI (only one at a time).
    var activeTurn: AsyncStream<AgentEvent>.Continuation? {
        didSet {
            if activeTurn == nil { codeMode.endTurn() }
        }
    }
    /// 手动 `/compact` 没有普通回复流，单独保存其生命周期订阅，直到完成或失败。
    var manualCompaction: (id: UUID, continuation: AsyncStream<CompactionEvent>.Continuation)?
    /// 当前是否已经收到 contextCompaction 的 item/started，用于把终端错误归因到压缩任务。
    var compactionInProgress = false
    /// 被中止 turn 的墓碑(最近若干条)。interrupt 是 fire-and-forget,其残留事件(delta /
    /// turn/completed)仍会在途;若用户"停止→立刻重发",旧 turn/completed 会把**新** turn
    /// 瞬间终结、新回复的 delta 全部被丢(串台截断)——凡命中墓碑的事件一律丢弃。
    var endedTurnIDs: [String] = []

    func recordEndedTurnLocked(_ id: String) {
        guard !id.isEmpty, !endedTurnIDs.contains(id) else { return }
        endedTurnIDs.append(id)
        if endedTurnIDs.count > 8 { endedTurnIDs.removeFirst() }
    }

    /// 带进程编号、还没收到结束事件的命令 item。结束事件在它那一轮之后才到(命令转到了后台)时,
    /// 不走回合流,改走会话级通道回填原来那一步。
    var openCommandIDs: Set<String> = []
    /// 当前 turn 的多段助手正文组装器；完成态 item 可覆盖流式正文并补入真实引用链接。
    var turnTextAssembler = AgentTurnTextAssembler()
    /// 本会话派生且尚未结束的子智能体线程集合；有活跃子回合时禁止因环境变更重启共享守护进程。
    var activeChildThreads: Set<String> = []
    /// 已收到终态的子智能体线程，防止迟到的 collabAgentToolCall completed 将其重新标为活跃。
    var finishedChildThreads: Set<String> = []
    /// itemId → 文件改动正文。fileChange 审批请求只带 itemId,明细要靠这里回查。
    var fileChangeBodies: [String: String] = [:]

    init(config: Config) {
        self.config = config
        self.permissionMode = config.permission
    }

    deinit {
        let (daemon, tid) = withLock { (attachedDaemon, threadID) }
        if let token = daemon?.detachByID(ObjectIdentifier(self), threadID: tid) {
            Task.detached { Self.awaitShutdown(token) }
        }
    }

    var hasActiveTurn: Bool {
        withLock {
            activeTurn != nil || startingTurn != nil || manualCompaction != nil || !activeChildThreads.isEmpty || !openCommandIDs.isEmpty
        }
    }

    /// 已有正在服务端执行的 turn、压缩或子智能体回合（不含尚未发 turn/start 的起轮准备阶段）。
    var isTurnInFlight: Bool {
        withLock {
            activeTurn != nil || manualCompaction != nil || !activeChildThreads.isEmpty || !openCommandIDs.isEmpty
        }
    }

    func ownsTurn(_ turnID: String) -> Bool {
        withLock { activeTurnID == turnID }
    }

    /// 在创建线程之前绑定会话身份与角色。
    func setSessionKey(_ key: String, role: SessionRole) {
        withLock { sessionKey = key; sessionRole = role }
    }

    func bindJob(_ id: String) {
        withLock { jobID = id }
    }

    /// 主会话换线程后的交接(nil = 已经交到)。
    func setPendingHandoff(_ text: String?) {
        withLock { pendingHandoff = text }
    }

    func setDeveloperInstructions(_ text: String?) {
        withLock { developerInstructions = text }
    }

    var backgroundListeners: [UUID: AsyncStream<BackgroundEvent>.Continuation] = [:]

    /// 在不丢失当前线程的前提下重配置本会话（换模型/Provider/Code Mode 仅卸载并冷恢复本线程，
    /// 不影响共享守护进程上的其他会话；仅在可执行路径或进程级环境变量变化时才切换/重启守护进程）。
    func reconfigure(with newConfig: Config) async throws {
        let state = withLock {
            (threadID: threadID ?? pendingResumeThreadID,
             effort: config.effort,
             lastTurnWasPlan: lastTurnWasPlan,
             oldBinaryURL: config.binaryURL.standardizedFileURL,
             daemon: attachedDaemon)
        }

        let sameBinary = newConfig.binaryURL.standardizedFileURL == state.oldBinaryURL
        if !sameBinary {
            let unloaded = await shutdownAndWait()
            if !unloaded {
                throw AppServerError.rpc("旧会话关停超时或失败，取消重配置")
            }
        } else {
            if let daemon = state.daemon {
                await daemon.restartIfEnvChanged()
                if let tid = state.threadID {
                    try await daemon.unloadThread(tid, for: self)
                }
            }
            let compaction = withLock { () -> AsyncStream<CompactionEvent>.Continuation? in
                let c = takeCompactionLocked()
                threadEpoch &+= 1
                activeTurn = nil; activeTurnID = nil; threadID = nil
                childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
                finishedChildThreads.removeAll()
                resumeWarmup = nil; appliedPermissionMode = nil
                return c
            }
            state.daemon?.noteBridgeIdle()
            compaction?.yield(.failed("app-server 重配置中"))
            compaction?.finish()
        }

        var effectiveConfig = newConfig
        withLock {
            // 重启期间用户改的强度与权限姿态以桥里的最新值为准,不被发起时的快照盖回去。
            if config.effort != state.effort { effectiveConfig.effort = config.effort }
            effectiveConfig.permission = permissionMode
            config = effectiveConfig
            pendingResumeThreadID = state.threadID
            // 若上一轮是 Plan、当前已退出，下一轮仍需发送显式结束指令。
            // 保留这一个运行态，避免重启 bridge 后历史 Plan 约束悬挂。
            lastTurnWasPlan = state.lastTurnWasPlan
        }

        guard let threadID = state.threadID else { return }

        do {
            try await ensureStarted()
            try await resumeThread(id: threadID)
        } catch {
            // 新配置启动或恢复失败时不留下半启动状态；历史会话文件仍保留，
            // 用户可以修正配置后再次应用，或通过 `/resume` 重新选择该会话。
            shutdown()
            throw error
        }
    }

    /// 切权限**不重置线程**：新姿态由下一轮 turn/start 的 approvalPolicy/permissions
    /// 覆盖下发（内核回 `thread/settings/updated`），对话上下文原样保留。
    func setPermissionMode(_ mode: PermissionMode) {
        withLock { permissionMode = mode }
    }

    /// 计划模式开关——仅置标志，下一轮 turn/start 据此决定带 plan / 结束指令（不重置线程）。
    func setPlanMode(_ on: Bool) {
        withLock { planMode = on }
    }

    /// 把下一轮预备成观察信号轮:只读、简报走 `observed_signal` 开发者消息。只对输入开头带同一 id 的那轮生效。
    func armSignalTurn(id: String, brief: String) {
        withLock { armedSignal = (id, brief) }
    }

    /// 换推理强度：只改本 bridge 的配置，下一轮 turn/start 带上即可（不重启进程、不动线程）。
    func setEffort(_ effort: String) {
        withLock { config.effort = effort }
    }

    func reset() {
        let (warmup, daemon, oldThread) = withLock { () -> (Task<Void, Error>?, SharedAppServerDaemon?, String?) in
            threadEpoch &+= 1          // 在飞的恢复回来时不再把旧线程绑回去
            let oldThread = threadID
            threadID = nil
            pendingResumeThreadID = nil
            appliedPermissionMode = nil
            lastTurnWasPlan = false    // 新线程无 plan 历史
            memoryEnabled = true
            childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
            finishedChildThreads.removeAll()
            let task = resumeWarmup
            resumeWarmup = nil
            return (task, attachedDaemon, oldThread)
        }
        if let oldThread { daemon?.releaseThread(oldThread, for: self) }
        daemon?.noteBridgeIdle()
        warmup?.cancel()
    }

    /// Abort the in-flight turn on the server so background actions actually stop.
    /// Fire-and-forget `turn/interrupt` (we don't await its response).
    func interrupt() {
        let (tid, turn): (String, String) = withLock { (threadID ?? "", activeTurnID ?? "") }
        guard !tid.isEmpty, !turn.isEmpty else {
            // 轮 id 还没回来:记在起轮中的那一轮上,回复流就此结束,之后来的请求按无活动轮回绝。
            let stream = withLock { () -> AsyncStream<AgentEvent>.Continuation? in
                if let serial = startingTurn?.serial {
                    startingTurn?.stopped = true
                    stoppedTurnSerials.insert(serial)
                }
                let stream = activeTurn
                activeTurn = nil
                return stream
            }
            stream?.finish()
            withLock { attachedDaemon }?.noteBridgeIdle()
            return
        }
        sendInterrupt(thread: tid, turn: turn)
        // 被停的轮此后的事件全被墓碑挡掉,压缩的终态也到不了:压缩状态与回复流在此一并收掉。
        let (compaction, stream, daemon) = withLock {
            () -> (AsyncStream<CompactionEvent>.Continuation?, AsyncStream<AgentEvent>.Continuation?, SharedAppServerDaemon?) in
            activeTurnID = nil
            let stream = activeTurn
            activeTurn = nil
            return (takeCompactionLocked(), stream, attachedDaemon)
        }
        compaction?.finish()
        stream?.finish()
        daemon?.noteBridgeIdle()
    }

    /// 发 `turn/interrupt` 并给这一轮立墓碑(不等响应)。
    private func sendInterrupt(thread: String, turn: String) {
        let (daemon, gen) = withLock { () -> (SharedAppServerDaemon?, UInt64) in
            recordEndedTurnLocked(turn)
            return (attachedDaemon, daemonGeneration)
        }
        daemon?.sendInterrupt(thread: thread, turn: turn, expectedGeneration: gen)
    }

    /// 取走手动压缩的订阅并清压缩标记(调用方持锁)。停止、中断、进程退出都经这里,
    /// 之后的 /compact 不被旧订阅挡住,普通报错也不再被认成压缩失败。
    func takeCompactionLocked() -> AsyncStream<CompactionEvent>.Continuation? {
        let continuation = manualCompaction?.continuation
        manualCompaction = nil
        compactionInProgress = false
        return continuation
    }

    /// 单独叫停一个子智能体:对子线程发 `turn/interrupt`。turnID 未知时发空串,
    /// 内核按「启动中」中断处理。结果由子线程的 turn/completed(interrupted)回来。
    func interruptChild(thread: String, turnID: String?) {
        let (daemon, gen) = withLock { (attachedDaemon, daemonGeneration) }
        daemon?.sendInterrupt(thread: thread, turn: turnID ?? "", expectedGeneration: gen)
    }

    /// 断开本会话的线程租约：其他会话仍在运行时只卸载本线程；已是最后一条会话则收掉守护进程。
    func shutdown() {
        let victim = stopServer()
        guard let victim else { return }
        Task.detached { _ = Self.awaitShutdown(victim) }      // 后台收尾,不挡住 UI
    }

    /// 释放租约并立即返回收尾凭证（最后一条会话会同步关 stdin 触发内核自然退出）。
    func beginShutdown() -> ShutdownToken? {
        stopServer()
    }

    /// 等线程卸载完成，或等最后一条租约对应的守护进程退出；返回是否确认收尾成功。
    @discardableResult
    static func awaitShutdown(_ victim: ShutdownToken, grace: TimeInterval = 2) -> Bool {
        if let wait = victim.threadUnloadWait {
            return wait(grace)
        } else {
            return reap(victim, grace: grace)
        }
    }

    /// 等待旧守护进程（或旧线程）完整收尾，避免切换二进制或删除记录时发生写竞争。
    @discardableResult
    private func shutdownAndWait() async -> Bool {
        guard let victim = stopServer() else { return true }
        return await Task.detached { Self.awaitShutdown(victim) }.value
    }

    /// 待回收的守护进程或单线程卸载等待凭证。
    struct ShutdownToken: @unchecked Sendable {
        let process: Process
        let stdin: FileHandle?
        let threadUnloadWait: (@Sendable (TimeInterval) -> Bool)?
    }

    /// 关写端 → 等 → SIGTERM → 等 → SIGKILL。
    ///
    /// 关写端走的是内核「无连接即退出」的正常路径,析构函数得以执行,它派生的命令进程
    /// 随之回收;直接 SIGTERM 收不住那些命令——它们 setsid 过、不在内核的进程组里,
    /// 而默认处置的信号不跑析构函数,命令会脱离成孤儿继续执行。
    private static func reap(_ victim: ShutdownToken, grace: TimeInterval = 2) -> Bool {
        try? victim.stdin?.close()
        if awaitExit(victim.process, within: grace) { return true }
        if victim.process.isRunning { victim.process.terminate() }
        if awaitExit(victim.process, within: 1) { return true }
        if victim.process.isRunning { kill(victim.process.processIdentifier, SIGKILL) }
        return awaitExit(victim.process, within: 1)
    }

    /// 等进程退出,顺带由 Foundation 回收僵尸。先装 handler 再查 isRunning,避免漏掉
    /// 两步之间就退出的情况。
    private static func awaitExit(_ proc: Process, within seconds: TimeInterval) -> Bool {
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        defer { proc.terminationHandler = nil }
        if !proc.isRunning { return true }
        return exited.wait(timeout: .now() + seconds) == .success
    }

    /// 原子拆除本会话在共享守护进程上的绑定状态，返回线程卸载或进程回收凭证。
    private func stopServer() -> ShutdownToken? {
        let (daemon, tid, compaction) = withLock {
            () -> (SharedAppServerDaemon?, String?, AsyncStream<CompactionEvent>.Continuation?) in
            let d = attachedDaemon
            let tid = threadID
            let compaction = takeCompactionLocked()
            attachedDaemon = nil; daemonGeneration = 0
            threadEpoch &+= 1
            shutdownEpoch &+= 1
            activeTurn = nil; activeTurnID = nil; threadID = nil
            childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
            finishedChildThreads.removeAll()
            resumeWarmup = nil                   // 在飞的后台恢复随卸载一起失效
            appliedPermissionMode = nil
            return (d, tid, compaction)
        }
        compaction?.yield(.failed("app-server 已关闭"))
        compaction?.finish()
        let token = daemon?.detach(self, threadID: tid)
        daemon?.noteBridgeIdle()
        if daemon != nil { emitBackground(.processEnded) }
        return token
    }

    // MARK: - Process / JSON-RPC plumbing

    func ensureStarted() async throws {
        let (cfg, closeEpoch) = withLock { (config, shutdownEpoch) }
        let daemon = SharedAppServerDaemon.daemon(for: cfg.binaryURL)
        let generation = try await daemon.attach(self, workingDirectory: cfg.workingDirectory)
        let adopted = withLock { () -> Bool in
            guard shutdownEpoch == closeEpoch else { return false }
            attachedDaemon = daemon
            daemonGeneration = generation
            return true
        }
        if !adopted {
            if let token = daemon.detach(self, threadID: nil) {
                Task.detached { _ = Self.awaitShutdown(token) }
            }
            throw AppServerError.rpc("app-server 已关闭")
        }
    }

    /// 共享守护进程意外退出（stdout EOF）后的清理：仅处理匹配当前进程代际的退出，防止清掉已重连的新代际。
    func handleDaemonExit(generation: UInt64) {
        let (matched, turn, compaction) = withLock {
            () -> (Bool, AsyncStream<AgentEvent>.Continuation?, AsyncStream<CompactionEvent>.Continuation?) in
            guard attachedDaemon != nil, daemonGeneration == generation else { return (false, nil, nil) }
            threadEpoch &+= 1
            let t = activeTurn; activeTurn = nil; activeTurnID = nil
            childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
            finishedChildThreads.removeAll()
            attachedDaemon = nil; daemonGeneration = 0
            pendingResumeThreadID = threadID ?? pendingResumeThreadID
            threadID = nil; appliedPermissionMode = nil
            return (true, t, takeCompactionLocked())
        }
        guard matched else { return }
        compaction?.yield(.failed("WAI 内核进程意外退出"))
        compaction?.finish()
        if let turn {
            turn.yield(.error("WAI 内核进程意外退出;重发消息会自动重启内核并接回本会话。"))
            turn.yield(.done)
            turn.finish()
        }
        emitBackground(.processEnded)
    }

    /// 共享守护进程因进程级环境变量变更平稳重启：仅清理匹配的旧代际，下一轮自动续接。
    func handleDaemonRestart(generation: UInt64) {
        let matched = withLock { () -> Bool in
            guard attachedDaemon != nil, daemonGeneration == generation else { return false }
            threadEpoch &+= 1
            childTurns.removeAll(); activeChildThreads.removeAll(); openCommandIDs.removeAll()
            finishedChildThreads.removeAll()
            attachedDaemon = nil; daemonGeneration = 0
            pendingResumeThreadID = threadID ?? pendingResumeThreadID
            threadID = nil; appliedPermissionMode = nil
            return true
        }
        guard matched else { return }
        emitBackground(.processEnded)
    }

    /// 接收共享守护进程按 `threadId` 路由过来的服务端请求或通知（先核对当前进程代际）。
    func handleDaemonMessage(generation: UInt64, id: Int?, method: String, params: [String: Any]) {
        let epoch = withLock { () -> UInt64? in
            guard attachedDaemon != nil, daemonGeneration == generation else { return nil }
            return threadEpoch
        }
        guard let epoch else { return }
        if let id {
            let call = ServerCall(bridge: self, id: id, method: method, params: params,
                                  generation: generation, epoch: epoch)
            guard call.current else { call.cancel(); return }
            switch RPCMethod(rawValue: method) {
            case .itemCommandExecutionRequestApproval, .itemFileChangeRequestApproval,
                 .itemPermissionsRequestApproval:
                handleApprovalRequest(call, params: params)
            case .itemToolRequestUserInput: handleUserInputRequest(call, params: params)
            case .mcpServerElicitationRequest: handleMcpElicitationRequest(call, params: params)
            case .islandToolCall: handleIslandToolCall(call, params: params)
            default: call.cancel()
            }
            return
        }
        handleNotification(method, params: params)
    }

    // MARK: - RPC

    func request(_ method: RPCMethod, _ params: [String: Any]) async throws -> [String: Any] {
        let (daemon, gen) = withLock { (attachedDaemon, daemonGeneration) }
        guard let daemon else {
            throw AppServerError.rpc("app-server 未启动")
        }
        return try await daemon.request(method.rawValue, params, for: self, expectedGeneration: gen)
    }

    enum AppServerError: Error { case rpc(String) }
}

// MARK: - AgentBridge

extension AppServerBridge: AgentBridge {
    func reply(to message: String) -> AsyncStream<AgentEvent> {
        reply(inputItems: [.text(message)])
    }

    func reply(inputItems: [AgentInputItem]) -> AsyncStream<AgentEvent> {
        reply(inputItems: inputItems, roll: nil)
    }

    func reply(inputItems: [AgentInputItem], roll: InternalRollContext.Snapshot?) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let serial = withLock { () -> UInt64 in
                turnSerial &+= 1
                startingTurn = (turnSerial, false)
                return turnSerial
            }
            // 预备的信号只给它自己那一轮;别的输入先到就作废,不让用户的下一轮变成只读。
            let signal = withLock { () -> (id: String, brief: String)? in
                defer { armedSignal = nil }
                guard let armed = armedSignal, case .text(let text)? = inputItems.first,
                      text.hasPrefix("<island_notice kind=\"observed_signal\" id=\"\(armed.id)\"") else { return nil }
                return armed
            }
            let task = Task {
                do {
                    try await ensureStarted()
                    try await ensureThread()
                    let cfg = configSnapshot()
                    let threadID: String = withLock { self.threadID ?? "" }

                    // 起进程、恢复线程期间被停了:这一轮不发给内核。
                    let stillWanted = withLock { () -> Bool in
                        guard stoppedTurnSerials.remove(serial) == nil else {
                            if startingTurn?.serial == serial { startingTurn = nil }
                            return false
                        }
                        self.activeTurn = continuation
                        self.turnTextAssembler = AgentTurnTextAssembler()
                        self.fileChangeBodies.removeAll()
                        return true
                    }
                    guard stillWanted else {
                        continuation.finish()
                        withLock { attachedDaemon }?.noteBridgeIdle()
                        return
                    }

                    let (turnParams, posture, plan, syncTo) = turnParameters(
                        threadID: threadID, inputItems: inputItems, cfg: cfg, signal: signal, roll: roll)
                    withLock {
                        turnPermission = signal != nil ? .ask : (posture ?? appliedPermissionMode ?? .ask)
                        readOnlyTurn = signal != nil || wrapupOf != nil   // 分身没有界面,审批一律当场回绝
                        profileCommitPending = true
                        profileCommitTo = syncTo
                    }
                    let started = try await request(.turnStart, turnParams)
                    if signal != nil {
                        withLock { appliedPermissionMode = nil }
                    } else if let posture {
                        withLock { appliedPermissionMode = posture }
                    }
                    withLock { lastTurnWasPlan = plan }   // 内核收下了才记:退出 plan 那轮没发成,下一轮还得带结束指令
                    let tid = (started["turn"] as? [String: Any])?["id"] as? String
                    // 等响应期间被停了:内核那一轮当场补发中断。这一轮已经结束、起轮登记让位给后一轮的,不动。
                    let (stopped, current) = withLock { () -> (Bool, Bool) in
                        let stopped = stoppedTurnSerials.remove(serial) != nil
                        let current = startingTurn?.serial == serial
                        if current {
                            startingTurn = nil
                            // 回复流已经不在(这一轮在响应处理之前就结束了):不把结束了的轮记成活动轮。
                            if !stopped, self.activeTurn != nil { self.activeTurnID = tid }
                        }
                        return (stopped, current)
                    }
                    if stopped {
                        if let tid { sendInterrupt(thread: threadID, turn: tid) }
                        withLock { attachedDaemon }?.noteBridgeIdle()
                        return
                    }
                    guard current else { return }
                    // Remember the active turn id so a Stop can interrupt it server-side.
                    if let tid { continuation.yield(.turnStarted(threadID: threadID, turnID: tid)) }
                    // turn/completed (from the reader) finishes the stream.
                } catch {
                    let daemon = withLock { () -> SharedAppServerDaemon? in
                        if startingTurn?.serial == serial { startingTurn = nil }
                        stoppedTurnSerials.remove(serial)
                        profileCommitPending = false
                        activeTurn = nil
                        activeTurnID = nil
                        return attachedDaemon
                    }
                    daemon?.noteBridgeIdle()
                    continuation.yield(.error("app-server: \(error)"))
                    continuation.yield(.done)
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `turn/steer`:带当前 turn id 作前置条件,轮已换会被内核明确拒绝而不是误插进别的轮。
    func steer(inputItems: [AgentInputItem]) async throws {
        let (tid, turnID, readOnly) = withLock { (threadID, activeTurnID, readOnlyTurn) }
        guard let tid, let turnID, !turnID.isEmpty else { throw SteerRefusal.noActiveTurn }
        // 信号轮只读，拒绝用户插话。
        if readOnly { throw SteerRefusal.notSteerable }
        let inputArray = Self.encodedInput(inputItems)
        do {
            _ = try await request(.turnSteer, ["threadId": tid, "expectedTurnId": turnID, "input": inputArray])
        } catch AppServerError.rpc(let message) {
            let m = message.lowercased()
            if m.contains("no active turn") || m.contains("expected active turn") { throw SteerRefusal.noActiveTurn }
            if m.contains("cannot steer") { throw SteerRefusal.notSteerable }
            throw AppServerError.rpc(message)
        }
    }

    private func ensureThread() async throws {
        // 导入时的后台恢复若还在飞，等它，别重复 resume 或误建新线程；它失败不判本轮死刑，
        // 下面的 pendingResume 分支当场重试一次。
        try? await awaitResume()
        let (have, pendingResume, mode, cfg) = withLock {
            (threadID != nil, pendingResumeThreadID, permissionMode, config)
        }
        if have { return }
        if let source = withLock({ wrapupOf }) {
            try await startWrapupThread(from: source.thread)
            return
        }
        if let pendingResume {
            try await resumeThread(id: pendingResume)
            return
        }

        let params = threadParameters(cfg, mode: mode)
        let epoch = withLock { threadEpoch }
        // 内核在第一轮才读记忆摘要,读到的不会比这里旧
        let summarySeq = summaryBaseline()
        let summaryMissing = withLock { kernelInjectsMemory } && MemorySummary.text() == nil
        withLock {
            profileBaseSeq = summarySeq
            profileSyncedSeq = summarySeq ?? 0
            profileSyncIncludesOwn = false
            profileCommitPending = false
            awaitingSummary = summaryMissing
        }
        let result = try await request(.threadStart, params)
        let tid = (result["thread"] as? [String: Any])?["id"] as? String
        let daemon = try withLock { () -> SharedAppServerDaemon? in
            guard threadEpoch == epoch else { throw AppServerError.rpc("会话已重置") }
            threadID = tid
            pendingResumeThreadID = nil
            appliedPermissionMode = mode
            return attachedDaemon
        }
        if let tid { daemon?.registerThread(tid, for: self) }
    }

    /// 先登记待恢复的线程 ID，避免唤醒或首轮输入误建新线程。
    func prepareResume(id: String) {
        withLock { pendingResumeThreadID = id }
    }

    func beginResume(id: String) {
        // 代际在登记这一刻取:之后才被重置的话,恢复任务哪怕还没开跑也不会把线程绑回去。
        let epoch = withLock { () -> UInt64 in
            pendingResumeThreadID = id
            return threadEpoch
        }
        let task = Task { [weak self] in
            guard let self else { return }
            try await self.resumeThread(id: id, epoch: epoch)
        }
        let registered = withLock { () -> Bool in
            guard threadEpoch == epoch else { return false }
            resumeWarmup = task
            return true
        }
        if !registered { task.cancel() }
    }

    /// 等后台恢复出结果（没有在飞任务则立即返回）。首个 turn 与导入方共用它，
    /// 保证同一次恢复只发一遍；失败即清任务，后续路径可按 pendingResumeThreadID 重试。
    func awaitResume() async throws {
        guard let task = withLock({ resumeWarmup }) else { return }
        defer { withLock { if resumeWarmup == task { resumeWarmup = nil } } }   // 只清自己等的那一个
        try await task.value
    }

    func resumeThread(id: String) async throws {
        try await resumeThread(id: id, epoch: withLock { threadEpoch })
    }

    private func resumeThread(id: String, epoch: UInt64) async throws {
        guard withLock({ threadEpoch == epoch }) else { return }
        try await ensureStarted()
        guard withLock({ threadEpoch == epoch }) else { return }
        if let daemon = withLock({ attachedDaemon }) {
            try await daemon.awaitPendingUnload(for: id)
            guard withLock({ threadEpoch == epoch }) else { return }
        }
        let (mode, cfg, daemon) = withLock { (permissionMode, config, attachedDaemon) }
        daemon?.registerThread(id, for: self)
        let params = threadParameters(cfg, mode: mode, threadID: id)
        let result: [String: Any]
        do {
            result = try await request(.threadResume, params)
        } catch {
            daemon?.unregisterThread(id, for: self)
            throw error
        }
        // 恢复不重新注入初始上下文:看这条线程里已有哪一版摘要;没有的话内核下一轮读当时的文件补上。
        let baseline = summaryBaseline()
        let rollout = (result["thread"] as? [String: Any])?["path"] as? String
        let contextSeq = baseline == nil ? nil : rollout.flatMap(MemorySummary.injectedSeq(inRollout:))
        let summarySeq = contextSeq ?? baseline
        // 压缩过的线程,压缩前自己写的记忆可能已不在上下文里:下一次同步不排除自己,多发一次无妨。
        let compacted = rollout.map(MemorySummary.wasCompacted(inRollout:)) ?? false
        let summaryMissing = withLock { kernelInjectsMemory } && MemorySummary.text() == nil
        // 等响应期间会话被重置或进程换了:不把这条线程绑回去。
        let bound = withLock { () -> Bool in
            guard threadEpoch == epoch else { return false }
            threadID = id
            pendingResumeThreadID = nil
            appliedPermissionMode = mode
            profileBaseSeq = summarySeq
            profileSyncedSeq = summarySeq ?? 0
            profileSyncIncludesOwn = contextSeq == nil || compacted
            profileCommitPending = false
            awaitingSummary = summaryMissing
            return true
        }
        if !bound { daemon?.unregisterThread(id, for: self) }
    }

}