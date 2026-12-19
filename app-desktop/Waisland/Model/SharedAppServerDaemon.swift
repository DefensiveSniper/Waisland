import Foundation

/// 进程级共享的 `wai-app-server` 守护进程池（按可执行文件路径去重）。
/// 所有前台会话（主会话、侧聊、工单 bot、定时任务、收尾整理分身）通过 JSON-RPC `thread/*` 复用同一子进程。
final class SharedAppServerDaemon: @unchecked Sendable {

    /// 进程级环境变量指纹：仅在代理、搜索 Key、生图模型、OmniParser 等需重启进程才生效的设置变更时变化。
    struct EnvFingerprint: Equatable {
        let proxyURL: String?
        let webSearchEnv: [String: String]
        let imageGenEnv: [String: String]
        let computerUseEnabled: Bool
        let computerUsePort: Int
        let toolsDir: String?
        let evolvePort: UInt16

        static func current() -> EnvFingerprint {
            var webEnv: [String: String] = [:]
            WebSearchSettings.apply(to: &webEnv)
            var imgEnv: [String: String] = [:]
            ImageGenSettings.apply(to: &imgEnv)
            let defaults = UserDefaults.standard
            return EnvFingerprint(
                proxyURL: ProxySettings.url(),
                webSearchEnv: webEnv,
                imageGenEnv: imgEnv,
                computerUseEnabled: defaults.bool(forKey: SettingsKeys.computerUseEnabled),
                computerUsePort: defaults.integer(forKey: SettingsKeys.computerUsePort),
                toolsDir: AppPaths.toolsRoot()?.path,
                evolvePort: EventKitHTTPServer.port
            )
        }
    }

    private struct WeakBridge {
        weak var value: AppServerBridge?
    }

    private struct PendingRequest {
        let bridgeID: ObjectIdentifier?
        let continuation: CheckedContinuation<[String: Any], Error>?
        let onComplete: (@Sendable (Result<[String: Any], Error>) -> Void)?
    }

    private final class UnloadCompletionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var succeeded = false
        let semaphore = DispatchSemaphore(value: 0)

        func finish(succeeded: Bool) {
            lock.lock()
            self.succeeded = succeeded
            lock.unlock()
            semaphore.signal()
        }

        func wait(grace: TimeInterval) -> Bool {
            guard semaphore.wait(timeout: .now() + grace) == .success else { return false }
            lock.lock(); defer { lock.unlock() }
            return succeeded
        }
    }

    private struct PendingUnload {
        let token: UInt64
        var waiters: [UUID: CheckedContinuation<Void, Error>]
        var boxes: [UnloadCompletionBox]
    }

    private enum StartState {
        case stopped
        case starting(UInt64)
        case running(UInt64)
    }

    private static let poolLock = NSLock()
    private static var pool: [URL: SharedAppServerDaemon] = [:]

    /// 按规范化二进制路径获取共享守护进程；生产态全部会话指向同一 helper，仅起一个进程。
    static func daemon(for binaryURL: URL) -> SharedAppServerDaemon {
        let key = binaryURL.standardizedFileURL
        poolLock.lock(); defer { poolLock.unlock() }
        if let existing = pool[key] { return existing }
        let created = SharedAppServerDaemon(binaryURL: key)
        pool[key] = created
        return created
    }

    /// 应用退出时兜底收掉池中全部仍在运行的守护进程（两段式：先关全部 stdin，再统一等退出）。
    static func shutdownAll(grace: TimeInterval = 2) {
        poolLock.lock()
        let daemons = Array(pool.values)
        poolLock.unlock()
        let tokens = daemons.compactMap { $0.forceBeginShutdown() }
        for token in tokens {
            AppServerBridge.awaitShutdown(token, grace: grace)
        }
    }

    /// 进程级环境设置变更后触发全部空闲守护进程平稳重启（忙碌时延后到回合结束）。
    static func restartAllIfEnvChanged() async {
        let daemons = poolLock.withLock { Array(pool.values) }
        for daemon in daemons {
            await daemon.restartIfEnvChanged()
        }
    }

    let binaryURL: URL
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let unloadWriteQueue = DispatchQueue(label: "com.waisland.shared-daemon.unload-write", qos: .userInitiated)

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var startState: StartState = .stopped
    private var startWaiters: [CheckedContinuation<UInt64, Error>] = []
    private var processGeneration: UInt64 = 0
    private var activeFingerprint: EnvFingerprint?
    private var pendingEnvRestart = false
    private var nextID = 1
    private var unloadSeq: UInt64 = 0
    private var pending: [Int: PendingRequest] = [:]
    private var pendingUnloads: [String: PendingUnload] = [:]
    private var leases: [ObjectIdentifier: WeakBridge] = [:]
    private var threadOwners: [String: WeakBridge] = [:]
    private var childToRootThread: [String: String] = [:]
    /// 尚未建立父子路由时已先到达终态的线程 ID，防止快子线程随后被误标为永久活跃。
    private var earlyTerminalThreads: [String] = []

    private init(binaryURL: URL) {
        self.binaryURL = binaryURL
    }

    @inline(__always)
    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// 登记租约并确保共享内核已握手就绪；若进程级环境已变更且全部会话空闲，先重启再握手。
    func attach(_ bridge: AppServerBridge, workingDirectory: URL) async throws -> UInt64 {
        let bridgeID = ObjectIdentifier(bridge)
        let now = EnvFingerprint.current()
        let action: (generation: UInt64?, oldGeneration: UInt64?, shouldLaunch: Bool, restartVictim: AppServerBridge.ShutdownToken?, restartedBridges: [AppServerBridge]) = withLock {
            pruneDeadLeasesLocked()
            leases[bridgeID] = WeakBridge(value: bridge)
            switch startState {
            case .running(let gen):
                let envChanged = pendingEnvRestart || (activeFingerprint != nil && activeFingerprint != now)
                if envChanged {
                    let live = leases.values.compactMap(\.value)
                    let busy = live.contains { other in
                        other === bridge ? other.isTurnInFlight : other.hasActiveTurn
                    }
                    if !busy {
                        pendingEnvRestart = false
                        let token = stopProcessLocked(reason: "app-server restarting for environment update")
                        processGeneration &+= 1
                        let newGen = processGeneration
                        startState = .starting(newGen)
                        return (newGen, gen, true, token, live)
                    }
                    pendingEnvRestart = true
                }
                return (gen, nil, false, nil, [])
            case .starting:
                return (nil, nil, false, nil, [])
            case .stopped:
                pendingEnvRestart = false
                processGeneration &+= 1
                let gen = processGeneration
                startState = .starting(gen)
                return (gen, nil, true, nil, [])
            }
        }

        if let victim = action.restartVictim {
            let oldGen = action.oldGeneration ?? 0
            for b in action.restartedBridges { b.handleDaemonRestart(generation: oldGen) }
            await Task.detached { _ = AppServerBridge.awaitShutdown(victim) }.value
        }

        if let gen = action.generation, !action.shouldLaunch {
            return gen
        }

        if !action.shouldLaunch {
            return try await withCheckedThrowingContinuation { cont in
                let immediate: Result<UInt64, Error>? = withLock {
                    switch startState {
                    case .running(let gen):
                        return .success(gen)
                    case .starting:
                        startWaiters.append(cont)
                        return nil
                    case .stopped:
                        return .failure(AppServerBridge.AppServerError.rpc("app-server shut down"))
                    }
                }
                if let immediate { cont.resume(with: immediate) }
            }
        }

        let generation = action.generation!
        do {
            try await launchAndHandshake(generation: generation, workingDirectory: workingDirectory)
            let waiters = withLock { () -> [CheckedContinuation<UInt64, Error>] in
                guard case .starting(let active) = startState, active == generation else { return [] }
                startState = .running(generation)
                let w = startWaiters
                startWaiters = []
                return w
            }
            for waiter in waiters { waiter.resume(returning: generation) }
            return generation
        } catch {
            let (proc, stdin, stdout, waiters) = withLock {
                () -> (Process?, FileHandle?, FileHandle?, [CheckedContinuation<UInt64, Error>]) in
                guard processGeneration == generation else { return (nil, nil, nil, []) }
                let p = process; let i = stdinHandle; let o = stdoutHandle
                let w = startWaiters
                process = nil; stdinHandle = nil; stdoutHandle = nil
                startState = .stopped; startWaiters = []; activeFingerprint = nil
                processGeneration &+= 1
                return (p, i, o, w)
            }
            stdout?.readabilityHandler = nil
            if let proc {
                let token = AppServerBridge.ShutdownToken(process: proc, stdin: stdin, threadUnloadWait: nil)
                Task.detached { AppServerBridge.awaitShutdown(token) }
            }
            for waiter in waiters { waiter.resume(throwing: error) }
            throw error
        }
    }

    /// 进程级环境变量发生变化且当前没有会话正在跑 turn 时，平稳重启共享守护进程；
    /// 若仍有会话忙碌则记下待重启标记，待全部会话空闲后自动生效。
    func restartIfEnvChanged() async {
        let now = EnvFingerprint.current()
        let (victim, bridges, oldGen): (AppServerBridge.ShutdownToken?, [AppServerBridge], UInt64) = withLock {
            pruneDeadLeasesLocked()
            guard case .running(let gen) = startState else { return (nil, [], 0) }
            guard pendingEnvRestart || (activeFingerprint != nil && activeFingerprint != now) else {
                return (nil, [], 0)
            }
            let live = leases.values.compactMap(\.value)
            if live.contains(where: { $0.hasActiveTurn }) {
                pendingEnvRestart = true
                return (nil, [], 0)
            }
            pendingEnvRestart = false
            let token = stopProcessLocked(reason: "app-server restarting for environment update")
            return (token, live, gen)
        }
        guard let victim else { return }
        for bridge in bridges { bridge.handleDaemonRestart(generation: oldGen) }
        await Task.detached { _ = AppServerBridge.awaitShutdown(victim) }.value
    }

    /// 任一会话结束 turn 或关闭后检查是否挂起环境重启：全部空闲时立即回收旧进程。
    func noteBridgeIdle() {
        let shouldRestart = withLock { () -> Bool in
            pruneDeadLeasesLocked()
            guard case .running = startState else { return false }
            let envChanged = pendingEnvRestart || (activeFingerprint != nil && activeFingerprint != EnvFingerprint.current())
            guard envChanged else { return false }
            let live = leases.values.compactMap(\.value)
            return !live.contains(where: { $0.hasActiveTurn })
        }
        guard shouldRestart else { return }
        Task { await self.restartIfEnvChanged() }
    }

    func registerThread(_ threadID: String, for bridge: AppServerBridge) {
        guard !threadID.isEmpty else { return }
        withLock {
            leases[ObjectIdentifier(bridge)] = WeakBridge(value: bridge)
            threadOwners[threadID] = WeakBridge(value: bridge)
        }
    }

    func unregisterThread(_ threadID: String, for bridge: AppServerBridge) {
        guard !threadID.isEmpty else { return }
        let bridgeID = ObjectIdentifier(bridge)
        withLock {
            if let current = threadOwners[threadID]?.value, ObjectIdentifier(current) == bridgeID {
                threadOwners.removeValue(forKey: threadID)
            }
            childToRootThread = childToRootThread.filter { $0.value != threadID }
        }
    }

    func registerChildThread(_ childID: String, parent parentID: String) {
        guard !childID.isEmpty, !parentID.isEmpty, childID != parentID else { return }
        withLock {
            let root = resolveRootThreadLocked(parentID)
            childToRootThread[childID] = root
        }
    }

    func consumeEarlyTerminalThread(_ threadID: String) -> Bool {
        guard !threadID.isEmpty else { return false }
        return withLock {
            guard let idx = earlyTerminalThreads.firstIndex(of: threadID) else { return false }
            earlyTerminalThreads.remove(at: idx)
            return true
        }
    }

    /// 切换/重置线程时撤销本桥归属并异步卸载旧线程，防止旧线程订阅残留在共享守护进程里。
    func releaseThread(_ threadID: String, for bridge: AppServerBridge) {
        guard !threadID.isEmpty else { return }
        let bridgeID = ObjectIdentifier(bridge)
        let outcome = withLock {
            () -> (rpcID: Int?, token: UInt64?, generation: UInt64?) in
            if let current = threadOwners[threadID]?.value, ObjectIdentifier(current) == bridgeID {
                threadOwners.removeValue(forKey: threadID)
            }
            childToRootThread = childToRootThread.filter { $0.value != threadID }
            guard case .running = startState, process != nil else { return (nil, nil, nil) }
            if pendingUnloads[threadID] != nil { return (nil, nil, nil) }
            let rpcID = nextID
            nextID += 1
            unloadSeq &+= 1
            let token = unloadSeq
            let generation = processGeneration
            pendingUnloads[threadID] = PendingUnload(token: token, waiters: [:], boxes: [])
            pending[rpcID] = PendingRequest(bridgeID: nil, continuation: nil) { [weak self] result in
                self?.finishPendingUnload(threadID: threadID, token: token, result: result.map { _ in () })
            }
            return (rpcID, token, generation)
        }
        guard let rpcID = outcome.rpcID,
              let token = outcome.token,
              let generation = outcome.generation else { return }
        enqueueAsyncUnloadWrite(threadID: threadID, rpcID: rpcID, token: token, generation: generation)
    }

    /// 等待同一 threadId 仍在途的卸载完成；若内核卸载返回错误则向调用方抛错。
    func awaitPendingUnload(for threadID: String) async throws {
        guard !threadID.isEmpty else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let waiting = withLock {
                    guard !Task.isCancelled, pendingUnloads[threadID] != nil else { return false }
                    pendingUnloads[threadID]?.waiters[id] = cont
                    return true
                }
                if !waiting { cont.resume() }
            }
            try Task.checkCancellation()
        } onCancel: {
            let waiter = self.withLock { self.pendingUnloads[threadID]?.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// 卸载单条线程而不影响共享守护进程上的其他会话（卸载失败时向调用方抛错）。
    func unloadThread(_ threadID: String, for bridge: AppServerBridge) async throws {
        unregisterThread(threadID, for: bridge)
        try await awaitPendingUnload(for: threadID)
        let runningGen = withLock { () -> UInt64? in
            if case .running(let gen) = startState { return gen }
            return nil
        }
        guard let runningGen else { return }
        _ = try await request(RPCMethod.threadUnsubscribe.rawValue,
                              ["threadId": threadID, "unload": true],
                              for: bridge,
                              expectedGeneration: runningGen)
    }

    /// 释放一条会话租约：其他会话存活时先同步登记卸载栅栏，再异步绑定进程代际写出卸载帧；
    /// 若已是最后一条会话，关 stdin 写端让守护进程自行退出并返回进程回收凭证。
    func detach(_ bridge: AppServerBridge, threadID: String?) -> AppServerBridge.ShutdownToken? {
        detachByID(ObjectIdentifier(bridge), threadID: threadID)
    }

    func detachByID(_ bridgeID: ObjectIdentifier, threadID: String?) -> AppServerBridge.ShutdownToken? {
        let box = UnloadCompletionBox()
        let outcome = withLock {
            () -> (process: Process?,
                   daemonToken: AppServerBridge.ShutdownToken?,
                   failedPending: [CheckedContinuation<[String: Any], Error>],
                   unloadRPCID: Int?,
                   unloadToken: UInt64?,
                   unloadGeneration: UInt64?,
                   unloadThreadID: String?) in
            leases.removeValue(forKey: bridgeID)
            pruneDeadLeasesLocked()
            if let threadID {
                if let owner = threadOwners[threadID]?.value, ObjectIdentifier(owner) == bridgeID {
                    threadOwners.removeValue(forKey: threadID)
                }
                childToRootThread = childToRootThread.filter { $0.value != threadID }
            }
            var failedPending: [CheckedContinuation<[String: Any], Error>] = []
            for (rpcID, entry) in pending where entry.bridgeID == bridgeID {
                pending.removeValue(forKey: rpcID)
                if let cont = entry.continuation { failedPending.append(cont) }
            }

            if leases.isEmpty {
                let token = stopProcessLocked(reason: "app-server shut down")
                return (token?.process, token, failedPending, nil, nil, nil, nil)
            }

            guard let proc = process, let threadID, !threadID.isEmpty else {
                return (process, nil, failedPending, nil, nil, nil, nil)
            }
            // 同 threadId 已有在途卸载时直接复挂到该栅栏，避免重复发请求。
            if var existing = pendingUnloads[threadID] {
                existing.boxes.append(box)
                pendingUnloads[threadID] = existing
                return (proc, nil, failedPending, nil, existing.token, nil, threadID)
            }
            let rpcID = nextID
            nextID += 1
            unloadSeq &+= 1
            let token = unloadSeq
            let generation = processGeneration
            pendingUnloads[threadID] = PendingUnload(token: token, waiters: [:], boxes: [box])
            pending[rpcID] = PendingRequest(bridgeID: nil, continuation: nil) { [weak self] result in
                self?.finishPendingUnload(threadID: threadID, token: token, result: result.map { _ in () })
            }
            return (proc, nil, failedPending, rpcID, token, generation, threadID)
        }

        for cont in outcome.failedPending {
            cont.resume(throwing: AppServerBridge.AppServerError.rpc("app-server shut down"))
        }

        if let daemonToken = outcome.daemonToken {
            try? daemonToken.stdin?.close()
            return daemonToken
        }

        guard let proc = outcome.process,
              let threadID = outcome.unloadThreadID else { return nil }

        // 卸载栅栏已在锁内同步登记；实际 stdin 写入移至后台并校验代际，避免主线程被写锁或管道背压卡住。
        if let rpcID = outcome.unloadRPCID,
           let unloadToken = outcome.unloadToken,
           let generation = outcome.unloadGeneration {
            enqueueAsyncUnloadWrite(threadID: threadID, rpcID: rpcID, token: unloadToken, generation: generation)
        }
        return AppServerBridge.ShutdownToken(process: proc, stdin: nil) { grace in
            box.wait(grace: grace)
        }
    }

    private func enqueueAsyncUnloadWrite(threadID: String, rpcID: Int, token: UInt64, generation: UInt64) {
        // 超时与响应竞争同一个卸载令牌，迟到响应不能释放新线程的等待者。
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self else { return }
            let expired = self.withLock {
                guard self.processGeneration == generation, self.pendingUnloads[threadID]?.token == token
                else { return false }
                return self.pending.removeValue(forKey: rpcID) != nil
            }
            if expired {
                self.finishPendingUnload(threadID: threadID, token: token,
                                         result: .failure(AppServerBridge.AppServerError.rpc("线程卸载超时")))
            }
        }
        unloadWriteQueue.async { [weak self] in
            guard let self else { return }
            let wrote = self.writeMessage(
                ["method": RPCMethod.threadUnsubscribe.rawValue, "id": rpcID,
                 "params": ["threadId": threadID, "unload": true]],
                expectedGeneration: generation
            )
            if !wrote {
                let staleProcess = self.withLock { () -> Bool in
                    guard self.processGeneration == generation else { return true }
                    _ = self.pending.removeValue(forKey: rpcID)
                    return false
                }
                let result: Result<Void, Error> = staleProcess
                    ? .success(())
                    : .failure(AppServerBridge.AppServerError.rpc("写入 thread/unsubscribe 失败"))
                self.finishPendingUnload(threadID: threadID, token: token, result: result)
            }
        }
    }

    private func finishPendingUnload(threadID: String, token: UInt64, result: Result<Void, Error>) {
        let entry = withLock { () -> PendingUnload? in
            guard let current = pendingUnloads[threadID], current.token == token else { return nil }
            return pendingUnloads.removeValue(forKey: threadID)
        }
        guard let entry else { return }
        let ok: Bool
        switch result {
        case .success: ok = true
        case .failure: ok = false
        }
        for box in entry.boxes { box.finish(succeeded: ok) }
        for waiter in entry.waiters.values { waiter.resume(with: result) }
    }

    private func forceBeginShutdown() -> AppServerBridge.ShutdownToken? {
        let token = withLock { stopProcessLocked(reason: "app-server shut down") }
        try? token?.stdin?.close()
        return token
    }

    // MARK: - JSON-RPC Primitives

    func request(_ method: String, _ params: [String: Any], for bridge: AppServerBridge?,
                 expectedGeneration: UInt64? = nil) async throws -> [String: Any] {
        let bridgeID = bridge.map(ObjectIdentifier.init)
        let id = withLock { () -> Int? in
            if let expected = expectedGeneration, processGeneration != expected { return nil }
            let n = nextID; nextID += 1; return n
        }
        guard let id else {
            throw AppServerBridge.AppServerError.rpc("app-server 已切换进程代际")
        }
        return try await withCheckedThrowingContinuation { cont in
            let registered = withLock { () -> Bool in
                if let expected = expectedGeneration, processGeneration != expected { return false }
                pending[id] = PendingRequest(bridgeID: bridgeID, continuation: cont, onComplete: nil)
                return true
            }
            guard registered else {
                cont.resume(throwing: AppServerBridge.AppServerError.rpc("app-server 已切换进程代际"))
                return
            }
            if method == RPCMethod.threadUnsubscribe.rawValue || method == RPCMethod.threadBackgroundTerminalsStop.rawValue {
                DispatchQueue.global().asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self else { return }
                    let waiter = self.withLock { self.pending.removeValue(forKey: id)?.continuation }
                    waiter?.resume(throwing: AppServerBridge.AppServerError.rpc("内核未确认操作：\(method)"))
                }
            }
            if !writeMessage(["method": method, "id": id, "params": params],
                             expectedGeneration: expectedGeneration) {
                let c = withLock { pending.removeValue(forKey: id)?.continuation }
                c?.resume(throwing: AppServerBridge.AppServerError.rpc("写入 app-server stdin 失败"))
            }
        }
    }

    func notify(_ method: String, _ params: [String: Any], expectedGeneration: UInt64? = nil) {
        writeMessage(["method": method, "params": params], expectedGeneration: expectedGeneration)
    }

    func sendInterrupt(thread: String, turn: String, expectedGeneration: UInt64? = nil) {
        let id = withLock { () -> Int? in
            if let expected = expectedGeneration, processGeneration != expected { return nil }
            let n = nextID; nextID += 1; return n
        }
        guard let id else { return }
        writeMessage(["method": RPCMethod.turnInterrupt.rawValue, "id": id,
                      "params": ["threadId": thread, "turnId": turn]],
                     expectedGeneration: expectedGeneration)
    }

    @discardableResult
    func writeMessage(_ obj: [String: Any], expectedGeneration: UInt64? = nil) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else { return false }
        let handle = withLock { () -> FileHandle? in
            if let expected = expectedGeneration, processGeneration != expected { return nil }
            return stdinHandle
        }
        guard let handle else { return false }
        writeLock.lock(); defer { writeLock.unlock() }
        if let expected = expectedGeneration, withLock({ processGeneration != expected }) {
            return false
        }
        do { try handle.write(contentsOf: Data((line + "\n").utf8)); return true }
        catch { return false }
    }

    // MARK: - Process Launch & Reader

    private func launchAndHandshake(generation: UInt64, workingDirectory: URL) async throws {
        let fingerprint = EnvFingerprint.current()
        let process = Process()
        process.executableURL = binaryURL
        process.currentDirectoryURL = workingDirectory
        process.arguments = daemonLaunchArguments()

        var env = ProcessInfo.processInfo.environment.merging(AppPaths.learnedEnvironment) { _, new in new }
        env["WAI_APP_SERVER_DISABLE_MANAGED_CONFIG"] = "1"
        env["no_proxy"] = "127.0.0.1,localhost"
        env["NO_PROXY"] = "127.0.0.1,localhost"
        if env["RUST_LOG"] == nil { env["RUST_LOG"] = "wai_memories_write=info" }
        if let proxy = fingerprint.proxyURL { env[ProxySettings.envVar] = proxy }
        for (k, v) in fingerprint.webSearchEnv { env[k] = v }
        for (k, v) in fingerprint.imageGenEnv { env[k] = v }
        env["WAI_CURSOR_SINK"] = "http://127.0.0.1:\(fingerprint.evolvePort)/overlay/cursor"
        if let tools = fingerprint.toolsDir { env["WAI_ISLAND_TOOLS_DIR"] = tools }
        env["WAI_EVOLVE_PORT"] = String(fingerprint.evolvePort)
        if fingerprint.computerUseEnabled {
            let p = fingerprint.computerUsePort == 0 ? 8791 : fingerprint.computerUsePort
            env["WAI_OMNIPARSER_URL"] = "127.0.0.1:\(p)"
            env["WAI_OMNIPARSER_MODELS"] = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".wai/omniparser").path
        } else {
            env["WAI_OMNIPARSER"] = "0"
        }
        process.environment = env

        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        let logPath = "/tmp/wai-app-server.log"
        FileManager.default.createFile(atPath: logPath, contents: nil)
        process.standardError = FileHandle(forWritingAtPath: logPath) ?? FileHandle.nullDevice
        process.standardOutput = stdout

        try process.run()
        KernelPeers.register(process)

        let adopted = withLock { () -> Bool in
            guard processGeneration == generation else { return false }
            self.process = process
            self.stdinHandle = stdin.fileHandleForWriting
            self.activeFingerprint = fingerprint
            return true
        }
        guard adopted else {
            let token = AppServerBridge.ShutdownToken(process: process, stdin: stdin.fileHandleForWriting,
                                                      threadUnloadWait: nil)
            Task.detached { AppServerBridge.awaitShutdown(token) }
            throw AppServerBridge.AppServerError.rpc("app-server shut down")
        }

        startReader(stdout.fileHandleForReading, generation: generation)

        _ = try await request(RPCMethod.initialize.rawValue, [
            "clientInfo": ["name": "wai-island", "version": "0.1"],
            "capabilities": ["experimentalApi": true],
        ], for: nil)
        notify(RPCMethod.initialized.rawValue, [:])
    }

    private func daemonLaunchArguments() -> [String] {
        var args: [String] = []
        let roots = AppServerBridge.sandboxWritableRoots()
        let encodedRoots = roots.map { "\"\($0)\"" }.joined(separator: ",")
        args += ["-c", "sandbox_workspace_write.writable_roots=[\(encodedRoots)]"]
        args += ["-c", "memories.startup_pipeline=false"]
        args += ["-c", "memories.root=\"\(MemorySummary.directory.path)\""]
        args += ["-c", "features.default_mode_request_user_input=true"]
        args += ["-c", "features.multi_agent_v2=true"]
        args += ["-c", "features.deferred_tool_loading=true"]
        // 守护进程默认挂载内置 waisland MCP 地址，确保未建线程前设置页也能查到内置服务；
        // 各会话线程启动时再用各自的 `/mcp/s/<sessionKey>` 覆写。
        args += ["-c", "mcp_servers.waisland.url=\"http://127.0.0.1:\(EventKitHTTPServer.port)/mcp\""]
        if WebSearchSettings.enabled() {
            args += ["-c", "\(WebSearchSettings.featureOverride)=true"]
        }
        return args
    }

    private func startReader(_ handle: FileHandle, generation: UInt64) {
        var buffer = Data()
        handle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                self?.handleServerExit(generation: generation)
                return
            }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard !lineData.isEmpty, let line = String(data: lineData, encoding: .utf8),
                      let self else { continue }
                self.dispatch(line, generation: generation)
            }
        }
        withLock { stdoutHandle = handle }
    }

    private func handleServerExit(generation: UInt64) {
        let (pendingNow, unloadsNow, waiters, bridges) = withLock {
            () -> ([CheckedContinuation<[String: Any], Error>],
                   [PendingUnload],
                   [CheckedContinuation<UInt64, Error>],
                   [AppServerBridge]) in
            guard processGeneration == generation else { return ([], [], [], []) }
            processGeneration &+= 1
            let p = pending.values.compactMap(\.continuation)
            let u = Array(pendingUnloads.values)
            let w = startWaiters
            let b = leases.values.compactMap(\.value)
            pending = [:]; pendingUnloads = [:]; startWaiters = []; leases = [:]; threadOwners = [:]; childToRootThread = [:]; earlyTerminalThreads = []
            process = nil; stdinHandle = nil; stdoutHandle = nil
            startState = .stopped; activeFingerprint = nil; pendingEnvRestart = false
            return (p, u, w, b)
        }
        for cont in pendingNow {
            cont.resume(throwing: AppServerBridge.AppServerError.rpc("wai 内核进程已退出"))
        }
        for unload in unloadsNow {
            for box in unload.boxes { box.finish(succeeded: true) }
            for waiter in unload.waiters.values { waiter.resume(returning: ()) }
        }
        for waiter in waiters {
            waiter.resume(throwing: AppServerBridge.AppServerError.rpc("wai 内核进程已退出"))
        }
        for bridge in bridges {
            bridge.handleDaemonExit(generation: generation)
        }
    }

    private func stopProcessLocked(reason: String) -> AppServerBridge.ShutdownToken? {
        let proc = process
        let stdin = stdinHandle
        let stdout = stdoutHandle
        let pendingNow = pending.values.compactMap(\.continuation)
        let unloadsNow = Array(pendingUnloads.values)
        let waiters = startWaiters
        process = nil; stdinHandle = nil; stdoutHandle = nil
        startState = .stopped; startWaiters = []; activeFingerprint = nil
        pending = [:]; pendingUnloads = [:]; threadOwners = [:]; childToRootThread = [:]; earlyTerminalThreads = []
        processGeneration &+= 1

        stdout?.readabilityHandler = nil
        let err = AppServerBridge.AppServerError.rpc(reason)
        if !pendingNow.isEmpty || !waiters.isEmpty || !unloadsNow.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                for cont in pendingNow { cont.resume(throwing: err) }
                for waiter in waiters { waiter.resume(throwing: err) }
                for unload in unloadsNow {
                    for box in unload.boxes { box.finish(succeeded: true) }
                    for waiter in unload.waiters.values { waiter.resume(returning: ()) }
                }
            }
        }
        guard let proc else { return nil }
        return AppServerBridge.ShutdownToken(process: proc, stdin: stdin, threadUnloadWait: nil)
    }

    // MARK: - Dispatch & Routing

    private func dispatch(_ line: String, generation: UInt64) {
        guard withLock({ processGeneration == generation }) else { return }
        guard let data = line.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }

        let method = msg["method"] as? String
        let id = msg["id"] as? Int

        if method == nil, let id {
            let entry = withLock { () -> PendingRequest? in
                guard processGeneration == generation else { return nil }
                return pending.removeValue(forKey: id)
            }
            if let entry {
                let outcome: Result<[String: Any], Error>
                if let result = msg["result"] as? [String: Any] {
                    outcome = .success(result)
                } else {
                    outcome = .failure(AppServerBridge.AppServerError.rpc(String(describing: msg["error"])))
                }
                entry.onComplete?(outcome)
                entry.continuation?.resume(with: outcome)
            }
            return
        }

        guard let method else { return }
        let params = msg["params"] as? [String: Any] ?? [:]

        // 子智能体线程创建通知带 parentThreadId，先建立子→父归属映射再转发给父会话。
        if method == RPCMethod.threadStarted.rawValue,
           let threadInfo = params["thread"] as? [String: Any],
           let childID = threadInfo["id"] as? String, !childID.isEmpty,
           let parentID = threadInfo["parentThreadId"] as? String, !parentID.isEmpty {
            registerChildThread(childID, parent: parentID)
        }

        let target = resolveTargetBridge(params: params)
        if let target {
            target.handleDaemonMessage(generation: generation, id: id, method: method, params: params)
            return
        }

        if id == nil,
           (method == RPCMethod.turnCompleted.rawValue || method == RPCMethod.threadClosed.rawValue),
           let tid = (params["threadId"] as? String) ?? ((params["thread"] as? [String: Any])?["id"] as? String),
           !tid.isEmpty {
            withLock {
                if !earlyTerminalThreads.contains(tid) {
                    earlyTerminalThreads.append(tid)
                    if earlyTerminalThreads.count > 256 { earlyTerminalThreads.removeFirst() }
                }
            }
        }

        if let id {
            replyOrphanedServerRequest(id: id, method: method, generation: generation)
        }
    }

    private func resolveTargetBridge(params: [String: Any]) -> AppServerBridge? {
        let identity = EventIdentity(params)
        let eventThreadID = identity.thread
        let eventTurnID = identity.turn

        return withLock { () -> AppServerBridge? in
            if let tid = eventThreadID, !tid.isEmpty {
                let root = resolveRootThreadLocked(tid)
                if let owner = threadOwners[root]?.value { return owner }
                if let owner = threadOwners[tid]?.value { return owner }
                // 明确携带 threadId 却无归属（如已关闭会话的在途请求）绝不回退给其他会话。
                return nil
            }
            let liveBridges = leases.values.compactMap(\.value)
            if let turnID = eventTurnID, !turnID.isEmpty,
               let match = liveBridges.first(where: { $0.ownsTurn(turnID) }) {
                return match
            }
            // 仅在消息缺少 threadId（如极简测试假内核）且仅挂有一条桥时兜底投递。
            if liveBridges.count == 1 {
                return liveBridges[0]
            }
            return nil
        }
    }

    private func resolveRootThreadLocked(_ threadID: String) -> String {
        var cur = threadID
        var visited = Set<String>()
        while let parent = childToRootThread[cur], !visited.contains(parent) {
            visited.insert(cur)
            cur = parent
        }
        return cur
    }

    private func pruneDeadLeasesLocked() {
        leases = leases.filter { $0.value.value != nil }
        threadOwners = threadOwners.filter { $0.value.value != nil }
    }

    private func replyOrphanedServerRequest(id: Int, method: String, generation: UInt64) {
        writeMessage(ServerCall.cancel(id, method), expectedGeneration: generation)
    }
}
