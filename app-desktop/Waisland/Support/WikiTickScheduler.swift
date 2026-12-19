import Foundation

/// 知识库的轻量定时消费:每 30 分钟跑一次 `wk_run.py tick`,只处理收件箱与队列。
///
/// 维护轮挂在 evolve pipeline 上,而 pipeline 只在启动时跑、6 小时开关默认关——不补这一层,
/// Drive 上的外部投稿和岛内 wiki_submit 要等到下次启动才处理。tick 没有待处理的东西就直接返回,
/// 不调模型;有活才合并并推送。与维护轮共用 run.lock,撞上就跳过。
/// 只在 Waisland 进程存活期间存在;前提是「启用自进化」开着(知识库随它运行)。
@MainActor
final class WikiTickScheduler {
    static let shared = WikiTickScheduler()
    private static let interval: TimeInterval = 30 * 60

    private var timer: Timer?
    private var pendingKicks: [DispatchWorkItem] = []
    private var running: Process?

    private init() {}

    func start() {
        stop()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in WikiTickScheduler.shared.runNow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop(wait: Bool = false) {
        timer?.invalidate()
        timer = nil
        pendingKicks.forEach { $0.cancel() }
        pendingKicks = []
        if let running { EvolvePipelineRunner.stopProcesses([running], wait: wait) }
        running = nil
    }

    /// 有新投稿或刚批准时提前跑;多次调用只保留最后一组(去抖)。
    /// 收件箱的「写稳」判定要两次扫描看到同一大小(或静置满 2 分钟),新文件第一次被看到时
    /// 只记大小不消费,所以跑两次:delay 秒一次,再隔 90 秒一次。
    func kick(after delay: TimeInterval = 45) {
        guard timer != nil else { return }
        pendingKicks.forEach { $0.cancel() }
        pendingKicks = [delay, delay + 90].map { at in
            let item = DispatchWorkItem { Task { @MainActor in WikiTickScheduler.shared.runNow() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + at, execute: item)
            return item
        }
    }

    private func runNow() {
        guard timer != nil else { return }
        guard UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled) else { return }
        if let running, running.isRunning { return }
        guard let script = AppPaths.toolScript("wiki/wk_run.py") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script, "tick"]
        var environment = AppPaths.toolEnvironment()
        ToolModelEnvironment.applyBackgroundSummary(to: &environment)
        ToolModelEnvironment.applyDistill(to: &environment)
        environment["WAI_EVOLVE_PORT"] = String(EventKitHTTPServer.port)
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = AppPaths.toolStderrHandle() ?? FileHandle.nullDevice
        process.terminationHandler = { _ in
            DispatchQueue.main.async {
                // 设置页的计数与待确认列表跟着刷新(与维护轮共用同一个通知)
                NotificationCenter.default.post(name: .evolvePipelineDidFinish, object: nil)
            }
        }
        do {
            try process.run()
            running = process
        } catch {
            AppDelegate.logEK("wiki: 无法启动 tick: \(error)")
        }
    }
}
