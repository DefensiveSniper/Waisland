import Foundation

/// 终端本地持久化记录:保存在 `AppPaths.terminalRoot`(默认 `~/.wai/terminal/`,目录 `0700`,文件 `0600`)。
/// - `sessions.json`:当前开着的终端索引
/// - `<session>-<uuid>/commands.jsonl`:按命令切好的记录(单个上限 20 MB)
/// - `<session>-<uuid>/screen.txt`:当前屏幕快照
/// - `<session>-<uuid>/state.json`:会话状态(`running`/`exited`/`closed`)
enum TerminalLogStore {
    static let maxCommandsFileBytes: UInt64 = 20 * 1024 * 1024
    static let maxClosedTotalBytes: UInt64 = 100 * 1024 * 1024
    static let maxClosedAge: TimeInterval = 7 * 86400

    enum Status: String, Codable, Equatable, Sendable {
        case running
        case exited
        case closed
    }

    struct SessionState: Codable, Equatable, Sendable {
        let session: String
        let tabId: UUID
        var cwd: String
        var pid: Int32
        var status: Status
        var exitCode: Int32?
        var isAlternateScreen: Bool
        var isBusy: Bool
        var isSelected: Bool
        let openedByWAI: Bool
        let startedAt: Date
        var endedAt: Date?
        var updatedAt: Date
        let dirName: String
    }

    struct IndexEntry: Codable, Equatable, Sendable {
        let session: String
        let tabId: UUID
        var title: String
        var cwd: String
        var pid: Int32
        var status: Status
        var isSelected: Bool
        var isBusy: Bool
        let openedByWAI: Bool
        var updatedAt: Date
        let dirName: String
    }

    struct IndexFile: Codable, Equatable, Sendable {
        var updatedAt: Date
        var sessions: [IndexEntry]
    }

    @MainActor
    private static var activeEntries: [UUID: IndexEntry] = [:]
    private static let indexQueue = DispatchQueue(label: "wai.terminal.index", qos: .utility)

    /// 单个终端实例(或其一次重启)对应的磁盘目录。
    final class SessionHandle {
        let root: URL
        let dirName: String
        let dir: URL
        let commandsFile: URL
        let screenFile: URL
        let stateFile: URL
        private let ioQueue = DispatchQueue(label: "wai.terminal.log-store", qos: .utility)

        init(root: URL = AppPaths.terminalRoot, sessionLabel: String, instanceID: UUID = UUID()) {
            self.root = root
            self.dirName = "\(sessionLabel)-\(instanceID.uuidString.lowercased())"
            self.dir = root.appendingPathComponent(dirName, isDirectory: true)
            self.commandsFile = dir.appendingPathComponent("commands.jsonl")
            self.screenFile = dir.appendingPathComponent("screen.txt")
            self.stateFile = dir.appendingPathComponent("state.json")
            TerminalLogStore.ensureSecureDirectory(root)
            TerminalLogStore.ensureSecureDirectory(dir)
        }

        func appendCommand(_ record: TerminalRecorder.CommandRecord, maxBytes: UInt64 = TerminalLogStore.maxCommandsFileBytes) {
            guard var lineData = try? JSONEncoder.terminalLog.encode(record) else { return }
            lineData.append(0x0A)
            ioQueue.async { [commandsFile, dir] in
                TerminalLogStore.ensureSecureDirectory(dir)
                TerminalLogStore.appendSecure(lineData, to: commandsFile)
                TerminalLogStore.trimCommandsIfNeeded(commandsFile, maxBytes: maxBytes)
            }
        }

        func writeScreen(_ text: String) {
            guard let data = text.data(using: .utf8) else { return }
            ioQueue.async { [screenFile, dir] in
                TerminalLogStore.ensureSecureDirectory(dir)
                TerminalLogStore.writeSecure(data, to: screenFile)
            }
        }

        func writeScreenSync(_ text: String) {
            guard let data = text.data(using: .utf8) else { return }
            ioQueue.sync {
                TerminalLogStore.ensureSecureDirectory(dir)
                TerminalLogStore.writeSecure(data, to: screenFile)
            }
        }

        func writeState(_ state: SessionState) {
            guard let data = try? JSONEncoder.terminalLog.encode(state) else { return }
            ioQueue.async { [stateFile, dir] in
                TerminalLogStore.ensureSecureDirectory(dir)
                TerminalLogStore.writeSecure(data, to: stateFile)
            }
        }

        func writeStateSync(_ state: SessionState) {
            guard let data = try? JSONEncoder.terminalLog.encode(state) else { return }
            ioQueue.sync {
                TerminalLogStore.ensureSecureDirectory(dir)
                TerminalLogStore.writeSecure(data, to: stateFile)
            }
        }

        func flush() {
            ioQueue.sync {}
        }

        func allCommands() -> [TerminalRecorder.CommandRecord] {
            ioQueue.sync {
                Self.loadCommands(from: commandsFile)
            }
        }

        /// 按倒序分页返回命令(从新到旧),`before` 为排在其后的最小序号(不含)。
        func listCommands(before: Int?, limit: Int) -> [TerminalRecorder.CommandRecord] {
            let capped = max(1, min(limit, 100))
            let all = allCommands()
            let filtered = before.map { cutoff in all.filter { $0.n < cutoff } } ?? all
            return Array(filtered.reversed().prefix(capped))
        }

        /// 取某条命令输出的行片段。
        func readCommand(n: Int, offset: Int, limit: Int) -> (record: TerminalRecorder.CommandRecord, slice: [String], totalLines: Int)? {
            allCommands().first(where: { $0.n == n }).map { Self.slice($0, offset: offset, limit: limit) }
        }

        static func slice(_ record: TerminalRecorder.CommandRecord, offset: Int, limit: Int) -> (record: TerminalRecorder.CommandRecord, slice: [String], totalLines: Int) {
            let lines = record.output.isEmpty ? [] : record.output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let start = max(0, min(offset, lines.count))
            let end = min(lines.count, start + max(1, limit))
            return (record, Array(lines[start..<end]), lines.count)
        }

        private static func loadCommands(from file: URL) -> [TerminalRecorder.CommandRecord] {
            guard let data = try? Data(contentsOf: file),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            let decoder = JSONDecoder.terminalLog
            return text.split(separator: "\n").compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(TerminalRecorder.CommandRecord.self, from: lineData)
            }
        }
    }

    @MainActor
    static func updateIndex(entry: IndexEntry?, tabId: UUID, root: URL = AppPaths.terminalRoot, synchronous: Bool = false) {
        if let entry {
            activeEntries[tabId] = entry
        } else {
            activeEntries.removeValue(forKey: tabId)
        }
        let snapshot = Array(activeEntries.values)
        if synchronous {
            indexQueue.sync {
                writeIndex(snapshot, root: root)
            }
        } else {
            indexQueue.async {
                writeIndex(snapshot, root: root)
            }
        }
    }

    static func writeIndex(_ entries: [IndexEntry], root: URL = AppPaths.terminalRoot) {
        ensureSecureDirectory(root)
        let sorted = entries.sorted { $0.session.localizedStandardCompare($1.session) == .orderedAscending }
        let payload = IndexFile(updatedAt: Date(), sessions: sorted)
        guard let data = try? JSONEncoder.terminalLog.encode(payload) else { return }
        writeSecure(data, to: root.appendingPathComponent("sessions.json"))
    }

    /// App 启动时或测试里清理已关闭的终端目录:超过 7 天直接删;总量仍超 100 MB 再从最旧的删起。
    static func pruneClosedSessions(root: URL = AppPaths.terminalRoot,
                                    now: Date = Date(),
                                    maxAge: TimeInterval = maxClosedAge,
                                    maxTotalBytes: UInt64 = maxClosedTotalBytes,
                                    activeDirNames: Set<String> = []) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Candidate {
            let url: URL
            let date: Date
            let bytes: UInt64
        }
        var closed: [Candidate] = []
        let decoder = JSONDecoder.terminalLog

        for url in children {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = url.lastPathComponent
            if activeDirNames.contains(name) { continue }
            let stateURL = url.appendingPathComponent("state.json")
            var state = (try? Data(contentsOf: stateURL)).flatMap { try? decoder.decode(SessionState.self, from: $0) }
            // 启动清理时,没有在当前活跃名单里的旧目录一律视作已关闭(兼容异常退出留下的目录)
            if let s = state, s.status != .closed, activeDirNames.isEmpty {
                var patched = s
                patched.status = .closed
                patched.endedAt = patched.endedAt ?? s.updatedAt
                patched.updatedAt = now
                if let data = try? JSONEncoder.terminalLog.encode(patched) {
                    writeSecure(data, to: stateURL)
                }
                state = patched
            }
            guard state == nil || state?.status == .closed else { continue }
            let mtime = state?.endedAt ?? state?.updatedAt
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date.distantPast
            if now.timeIntervalSince(mtime) > maxAge {
                try? fm.removeItem(at: url)
            } else {
                closed.append(Candidate(url: url, date: mtime, bytes: directorySize(url)))
            }
        }

        var totalBytes = closed.reduce(UInt64(0)) { $0 + $1.bytes }
        if totalBytes > maxTotalBytes {
            for item in closed.sorted(by: { $0.date < $1.date }) {
                guard totalBytes > maxTotalBytes else { break }
                try? fm.removeItem(at: item.url)
                totalBytes = totalBytes >= item.bytes ? totalBytes - item.bytes : 0
            }
        }
    }

    // MARK: - 文件与权限

    static func ensureSecureDirectory(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func writeSecure(_ data: Data, to url: URL) {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        _ = data.withUnsafeBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return 0 }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if wrote <= 0 { break }
                offset += wrote
            }
            return offset
        }
        fchmod(fd, 0o600)
        close(fd)
        _ = rename(temp.path, url.path)
    }

    static func appendSecure(_ data: Data, to url: URL) {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if wrote <= 0 { break }
                offset += wrote
            }
        }
        fchmod(fd, 0o600)
        close(fd)
    }

    static func trimCommandsIfNeeded(_ file: URL, maxBytes: UInt64) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? UInt64,
              size > maxBytes,
              let data = try? Data(contentsOf: file) else { return }
        let targetKeep = Int(maxBytes * 8 / 10)
        let dropFrom = max(0, data.count - targetKeep)
        var slice = data[dropFrom...]
        if let newline = slice.firstIndex(of: 0x0A) {
            slice = slice[(newline + 1)...]
        }
        writeSecure(Data(slice), to: file)
    }

    private static func directorySize(_ dir: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: []) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(max(0, size))
            }
        }
        return total
    }
}

extension JSONEncoder {
    static let terminalLog: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let terminalLog: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
