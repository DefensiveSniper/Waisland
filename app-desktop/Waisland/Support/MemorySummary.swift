import Foundation

/// 内核注入的记忆摘要(`<evolve>/memory/memory_summary.md`,由 `tools/evolve/memory_summary.py` 渲染)。
/// 内核的读路径在新线程和压缩后读这份文件;岛负责三件事:告诉渲染端哪些部分能进(sections.json)、
/// 决定内核要不要注入、弄清一条线程的上下文里是哪一版摘要,好接上 `memory_update` 增量同步。
enum MemorySummary {
    static var directory: URL { EvolveStore.root.appendingPathComponent("memory", isDirectory: true) }
    static var file: URL { directory.appendingPathComponent("memory_summary.md") }
    private static var sectionsFile: URL { directory.appendingPathComponent("sections.json") }

    private static var profileOn: Bool { UserDefaults.standard.bool(forKey: SettingsKeys.evolveEnabled) }
    private static var skysightOn: Bool { UserDefaults.standard.bool(forKey: SettingsKeys.skysightEnabled) }

    /// 画像和被动感知都关了就没有可注入的。
    static var injects: Bool { profileOn || skysightOn }

    static func text() -> String? {
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 现在这份摘要里画像快照的序号;画像没进摘要时为 nil,这时不做增量同步。
    static func snapshotSeq() -> Int? {
        guard profileOn, let text = text() else { return nil }
        return ProfileHistory.snapshotSeq(inCookbook: text)
    }

    /// 这条线程的上下文最后一次拿到的画像序号:最后一次压缩之后的开发者消息(内核注入的摘要、
    /// `memory_update` 都带序号行),没有就看压缩记录里留下的开发者消息。工具输出、用户消息里
    /// 出现的不算,旧线程基础指令里的也不算。没有就返回 nil,内核下一轮会读当时的文件补上。
    static func injectedSeq(inRollout path: String) -> Int? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        let marker = Data("<!-- profile_seq: ".utf8)
        let newline = Data("\n".utf8)
        var lower = data.startIndex
        var compactedLine: Range<Data.Index>?
        if let at = data.range(of: Data(#","type":"compacted","payload""#.utf8), options: .backwards)?.lowerBound {
            let start = data.range(of: newline, options: .backwards, in: data.startIndex..<at)?.upperBound
                ?? data.startIndex
            let end = data.range(of: newline, in: at..<data.endIndex)?.lowerBound ?? data.endIndex
            compactedLine = start..<end
            lower = end
        }
        var upper = data.endIndex
        for _ in 0..<64 {
            guard lower < upper, let hit = data.range(of: marker, options: .backwards, in: lower..<upper) else { break }
            upper = hit.lowerBound
            let lineStart = data.range(of: newline, options: .backwards, in: data.startIndex..<hit.lowerBound)?.upperBound
                ?? data.startIndex
            let head = String(decoding: data[lineStart..<min(lineStart + 240, hit.lowerBound)], as: UTF8.self)
            guard head.contains("\"role\":\"developer\"") else { continue }
            let digits = data[hit.upperBound..<min(hit.upperBound + 20, data.endIndex)].prefix { (48...57).contains($0) }
            if let seq = Int(String(decoding: digits, as: UTF8.self)) { return seq }
        }
        guard let compactedLine,
              let object = try? JSONSerialization.jsonObject(with: data[compactedLine]) as? [String: Any],
              let payload = object["payload"] as? [String: Any],
              let history = payload["replacement_history"] as? [[String: Any]] else { return nil }
        for item in history.reversed() where item["role"] as? String == "developer" {
            for part in ((item["content"] as? [[String: Any]]) ?? []).reversed() {
                guard let text = part["text"] as? String, text.contains("<!-- profile_seq: ") else { continue }
                let tail = text.components(separatedBy: "<!-- profile_seq: ").last ?? ""
                if let seq = Int(tail.prefix { $0.isNumber }) { return seq }
            }
        }
        return nil
    }

    static func wasCompacted(inRollout path: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return false }
        return data.range(of: Data(#","type":"compacted","payload""#.utf8), options: .backwards) != nil
    }

    // MARK: - 开关同步

    @MainActor private static var observer: NSObjectProtocol?
    @MainActor private static var lastSections: [String: Bool]?

    /// App 启动时调一次:把开关写给渲染端并重写摘要,之后开关一变就再写。
    @MainActor static func startSyncing() {
        guard observer == nil else { return }
        syncSections()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                          queue: .main) { _ in
            MainActor.assumeIsolated { syncSections() }
        }
    }

    @MainActor private static func syncSections() {
        let now = ["profile": profileOn, "skysight": skysightOn]
        guard now != lastSections else { return }
        lastSections = now
        guard let data = try? JSONSerialization.data(withJSONObject: now, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: sectionsFile, options: .atomic)
        EvolvePipelineRunner.shared.renderMemorySummary()
    }
}
