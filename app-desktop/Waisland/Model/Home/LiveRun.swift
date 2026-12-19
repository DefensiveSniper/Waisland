import Foundation

/// 一次要用到模型的运行:定时任务(各在自己的会话里跑)。
/// 首页时间线的运行卡片与右侧详情共用这一份;运行中由 `RunTracker` 实时更新,结束后落盘留底。
struct LiveRun: Identifiable, Equatable, Codable {
    enum Kind: String, Codable {
        case job
    }

    enum Outcome: String, Codable {
        case running, done, failed, stopped
    }

    /// 此刻在做什么(只在运行中有意义)
    enum Activity: Equatable, Codable {
        case starting
        case thinking
        /// 正在跑的那一步的标题(岛的同一套词表,如「运行 cat MEMORY.md」)
        case tool(String)
        /// 正在写回复,带最后一行
        case replying(String)
        /// 挂着审批卡或询问卡,等你处理
        case waiting
    }

    let key: String
    var id: String { key }
    var kind: Kind
    var title: String
    var model: String?
    var startedAt: Date
    var finishedAt: Date?
    var outcome: Outcome
    var steps: [RunStep] = []
    var activity: Activity?
    /// 最近一次有进展(新的一步、步骤结束、回复出字)的时刻
    var lastProgressAt: Date
    /// 跑完的结果:模型最后的回复;安静结束为 nil
    var reply: String?
    var error: String?
    /// 定时任务这次交代的事
    var prompt: String?
    /// 用户在详情里点了停止
    var stoppedByUser = false

    static let stallAfter: TimeInterval = 180
    /// 最新一步还在跑(前台命令最多等 5 分钟)时,多给一分钟余量才算没进展
    static let stallAfterRunningStep: TimeInterval = 360

    /// 还在跑但很久没有新进展(等你处理时不算)
    func stalled(now: Date) -> Bool {
        let limit = steps.last?.state == .running ? Self.stallAfterRunningStep : Self.stallAfter
        return outcome == .running && activity != .waiting && now.timeIntervalSince(lastProgressAt) >= limit
    }

    var place: String { "在任务会话中执行" }

    static func jobKey(jobID: String, startedAt: Date, runID: UUID? = nil) -> String {
        let suffix = runID.map { "#\($0.uuidString)" } ?? ""
        return "job:\(jobID)@\(Int(startedAt.timeIntervalSince1970))\(suffix)"
    }

    /// 卡片第二行:在哪里跑、第几步、正在做什么
    func line(now: Date) -> String {
        if stalled(now: now) {
            let minutes = Int(now.timeIntervalSince(lastProgressAt) / 60)
            let last = steps.last.map { "，最后一步是" + $0.summary } ?? ""
            return "\(minutes) 分钟没有新进展" + last
        }
        var head = "在主会话上跑"
        let count = steps.count
        switch activity ?? .starting {
        case .starting:
            return "在主会话上跑，正在启动"
        case .waiting:
            return head + "，在等你确认"
        case .thinking:
            return head + "，正在思考"
        case .tool(let title):
            if count > 0 { head += "，第 \(count) 步" }
            return head + "，正在" + Self.plain(title)
        case .replying(let tail):
            return tail.isEmpty ? head + "，正在写回复" : head + "，正在写回复：" + tail
        }
    }

    /// 词表里的标题带着「…」结尾(「运行 pytest…」),拼进句子时去掉
    static func plain(_ title: String) -> String {
        var text = title.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("…") { text.removeLast() }
        return text
    }

    /// 走秒:「02:41」,过了一小时「1:02:41」
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// 步骤旁的相对用时:「0:12」「23:10」
    static func offset(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 「3 分 05 秒」
    static func spoken(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return String(format: "%d 分 %02d 秒", total / 60, total % 60) }
        return "\(total / 3600) 小时 \(total % 3600 / 60) 分"
    }
}

/// 运行里的一步:思考或一次工具调用
struct RunStep: Identifiable, Equatable, Codable {
    enum State: String, Codable {
        case running, done, failed
    }

    let id: String
    var title: String
    var detail: String?
    /// 悬停看的全文
    var full: String?
    var state: State
    var thinking = false
    /// 这一步开始的时刻
    var at: Date?

    init(id: String, title: String, detail: String? = nil, full: String? = nil, state: State,
         thinking: Bool = false, at: Date? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.full = full
        self.state = state
        self.thinking = thinking
        self.at = at
    }

    /// 拼进句子的一步:标题只有动作(「编辑文件」)时带上对象(文件名),标题里已有对象就只用标题
    var summary: String {
        let title = LiveRun.plain(self.title)
        guard !title.contains(" "), let object = detail?.split(separator: " ").first, !object.isEmpty else {
            return title
        }
        return title + " " + object
    }

    init(_ step: AgentStep, at: Date?) {
        let state: State
        switch step.state {
        case .running, .background: state = .running
        case .done: state = .done
        case .failed, .interrupted: state = .failed
        }
        let detail = [step.detail, step.failureNote].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，")
        self.init(id: step.id, title: step.title, detail: detail.isEmpty ? nil : detail,
                  full: (step.full ?? step.raw).map { String($0.prefix(4000)) }, state: state,
                  thinking: step.isThinking, at: at)
    }
}

extension LiveRun {
    /// 正在写的回复的最后一行,卡片上放得下的长度
    static func tail(_ text: String, limit: Int = 40) -> String {
        let line = text.split(whereSeparator: \.isNewline).last.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.count > limit ? "…" + String(line.suffix(limit)) : line
    }
}

// MARK: - 落盘

/// 跑完的定时任务运行留底(`~/.wai/home/runs/<key>.json`,保留 7 天):右侧详情据此看过程与结果。
/// 记忆固结不在这里,它的进度文件由脚本自己写。
struct RunStore {
    let directory: URL?

    static var live: RunStore {
        let env = ProcessInfo.processInfo.environment
        if env["WAI_SNAPSHOT_DIR"] != nil || env["WAI_SNAPSHOT_ONLY"] != nil || NSClassFromString("XCTestCase") != nil {
            return RunStore(directory: nil)
        }
        return RunStore(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/home/runs", isDirectory: true))
    }

    private static func fileName(_ key: String) -> String {
        key.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_") + ".json"
    }

    func load(_ key: String) -> LiveRun? {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(Self.fileName(key))) else { return nil }
        return try? Self.decoder.decode(LiveRun.self, from: data)
    }

    /// 存一份并清掉 7 天前的
    func save(_ run: LiveRun, now: Date = Date()) {
        guard let directory, let data = try? Self.encoder.encode(run) else { return }
        let url = directory.appendingPathComponent(Self.fileName(run.key))
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            let cutoff = now.addingTimeInterval(-Double(HomeTimelineArchive.keepDays + 1) * 86_400)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
            }
        }
    }

    /// 留过底的运行与结局:时间线据此决定点开看运行详情,停下的那次写「停下了」
    func outcomes() -> [String: LiveRun.Outcome] {
        guard let directory else { return [:] }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var result: [String: LiveRun.Outcome] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let head = try? Self.decoder.decode(Head.self, from: data) else { continue }
            result[head.key] = head.outcome
        }
        return result
    }

    private struct Head: Decodable {
        let key: String
        let outcome: LiveRun.Outcome
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
