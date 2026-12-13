import Foundation

/// 学到的数据(知识库、技能、侧聊记忆、活动流)都放在 `~/.wai/evolve/` 下。
/// 老安装的目录在 App 启动时、起任何进程之前同卷改名搬过去,全部到位才写 `.layout`。
/// 内核的 `learned_data_dir` 用同一条规则找目录。
enum DataLayout {
    static let names = ["wiki", "skills", "skills_disabled", "sidechats", "skysight"]

    /// 这次启动没搬成的原因,主会话起来后提示一次。
    private(set) static var problem: String?

    static var waiHome: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wai", isDirectory: true)
    }

    /// 没写标记时,还在原处的目录继续用原处:新旧都有也不会读到空的那份。
    static func directory(_ name: String, in home: URL = waiHome) -> URL {
        let fm = FileManager.default
        let evolve = home.appendingPathComponent("evolve", isDirectory: true)
        let moved = evolve.appendingPathComponent(name, isDirectory: true)
        let legacy = home.appendingPathComponent(name, isDirectory: true)
        return isDone(home) || (fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: legacy.path)) ? moved : legacy
    }

    private static func isDone(_ home: URL) -> Bool {
        FileManager.default.fileExists(atPath: home.appendingPathComponent("evolve/.layout").path)
    }

    /// 只由 App 启动入口调用。指到夹具目录的运行(离屏出图、自检)不碰真实数据。
    static func migrateAtLaunch() {
        let env = ProcessInfo.processInfo.environment
        let overrides = ["WAI_HOME", "WAI_EVOLVE_ROOT", "WAI_SKILLS_ROOT", "WAI_SKYSIGHT_ROOT", "WAI_WIKI_ROOT"]
        guard overrides.allSatisfy({ env[$0]?.isEmpty != false }) else { return }
        guard !isDone(waiHome) else { return }
        guard !backgroundToolsRunning() else {
            problem = "⚠️ 上次的后台任务还没结束,这次没有迁移学习数据,下次启动再迁移。数据都在原位置,照常可用。"
            return
        }
        problem = migrate(home: waiHome)
    }

    /// 搬完或无事可做返回 nil。新旧位置都有同名目录时一个都不动。
    static func migrate(home: URL) -> String? {
        guard !isDone(home) else { return nil }
        let fm = FileManager.default
        let evolve = home.appendingPathComponent("evolve", isDirectory: true)
        let pending = names.filter { fm.fileExists(atPath: home.appendingPathComponent($0).path) }
        let clashing = pending.filter { fm.fileExists(atPath: evolve.appendingPathComponent($0).path) }
        guard clashing.isEmpty else {
            return "⚠️ 学习数据没有迁移:\(clashing.joined(separator: "、")) 在新旧位置都有内容。什么都没动,继续用原位置。"
        }
        do {
            try fm.createDirectory(at: evolve, withIntermediateDirectories: true)
            for name in pending {
                let from = home.appendingPathComponent(name).path
                let to = evolve.appendingPathComponent(name).path
                guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {
                    return "⚠️ 学习数据迁移到 \(name) 时停下了:\(String(cString: strerror(errno)))。没搬的目录继续用原位置,下次启动接着搬。"
                }
            }
            try Data("1\n".utf8).write(to: evolve.appendingPathComponent(".layout"), options: .atomic)
        } catch {
            return "⚠️ 学习数据迁移没有完成:\(error.localizedDescription)。下次启动接着搬。"
        }
        return nil
    }

    /// 上一个 App 留下的内核或学习脚本还在写旧路径时不能搬。退出时它们要收尾,等一小会儿。
    private static func backgroundToolsRunning() -> Bool {
        let pattern = "WAI\\.app/Contents/Helpers/wai-app-server|[Pp]ython.*/tools/(evolve|skysight|wiki|runtime)/"
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            probe.arguments = ["-f", pattern]
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            guard (try? probe.run()) != nil else { return true }
            probe.waitUntilExit()
            if probe.terminationStatus == 1 { return false }
        }
        return true
    }
}
