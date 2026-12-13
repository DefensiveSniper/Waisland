import Foundation

/// 收件箱目录轮询:每 60 秒列一次 `<inbox>/proposals` 与 `<inbox>/raw` 的文件名,出现新名字就
/// 提前触发一次 tick(不等 30 分钟)。只列目录不读文件——Drive「在线访问」模式下读文件会触发下载。
/// 不依赖文件系统事件:Google Drive 的 File Provider 把远端新文件落到本地时是否发事件不可依赖,
/// 列目录在任何同步模式下都成立。inbox 根与 `wk_common.inbox_root` 同规则。
@MainActor
final class WikiInboxWatcher {
    static let shared = WikiInboxWatcher()
    private static let interval: TimeInterval = 60

    private var timer: Timer?
    /// 上一次看到的文件名;nil = 还没列过(第一次只记录,不触发)。
    private var seen: Set<String>?
    private var seenRoot = ""

    private init() {}

    func start() {
        stop()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in WikiInboxWatcher.shared.scan() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        scan()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        seen = nil
    }

    /// 换 Drive 目录或开关知识库后调:重新建立文件名快照。
    func reset() { seen = nil }

    private func scan() {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled),
              let config = Self.config(), config.enabled else { seen = nil; return }
        let root = config.inboxRoot
        if root != seenRoot { seen = nil; seenRoot = root }
        Task.detached(priority: .utility) {
            let names = Self.list(root)
            await MainActor.run { WikiInboxWatcher.shared.compare(names, root: root) }
        }
    }

    private func compare(_ names: Set<String>, root: String) {
        guard root == seenRoot else { return }
        defer { seen = names }
        guard let seen else { return }
        if !names.subtracting(seen).isEmpty {
            WikiTickScheduler.shared.kick(after: 35)
        }
    }

    nonisolated private static func list(_ root: String) -> Set<String> {
        var out = Set<String>()
        let fm = FileManager.default
        for sub in ["proposals", "raw"] {
            let dir = (root as NSString).appendingPathComponent(sub)
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where !name.hasPrefix(".") && !name.hasSuffix(".tmp") {
                out.insert(sub + "/" + name)
            }
        }
        return out
    }

    struct Config {
        var enabled: Bool
        var inboxRoot: String
    }

    /// 读 `~/.wai/evolve/wiki/config.json`(WAI_WIKI_ROOT 可覆盖):Drive 路径是可写的绝对路径时收件箱在 Drive,否则在本地。
    nonisolated static func config() -> Config? {
        let wikiRoot = AppPaths.wikiRoot.path
        let path = (wikiRoot as NSString).appendingPathComponent("config.json")
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let enabled = obj["enabled"] as? Bool ?? false
        let drive = ((obj["drive_path"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let drivePath = (drive as NSString).expandingTildeInPath
        if drivePath.hasPrefix("/"), FileManager.default.isWritableFile(atPath: drivePath) {
            return Config(enabled: enabled, inboxRoot: (drivePath as NSString).appendingPathComponent("inbox"))
        }
        return Config(enabled: enabled, inboxRoot: (wikiRoot as NSString).appendingPathComponent("inbox"))
    }
}
