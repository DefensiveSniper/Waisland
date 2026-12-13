import Foundation

/// 侧聊的会话记忆:这条侧聊自己的工作笔记、结论与对齐总结,只属于它,不进共享记忆。
/// 落在 `~/.wai/evolve/sidechats/<线程 id>/`:`memory.json` 是真相源,`memory.md` 是渲染给人看的视图。
/// schema 由岛定死,内容由侧聊里的模型经内核工具 `session_memory_note` / `session_memory_organize` 写
/// (wai/core/src/tools/handlers/island_session_memory.rs,读写同一格式)。
struct SidechatMemory: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var text: String
        var at: String
    }
    /// 对齐总结:这条侧聊和共享记忆之间的分界——写进去了什么、只留在这里的是什么、还没定什么。
    struct Alignment: Codable, Equatable {
        var synced: [String]
        var local: [String]
        var open: [String]
        var at: String
    }

    var thread: String
    var title: String
    var updatedAt: String
    var notes: [Entry]
    var conclusions: [Entry]
    var alignment: Alignment?
    /// 已收尾整理到第几个用户轮。
    var wrappedTurns: Int

    enum CodingKeys: String, CodingKey {
        case thread, title, notes, conclusions, alignment
        case updatedAt = "updated_at"
        case wrappedTurns = "wrapped_turns"
    }

    init(thread: String, title: String) {
        self.thread = thread
        self.title = title
        self.updatedAt = ""
        self.notes = []
        self.conclusions = []
        self.alignment = nil
        self.wrappedTurns = 0
    }
}

enum SidechatMemoryStore {
    static var root = AppPaths.sidechatsRoot

    /// 单条笔记/结论的字数上限,与每类最多保留的条数(超出丢最旧的)。
    static let entryCap = 600
    static let listCap = 80

    static func directory(for thread: String) -> URL {
        root.appendingPathComponent(thread, isDirectory: true)
    }

    static func load(thread: String) -> SidechatMemory? {
        let url = directory(for: thread).appendingPathComponent("memory.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SidechatMemory.self, from: data)
    }

    /// 写 json + 渲染 md。目录不存在就建。
    static func save(_ memory: SidechatMemory) {
        var m = memory
        m.updatedAt = now()
        let dir = directory(for: m.thread)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(m) {
            try? data.write(to: dir.appendingPathComponent("memory.json"), options: .atomic)
        }
        try? render(m).write(to: dir.appendingPathComponent("memory.md"), atomically: true, encoding: .utf8)
    }

    /// 对话中随手记:追加笔记与结论。
    static func append(thread: String, title: String, notes: [String], conclusions: [String]) -> SidechatMemory {
        var m = load(thread: thread) ?? SidechatMemory(thread: thread, title: title)
        m.title = title
        let at = now()
        m.notes = Array((m.notes + clean(notes).map { .init(text: $0, at: at) }).suffix(listCap))
        m.conclusions = Array((m.conclusions + clean(conclusions).map { .init(text: $0, at: at) }).suffix(listCap))
        save(m)
        return m
    }

    /// 收尾整理:整份替换笔记与结论,写对齐总结。
    static func organize(thread: String, title: String, notes: [String], conclusions: [String],
                         synced: [String], local: [String], open: [String]) -> SidechatMemory {
        var m = load(thread: thread) ?? SidechatMemory(thread: thread, title: title)
        m.title = title
        let at = now()
        m.notes = clean(notes).suffix(listCap).map { .init(text: $0, at: at) }
        m.conclusions = clean(conclusions).suffix(listCap).map { .init(text: $0, at: at) }
        m.alignment = .init(synced: clean(synced), local: clean(local), open: clean(open), at: at)
        save(m)
        return m
    }

    /// 记下收尾整理到第几个用户轮。
    static func markWrapped(thread: String, title: String, turns: Int) {
        var m = load(thread: thread) ?? SidechatMemory(thread: thread, title: title)
        m.wrappedTurns = max(m.wrappedTurns, turns)
        save(m)
    }

    static func render(_ m: SidechatMemory) -> String {
        func list(_ items: [String]) -> String {
            items.isEmpty ? "(暂无)" : items.map { "- " + $0 }.joined(separator: "\n")
        }
        func entries(_ items: [SidechatMemory.Entry]) -> String {
            list(items.map { "\($0.text)(\(ProfileHistory.shortTime($0.at)))" })
        }
        var out = "# 侧聊「\(m.title)」的会话记忆\n\n"
        out += "线程 \(m.thread),更新于 \(ProfileHistory.shortTime(m.updatedAt, withYear: true))。\n\n"
        out += "## 工作笔记\n\n\(entries(m.notes))\n\n"
        out += "## 结论\n\n\(entries(m.conclusions))\n\n"
        out += "## 对齐总结\n\n"
        if let a = m.alignment {
            out += "整理于 \(ProfileHistory.shortTime(a.at, withYear: true))。\n\n"
            out += "### 已写入共享记忆\n\n\(list(a.synced))\n\n"
            out += "### 只留在本侧聊\n\n\(list(a.local))\n\n"
            out += "### 还没定的\n\n\(list(a.open))\n"
        } else {
            out += "还没有整理过。\n"
        }
        return out
    }

    private static func clean(_ items: [String]) -> [String] {
        items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.count > entryCap ? String($0.prefix(entryCap)) + "…" : $0 }
    }

    static func now() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f.string(from: Date())
    }
}
