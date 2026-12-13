import Foundation

/// 设置 ▸ 智能体里一家智能体的 hook 安装状态。
enum HookInstallStatus: Equatable {
    case notInstalled
    case installed
    /// 有 WAI 的条目,但与当前要装的不一致(helper 路径变了、事件表变了)。
    case outdated
    /// Codex:条目已写入,其中 `pending` 条还没在 Codex 里确认信任。
    case needsTrust(pending: Int)
    /// DeepSeek Harness:~/.dsh/profiles 下一个 profile 都没有(没装 Harness)。
    case bridgeMissing
    /// 配置文件存在但解析失败;不会改写它。
    case unreadable(String)
}

enum HookInstallError: Error, Equatable, CustomStringConvertible {
    case unreadable(path: String, reason: String)
    case unsupportedLayout(path: String, reason: String)

    var description: String {
        switch self {
        case .unreadable(let path, let reason): return "\(path) 无法解析:\(reason)"
        case .unsupportedLayout(let path, let reason): return "\(path) 的格式不支持自动修改:\(reason)"
        }
    }
}

/// 一次安装或卸载要落到磁盘上的全部改动;`diff` 给用户确认用。
struct HookInstallPlan: Equatable {
    struct FileChange: Equatable {
        let url: URL
        let before: Data?
        /// nil 表示删除该文件。
        let after: Data?
        var isNoop: Bool { before == after }
    }

    var files: [FileChange]
    /// 需要用户知道的附带影响(如 Codex 需要确认信任)。
    var notes: [String] = []

    var isNoop: Bool { files.allSatisfy(\.isNoop) }

    var diff: String {
        files.filter { !$0.isNoop }.map { change in
            let path = (change.url.path as NSString).abbreviatingWithTildeInPath
            let before = change.before.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let after = change.after.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let header = change.before == nil ? "新建 \(path)"
                : change.after == nil ? "删除 \(path)" : "修改 \(path)"
            return header + "\n" + LineDiff.render(before: before, after: after)
        }.joined(separator: "\n")
    }

    /// 先备份再原子替换;返回本次生成的备份文件。
    @discardableResult
    func write(backup: Bool, now: Date = Date()) throws -> [URL] {
        var backups: [URL] = []
        for change in files where !change.isNoop {
            if backup, let made = try HookFileIO.backup(change.url, now: now) { backups.append(made) }
            if let after = change.after {
                try HookFileIO.atomicWrite(after, to: change.url)
            } else {
                try HookFileIO.remove(change.url)
            }
        }
        return backups
    }
}

protocol HookInstaller {
    var source: HookSource { get }
    func status() -> HookInstallStatus
    /// 安装后的完整内容;已装好时 `isNoop`。
    func plan() throws -> HookInstallPlan
    /// 只去掉命令指向 wai-hook 的条目。
    func uninstallPlan() throws -> HookInstallPlan
}

extension HookInstaller {
    @discardableResult
    func apply(backup: Bool = true) throws -> [URL] { try plan().write(backup: backup) }

    @discardableResult
    func uninstall(backup: Bool = true) throws -> [URL] { try uninstallPlan().write(backup: backup) }
}

// MARK: - Helper 与命令

enum HookHelper {
    static let binaryName = "wai-hook"

    /// 打包后在 App 的 Helpers 目录;从源码运行时与主程序同在 SwiftPM 的产物目录。
    static func resolve(bundle: Bundle = .main,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let override = environment["WAI_HOOK_BINARY"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(binaryName)"))
        if let exe = bundle.executableURL?.resolvingSymlinksInPath() {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent(binaryName))
        }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// helper 不在(App 被删或移动)时静默成功,宿主不会在每次工具调用时报 hook 错误。
    static func command(helper: String, source: HookSource) -> String {
        let quoted = "\"" + helper
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`") + "\""
        let script = "[ -x \(quoted) ] && \(quoted) --source \(source.rawValue); exit 0"
        return "/bin/sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 命令里任一词的最后一段路径是 `wai-hook`,就算 WAI 的条目(新旧 helper 路径都认)。
    static func isWaiHookCommand(_ command: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\";&|()"))
        return command.components(separatedBy: separators).contains {
            !$0.isEmpty && ($0 as NSString).lastPathComponent == binaryName
        }
    }
}

// MARK: - 文件读写

enum HookFileIO {
    static func read(_ url: URL) -> Data? {
        try? Data(contentsOf: url.resolvingSymlinksInPath())
    }

    /// `<file>.wai-backup-<yyyyMMdd-HHmmss>`,权限与原文件相同(配置里可能有密钥)。
    static func backup(_ url: URL, now: Date) throws -> URL? {
        let target = url.resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: target) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var dest = URL(fileURLWithPath: target.path + ".wai-backup-\(stamp)")
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = URL(fileURLWithPath: target.path + ".wai-backup-\(stamp)-\(n)")
            n += 1
        }
        try data.write(to: dest, options: .withoutOverwriting)
        if let mode = permissions(of: target) { chmod(dest.path, mode) }
        return dest
    }

    /// 写到软链接指向的真实文件,保留原权限;新文件默认 0600。
    static func atomicWrite(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let mode = permissions(of: target) ?? 0o600
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).wai-tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: .withoutOverwriting)
            chmod(temp.path, mode)
            guard rename(temp.path, target.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    static func remove(_ url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        try FileManager.default.removeItem(at: target)
    }

    private static func permissions(of url: URL) -> mode_t? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return st.st_mode & 0o7777
    }
}

// MARK: - 行级 diff

enum LineDiff {
    /// 统一 diff 风格的改动块,每块前后各带 `context` 行上下文。
    static func render(before: String, after: String, context: Int = 2) -> String {
        let a = before.isEmpty ? [] : before.components(separatedBy: "\n")
        let b = after.isEmpty ? [] : after.components(separatedBy: "\n")
        let ops = diff(a, b)
        var keep = [Bool](repeating: false, count: ops.count)
        for (i, op) in ops.enumerated() where op.0 != " " {
            for j in max(0, i - context)...min(ops.count - 1, i + context) { keep[j] = true }
        }
        var lines: [String] = []
        var skipped = false
        for (i, op) in ops.enumerated() {
            if keep[i] {
                if skipped { lines.append("…") }
                lines.append("\(op.0) \(op.1)")
                skipped = false
            } else {
                skipped = true
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func diff(_ a: [String], _ b: [String]) -> [(Character, String)] {
        let n = a.count, m = b.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var ops: [(Character, String)] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                ops.append((" ", a[i])); i += 1; j += 1
            } else if j < m, i == n || lcs[i][j + 1] >= lcs[i + 1][j] {
                ops.append(("+", b[j])); j += 1
            } else {
                ops.append(("-", a[i])); i += 1
            }
        }
        return ops
    }
}
