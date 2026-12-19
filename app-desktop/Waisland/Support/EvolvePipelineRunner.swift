import Foundation

extension Notification.Name {
    /// 一轮 evolve pipeline 成功退出，磁盘上的固结快照已经可以重新读取。
    static let evolvePipelineDidFinish = Notification.Name("wai.evolvePipelineDidFinish")
}

/// 统一管理 App 拉起的 evolve pipeline 子进程。
/// generation 把「排队、spawn、注册、停止」串成同一生命周期，避免退出瞬间漏出孤儿进程。
final class EvolvePipelineRunner: @unchecked Sendable {
    static let shared = EvolvePipelineRunner()

    private let queue = DispatchQueue(label: "wai.evolve.pipeline", qos: .background)
    private let lock = NSLock()
    private var pending: [UUID: DispatchWorkItem] = [:]
    private var processes: [UUID: Process] = [:]
    private var generation: UInt64 = 0
    private var shuttingDown = false
    /// 上一次单独起记忆抽取的时刻;从启动算起(启动那一轮学习管线末尾会抽一次)。
    private var lastExtractAt = Date()
    static let extractInterval: TimeInterval = 3600

    private init() {}

    /// 延迟启动一轮完整固结；总闸关闭时在真正 spawn 前再次拒绝。
    func run(after delay: TimeInterval = 0) {
        schedule(arguments: ["--quiet"], after: delay, requiresLearningEnabled: true)
    }

    /// 仅重建派生的 COOKBOOK；用户删除数据后即使学习总闸关闭也必须执行。
    func runRenderOnly(after delay: TimeInterval = 0) {
        schedule(arguments: ["--quiet", "--render-only"], after: delay,
                 requiresLearningEnabled: false)
    }

    /// 只重写内核注入的记忆摘要(`pipeline.py --summary-only`):设置变了要马上生效,不等学习锁。
    func renderMemorySummary(after delay: TimeInterval = 0) {
        schedule(arguments: ["--quiet", "--summary-only"], after: delay, requiresLearningEnabled: false)
    }

    /// 只跑记忆 Phase 1 抽取(`pipeline.py --extract-only`,随记忆传感器开关):不拿学习锁,
    /// 抽取自己有锁,与一轮学习末尾那次撞上就跳过。
    func extractMemories(after delay: TimeInterval = 0) {
        schedule(arguments: ["--quiet", "--extract-only"], after: delay, requiresLearningEnabled: false)
    }

    /// 分钟表每次都调:距上一次满一小时才真的起。
    func extractMemoriesIfDue(now: Date = Date()) {
        guard DisplayWake.isAwake else { return }
        let due = withLock { () -> Bool in
            guard now.timeIntervalSince(lastExtractAt) >= Self.extractInterval else { return false }
            lastExtractAt = now
            return true
        }
        if due { extractMemories() }
    }

    /// 只按当前 embedding 模型补齐或重建向量库(换模型、本地服务上线后)。只调 embedding、
    /// 不调模型,向量库有自己的锁,不挡学习一轮;recall 依赖它,所以不看学习总闸。
    func reindex(after delay: TimeInterval = 0) {
        schedule(arguments: ["--quiet", "--reindex"], after: delay,
                 requiresLearningEnabled: false)
    }

    /// 取消排队任务并终止已登记进程；递增 generation 让竞态中的 spawn 自行回收。
    func stopAll(permanent: Bool = false) {
        let snapshot = withLock { () -> ([DispatchWorkItem], [Process]) in
            shuttingDown = shuttingDown || permanent
            generation &+= 1
            let work = Array(pending.values)
            let running = Array(processes.values)
            pending.removeAll()
            processes.removeAll()
            return (work, running)
        }
        snapshot.0.forEach { $0.cancel() }
        Self.stopProcesses(snapshot.1, wait: permanent)
        if permanent { queue.sync {} }
    }

    /// 退出时并行通知独立脚本，共用一个等待期限。只处理本应用启动的进程。
    static func stopProcesses(_ processes: [Process], wait: Bool) {
        let active = processes.filter(\.isRunning)
        for process in active { process.terminate() }
        guard wait else { return }
        let deadline = DispatchTime.now() + 1
        for process in active where process.isRunning {
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            if process.isRunning, exited.wait(timeout: deadline) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    /// 创建受 generation 约束的可取消延迟任务。
    private func schedule(
        arguments: [String],
        after delay: TimeInterval,
        requiresLearningEnabled: Bool
    ) {
        let id = UUID()
        let scheduledGeneration = withLock { generation }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let scheduled = self.withLock { self.pending.removeValue(forKey: id) }
            guard scheduled?.isCancelled == false else { return }
            self.launch(arguments: arguments, requiresLearningEnabled: requiresLearningEnabled,
                        scheduledGeneration: scheduledGeneration)
        }
        let accepted = withLock { () -> Bool in
            guard !shuttingDown, generation == scheduledGeneration else { return false }
            pending[id] = item
            return true
        }
        guard accepted else { return }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 启动子进程并在 spawn 后复核 generation；若停止已发生，立即回收而不登记为活动进程。
    private func launch(
        arguments: [String],
        requiresLearningEnabled: Bool,
        scheduledGeneration: UInt64
    ) {
        if requiresLearningEnabled,
           !UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled) { return }
        guard let script = AppPaths.toolScript("evolve/pipeline.py") else {
            AppDelegate.logEK("evolve: 未找到打包的 evolve/pipeline.py,本轮跳过")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script] + arguments
        var environment = AppPaths.toolEnvironment()
        ToolModelEnvironment.applyBackgroundSummary(to: &environment)
        ToolModelEnvironment.applyDistill(to: &environment)
        // 记忆 Phase 1 抽取随记忆传感器开关,在 pipeline 起的后台内核里跑(evolve/extract.py)。
        // 合盖时的短暂唤醒里不起抽取(请求会被睡眠掐断),开盖后分钟表会补。
        if UserDefaults.standard.bool(forKey: SettingsKeys.memoriesSensorEnabled), DisplayWake.isAwake {
            environment["WAI_MEMORIES_EXTRACT"] = "1"
        }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = AppPaths.toolStderrHandle() ?? FileHandle.nullDevice
        let key = UUID()
        process.terminationHandler = { [weak self] finishedProcess in
            guard let self else { return }
            _ = self.withLock { self.processes.removeValue(forKey: key) }
            guard finishedProcess.terminationStatus == 0 else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .evolvePipelineDidFinish, object: nil)
            }
        }
        guard withLock({ generation == scheduledGeneration }) else { return }
        do {
            try process.run()
            let registered = withLock { () -> Bool in
                guard generation == scheduledGeneration, process.isRunning else { return false }
                processes[key] = process
                return true
            }
            if !registered { Self.stopProcesses([process], wait: withLock { shuttingDown }) }
        } catch {
            AppDelegate.logEK("evolve: 无法启动 pipeline: \(error)")
        }
    }

    /// 执行同步临界区；锁绝不跨异步工作持有。
    @inline(__always)
    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
}
