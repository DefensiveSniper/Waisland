import Foundation

/// App 内 6 小时 evolve 调度器；只在 Waisland 进程存活期间存在。
@MainActor
final class EvolveAutomationScheduler {
    static let shared = EvolveAutomationScheduler()
    private static let interval: TimeInterval = 6 * 60 * 60

    private var timer: Timer?

    private init() {}

    /// 一次性继承旧 LaunchAgent 的开启状态并持续清理 plist；已保存的新开关永不被残留 plist 覆盖。
    func migrateLegacyLaunchAgentIfNeeded() {
        let plist = NSString(string: "~/Library/LaunchAgents/com.wai.evolve.plist")
            .expandingTildeInPath
        let defaults = UserDefaults.standard
        let legacyInstalled = FileManager.default.fileExists(atPath: plist)
        Self.migrateLegacyPreference(in: defaults, legacyInstalled: legacyInstalled)
        guard legacyInstalled else { return }

        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["unload", plist]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline { usleep(50_000) }
            if process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(atPath: plist)
        }
    }

    /// 只在首次升级且确实存在旧任务时继承状态；用户已保存的选择拥有最高优先级。
    nonisolated static func migrateLegacyPreference(
        in defaults: UserDefaults,
        legacyInstalled: Bool
    ) {
        guard !defaults.bool(forKey: SettingsKeys.evolveAutomationMigrated) else { return }
        if legacyInstalled,
           defaults.object(forKey: SettingsKeys.evolveAutomationEnabled) == nil {
            defaults.set(
                defaults.bool(forKey: SettingsKeys.evolveEnabled),
                forKey: SettingsKeys.evolveAutomationEnabled
            )
        }
        // 即使首次升级时没有 plist 也关闭迁移窗口，防止日后恢复的残留文件改写新设置。
        defaults.set(true, forKey: SettingsKeys.evolveAutomationMigrated)
    }

    /// 仅当学习总闸和自动化开关同时开启时启动 App 内 Timer。
    func startIfEnabled() {
        stop()
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: SettingsKeys.evolveEnabled),
              defaults.bool(forKey: SettingsKeys.evolveAutomationEnabled) else { return }

        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            EvolvePipelineRunner.shared.run()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// 保存用户选择、刷新 Timer，并在开启时立即固结一次。
    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: SettingsKeys.evolveAutomationEnabled)
        if enabled && UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled) {
            EvolvePipelineRunner.shared.run()
        }
        startIfEnabled()
    }

    /// 应用学习总闸变化；关闭时同步清掉自动化并回收正在运行的 pipeline。
    func setMasterEnabled(_ enabled: Bool) {
        if !enabled {
            UserDefaults.standard.set(false, forKey: SettingsKeys.evolveAutomationEnabled)
            EvolvePipelineRunner.shared.stopAll()
        }
        startIfEnabled()
    }

    /// 停止后续 App 内定时触发。
    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
