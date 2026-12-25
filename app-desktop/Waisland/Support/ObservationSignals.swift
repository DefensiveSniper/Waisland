import Foundation

/// 观察信号账本的一行(`signals.jsonl`,`tools/skysight/signals.py` 唯一写者)。
struct ObservationSignal: Decodable, Identifiable, Equatable {
    let seq: Int
    let ts: String
    let id: String
    let kind: String          // dropped / held / merged / briefed
    var text: String = ""
    var reason: String = ""
    var brief: String = ""
    var expires: String = ""

    var expiresAt: Date? { ObservationSignals.parseISO(expires) }
    var date: Date? { ObservationSignals.parseISO(ts) }

    init(downloadCount: Int, now: Date) {
        seq = 0
        ts = ObservationSignals.formatISO(now)
        id = "panel-downloads-" + UUID().uuidString
        kind = "briefed"
        brief = "用户刚在内置浏览器完成了 \(downloadCount) 个下载。可询问是否需要整理，只给建议。"
        expires = ObservationSignals.formatISO(now.addingTimeInterval(180))
    }

    private enum CodingKeys: String, CodingKey { case seq, ts, id, kind, text, reason, brief, expires }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        ts = try c.decodeIfPresent(String.self, forKey: .ts) ?? ""
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        brief = try c.decodeIfPresent(String.self, forKey: .brief) ?? ""
        expires = try c.decodeIfPresent(String.self, forKey: .expires) ?? ""
    }
}

/// 观察信号漏斗的岛侧:rollup 结束后起 `signals.py`(经标准输入给日历与提醒),
/// 读账本里 briefed 的增量交给主会话,投递结局写进 `signal-outcomes.jsonl`(岛唯一写者)。
/// 设计见 `.agents/notes/implemented/architecture/2026-11-12-observation-signal-funnel.md`。
enum ObservationSignals {
    static var ledgerURL: URL { AppPaths.skysightRoot.appendingPathComponent("signals.jsonl") }
    static var outcomesURL: URL { AppPaths.skysightRoot.appendingPathComponent("signal-outcomes.jsonl") }

    private static let isoLock = NSLock()
    private static let isoFormatter = ISO8601DateFormatter()

    static func parseISO(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return isoLock.withLock { isoFormatter.date(from: text) }
    }

    static func formatISO(_ date: Date) -> String {
        isoLock.withLock { isoFormatter.string(from: date) }
    }

    /// 设置开关开、主动性不是「关」才跑。
    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.skysightSignals) && Proactivity.current != .off
    }

    /// rollup 进程结束后调:跑一轮历史闸与研判,结束后让主会话读增量。
    static func runAfterRollup() {
        guard enabled, let script = AppPaths.toolScript("skysight/signals.py") else { return }
        Task.detached(priority: .background) {
            let context = await EventKitService.shared.signalContext()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script]
            var env = AppPaths.toolEnvironment()
            ToolModelEnvironment.applyBackgroundSummary(to: &env)
            p.environment = env
            let input = Pipe()
            p.standardInput = input
            p.standardOutput = FileHandle.nullDevice
            p.standardError = AppPaths.toolStderrHandle() ?? FileHandle.nullDevice
            do { try p.run() } catch { return }
            if let data = try? JSONSerialization.data(withJSONObject: context) {
                input.fileHandleForWriting.write(data)
            }
            try? input.fileHandleForWriting.close()
            p.waitUntilExit()
            await MainActor.run { ObservationSignalFeed.shared.poll() }
        }
    }

    static func ledger() -> [ObservationSignal] {
        guard let text = try? String(contentsOf: ledgerURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(ObservationSignal.self, from: Data($0.utf8)) }
    }

    // MARK: - 结局

    enum Outcome: String { case delivered, silent, spoken, answered, unanswered, expired }

    static func record(_ id: String, _ outcome: Outcome) {
        let row: [String: String] = ["ts": formatISO(Date()), "id": id, "kind": outcome.rawValue]
        guard let json = try? JSONSerialization.data(withJSONObject: row) else { return }
        let url = outcomesURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: json + Data("\n".utf8)); _ = try? h.close()
        } else {
            try? (json + Data("\n".utf8)).write(to: url)
        }
    }

    /// 结局记录:(id, 结局, 时刻),旧的在前。
    static func outcomes() -> [(id: String, kind: String, at: Date)] {
        guard let text = try? String(contentsOf: outcomesURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String],
                  let id = o["id"], let kind = o["kind"], let at = o["ts"].flatMap(parseISO) else { return nil }
            return (id, kind, at)
        }
    }
}

/// 读账本里 briefed 的增量、推进水位、交给主会话。水位存 `island.signalSeq`;首次只记当前最大 seq,不回放。
@MainActor
final class ObservationSignalFeed {
    static let shared = ObservationSignalFeed()
    weak var center: SessionCenter?

    private init() {}

    func start(center: SessionCenter) {
        self.center = center
        poll()
    }

    func poll() {
        let defaults = UserDefaults.standard
        let rows = ObservationSignals.ledger()
        let newest = rows.last?.seq ?? 0
        guard defaults.object(forKey: SettingsKeys.signalSeq) != nil else {
            defaults.set(newest, forKey: SettingsKeys.signalSeq)
            return
        }
        let after = defaults.integer(forKey: SettingsKeys.signalSeq)
        guard newest > after else { return }
        defaults.set(newest, forKey: SettingsKeys.signalSeq)
        let briefs = rows.filter { $0.seq > after && $0.kind == "briefed" }
        guard !briefs.isEmpty else { return }
        center?.handleSignals(briefs)
    }
}
