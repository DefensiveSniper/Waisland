import Foundation

/// 右侧面板里不是现成文件的那类标签:首页时间线上一条事件的详情。
enum PanelDetail: Hashable, Codable {
    /// 知识库里一次合并的改动:按投稿 id 找到那次提交,全文里标出增删
    case wikiChange(WikiChangeRef)
    /// 某天「关于你」的变化:新记住、改动、忘掉的事
    case profileChanges(day: String)
    /// 一个定时任务:上次运行、结果、记事本与提示词
    case job(id: String, title: String)
    /// 其余只有几段文字的事件(投稿没纳入、日历、提醒)
    case notice(PanelNotice)
    /// 知识库投稿总览:最近的全部投稿按状态分段
    case wikiSubmissions
    /// 一份知识库投稿的经过、涉及页面与可做的操作
    case wikiSubmission(WikiSubmissionRef)
    /// 一次要用到模型的运行(定时任务、记忆固结):过程、结果与可做的操作
    case run(key: String, title: String)

    var key: String {
        switch self {
        case .wikiChange(let ref): return "wiki:\(ref.proposalID)"
        case .profileChanges(let day): return "profile:\(day)"
        case .job(let id, _): return "job:\(id)"
        case .notice(let notice): return "notice:\(notice.key)"
        case .wikiSubmissions: return "wiki-submissions"
        case .wikiSubmission(let ref): return "wiki-submission:\(ref.id)"
        case .run(let key, _): return "run:\(key)"
        }
    }

    var title: String {
        switch self {
        case .wikiChange(let ref): return ref.title
        case .profileChanges: return "关于你的变化"
        case .job(_, let title): return title
        case .notice(let notice): return notice.title
        case .wikiSubmissions: return "知识库投稿"
        case .wikiSubmission(let ref): return ref.title
        case .run(_, let title): return title
        }
    }

    var symbol: String {
        switch self {
        case .wikiChange: return "plusminus"
        case .profileChanges: return "sparkles"
        case .job: return "clock"
        case .notice: return "info.circle"
        case .wikiSubmissions: return "books.vertical"
        case .wikiSubmission: return "doc.text"
        case .run: return "waveform"
        }
    }
}

/// 知识库一次合并的索引信息,来自事件流(`events.jsonl`)。
struct WikiChangeRef: Hashable, Codable {
    var proposalID: String
    var title: String
    var agent: String
    var op: String
    /// 主要改动的页面,相对知识库根
    var target: String
    var reason: String
    var summary: String
    var at: Date

    init(event: WikiEvent, at: Date) {
        proposalID = event.id
        title = WikiEventText.pageName(event)
        agent = event.agent
        op = event.op
        target = event.target
        reason = event.reason
        summary = event.summary
        self.at = at
    }
}

/// 一份知识库投稿:按 id 在事件流里找它的全部经过。
struct WikiSubmissionRef: Hashable, Codable {
    var id: String
    var title: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    init(event: WikiEvent) {
        id = event.id
        title = WikiEventText.shortName(event)
    }
}

/// 只有标题与几段文字的详情。
struct PanelNotice: Hashable, Codable {
    struct Section: Hashable, Codable {
        var label: String
        var text: String
    }

    var key: String
    var title: String
    var subtitle: String
    var sections: [Section] = []
    /// 「打开页面」要打开的文件;nil 不出按钮
    var file: URL?
}

// MARK: - 知识库改动

/// 知识库是 git 仓库,每次合并一个提交,说明里带 `Proposal: <id>`。
enum WikiHistory {
    struct Line: Identifiable, Hashable {
        enum Kind { case same, added, removed }
        let id: Int
        let kind: Kind
        let text: String
    }

    struct FileDiff: Identifiable, Hashable {
        var id: String { path }
        let path: String
        let lines: [Line]
        var added: Int { lines.filter { $0.kind == .added }.count }
        var removed: Int { lines.filter { $0.kind == .removed }.count }
    }

    struct Change: Equatable {
        var commit: String
        var files: [FileDiff]
    }

    /// 找这次投稿的提交,取它在 `wiki/` 下每个文件的全文 diff(上下文铺满整页)。找不到提交返回 nil。
    static func change(proposalID: String, root: String = WikiBridge.root) async -> Change? {
        await Task.detached(priority: .userInitiated) { () -> Change? in
            guard !proposalID.isEmpty,
                  let hash = git(root, ["log", "-n", "1", "--format=%H", "-F", "--grep=Proposal: \(proposalID)"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !hash.isEmpty,
                  let patch = git(root, ["-c", "core.quotepath=false", "show", hash, "--format=", "--no-color",
                                         "--no-renames", "-U1000000", "--", "wiki/"]) else { return nil }
            return Change(commit: String(hash.prefix(7)), files: parse(patch))
        }.value
    }

    /// 统一 diff → 每个文件一组行;上下文铺满整页时这就是带增删标记的全文。
    static func parse(_ patch: String) -> [FileDiff] {
        var files: [FileDiff] = []
        var path: String?
        var lines: [Line] = []
        var inHunk = false
        func flush() {
            if let path { files.append(FileDiff(path: path, lines: lines)) }
            path = nil
            lines = []
            inHunk = false
        }
        for raw in patch.components(separatedBy: "\n") {
            if raw.hasPrefix("diff --git ") {
                flush()
                continue
            }
            if !inHunk {
                if raw.hasPrefix("+++ ") {
                    let name = String(raw.dropFirst(4))
                    path = name.hasPrefix("b/") ? String(name.dropFirst(2)) : (name == "/dev/null" ? path : name)
                } else if raw.hasPrefix("--- "), path == nil {
                    let name = String(raw.dropFirst(4))
                    if name.hasPrefix("a/") { path = String(name.dropFirst(2)) }
                } else if raw.hasPrefix("@@") {
                    inHunk = true
                }
                continue
            }
            if raw.hasPrefix("@@") { continue }
            if raw.hasPrefix("\\") { continue }   // \ No newline at end of file
            guard let head = raw.first else {
                continue
            }
            let text = String(raw.dropFirst())
            switch head {
            case "+": lines.append(Line(id: lines.count, kind: .added, text: text))
            case "-": lines.append(Line(id: lines.count, kind: .removed, text: text))
            default: lines.append(Line(id: lines.count, kind: .same, text: text))
            }
        }
        flush()
        return files
    }

    private static func git(_ root: String, _ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 关于你的变化

/// `profile-history.jsonl`:画像每次增删改一行,带改之前的值。
enum ProfileChanges {
    struct Change: Identifiable, Hashable {
        enum Op { case added, updated, removed }
        let id: Int
        let op: Op
        let category: String
        let key: String
        let value: String
        let previous: String?
        let source: String
        /// 在哪段会话里记下的
        let thread: String?
        let at: Date?
    }

    /// 首页卡片用的一行变化:新记住、改了说法(带旧说法)、忘掉
    struct Line: Equatable, Codable, Sendable {
        enum Op: String, Equatable, Codable, Sendable { case added, updated, removed }
        var op: Op
        var value: String
        var previous: String?
    }

    /// 从 `since`(`yyyy-MM-dd`)这天起每天的变化,按天分组、各天内按发生顺序。在后台线程调。
    static func linesByDay(since: String, root: URL = EvolveStore.root) -> [String: [Line]] {
        let url = root.appendingPathComponent("profile-history.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: [Line]] = [:]
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ts = o["ts"] as? String, ts.count >= 10 else { continue }
            let day = String(ts.prefix(10))
            guard day >= since, let value = o["value"] as? String else { continue }
            let op: Line.Op
            switch (o["op"] as? String) ?? "" {
            case "add": op = .added
            case "delete", "remove", "forget": op = .removed
            default: op = .updated
            }
            let previous: String? = {
                if let s = o["prev"] as? String { return s }
                if let d = o["prev"] as? [String: Any] { return d["value"] as? String }
                return nil
            }()
            out[day, default: []].append(Line(op: op, value: value, previous: op == .updated ? previous : nil))
        }
        return out
    }

    static func load(day: String, root: URL = EvolveStore.root) async -> [Change] {
        await Task.detached(priority: .userInitiated) { () -> [Change] in
            let url = root.appendingPathComponent("profile-history.jsonl")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            let parser = ISO8601DateFormatter()
            var out: [Change] = []
            for line in text.split(separator: "\n") {
                guard let data = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let ts = o["ts"] as? String, ts.hasPrefix(day) else { continue }
                let op: Change.Op
                switch (o["op"] as? String) ?? "" {
                case "add": op = .added
                case "delete", "remove", "forget": op = .removed
                default: op = .updated
                }
                let previous: String? = {
                    if let s = o["prev"] as? String { return s }
                    if let d = o["prev"] as? [String: Any] { return d["value"] as? String }
                    return nil
                }()
                out.append(Change(id: (o["seq"] as? Int) ?? out.count, op: op,
                                  category: (o["category"] as? String) ?? "",
                                  key: (o["key"] as? String) ?? "",
                                  value: (o["value"] as? String) ?? "",
                                  previous: previous,
                                  source: (o["source"] as? String) ?? "",
                                  thread: o["title"] as? String,
                                  at: parser.date(from: ts)))
            }
            return out
        }.value
    }
}
