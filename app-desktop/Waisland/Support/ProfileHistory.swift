import Foundation

/// 画像更新历史(`~/.wai/evolve/profile-history.jsonl`,`profile.py` 的 `commit()` 唯一写入)。
/// 岛用它做两件事:给各会话的下一轮 `turn/start` 拼共享记忆的增量(`memory_update`),
/// 以及 `memory_history` 工具按条列出改动链。笔记见
/// .agents/notes/implemented/architecture/2026-10-26-shared-memory-sync-and-sidechat-memory.md。
struct ProfileEvent: Equatable, Sendable {
    let seq: Int
    let ts: String
    let op: String            // add / update / delete
    let id: String
    let category: String
    let key: String
    let value: String
    let prevKey: String?
    let prevValue: String?
    let prevSeq: Int?
    let source: String        // remember / distill / consolidate / panel
    let thread: String?
    let lane: String?         // main / side / wrapup / background
    let title: String?
    let mergedInto: String?

    init?(json o: [String: Any]) {
        guard let seq = o["seq"] as? Int, let op = o["op"] as? String, let id = o["id"] as? String else { return nil }
        self.seq = seq
        self.ts = o["ts"] as? String ?? ""
        self.op = op
        self.id = id
        self.category = o["category"] as? String ?? ""
        self.key = o["key"] as? String ?? ""
        self.value = o["value"] as? String ?? ""
        let prev = o["prev"] as? [String: Any]
        self.prevKey = prev?["key"] as? String
        self.prevValue = prev?["value"] as? String
        self.prevSeq = o["prev_seq"] as? Int
        self.source = o["source"] as? String ?? ""
        self.thread = (o["thread"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.lane = o["lane"] as? String
        self.title = o["title"] as? String
        self.mergedInto = o["merged_into"] as? String
    }
}

/// 一段范围内,某条记忆合并后的净变化。
struct ProfileChange: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case added, changed, removed }
    let kind: Kind
    let category: String
    let key: String
    let value: String
    let oldValue: String?
    let last: ProfileEvent
}

enum ProfileHistory {
    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".wai/evolve/profile-history.jsonl")

    /// 同步正文最多列几行(内核对附加上下文的上限是 1000 token,超出从中间截断,岛自己控量)。
    static let maxLines = 12
    /// 每条值最多保留的字数。
    static let valueCap = 80

    // MARK: - 读取(按文件长度增量缓存)

    private static let lock = NSLock()
    private static var cache: [URL: (size: UInt64, events: [ProfileEvent])] = [:]

    /// 历史里的全部事件(按 seq 升序)。文件只追加:长度变长就只读新增部分,变短(被重建)就整份重读。
    static func all(url: URL = defaultURL) -> [ProfileEvent] {
        lock.lock(); defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            cache[url] = nil
            return []
        }
        var (start, events) = cache[url].map { ($0.size, $0.events) } ?? (0, [])
        if size < start { start = 0; events = [] }
        guard size > start, let handle = try? FileHandle(forReadingFrom: url) else { return events }
        defer { try? handle.close() }
        try? handle.seek(toOffset: start)
        let data = handle.readDataToEndOfFile()
        // 只吃到最后一个换行为止:写到一半的行留给下次。
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return events }
        let complete = data[data.startIndex...lastNewline]
        for line in complete.split(separator: 0x0A) where !line.isEmpty {
            if let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
               let e = ProfileEvent(json: o) {
                events.append(e)
            }
        }
        let consumed = start + UInt64(complete.count)
        cache[url] = (consumed, events)
        return events
    }

    static func events(after seq: Int, url: URL = defaultURL) -> [ProfileEvent] {
        all(url: url).filter { $0.seq > seq }
    }

    static func lastSeq(url: URL = defaultURL) -> Int {
        all(url: url).last?.seq ?? 0
    }

    /// 摘要首行 `<!-- profile_seq: N -->`(render.py 写进 COOKBOOK,memory_summary 沿用):画像快照对应的序号。
    static func snapshotSeq(inCookbook text: String) -> Int? {
        guard let range = text.range(of: #"<!-- profile_seq: (\d+) -->"#, options: .regularExpression) else { return nil }
        let digits = text[range].filter(\.isNumber)
        return Int(digits)
    }

    // MARK: - 合并

    /// 把一段事件按事实 id 合并成净变化:先加后删的抵消;连续修改只留「快照时的值 → 最新值」;
    /// 最后一次改动出自 `ownThread`(本会话自己写的,它已经知道)的跳过;收尾整理是分身写的,
    /// 记在原侧聊名下但它没见过,不跳。按最后改动的 seq 排序。
    static func coalesce(_ events: [ProfileEvent], excludingThread ownThread: String?) -> [ProfileChange] {
        var order: [String] = []
        var grouped: [String: [ProfileEvent]] = [:]
        for e in events.sorted(by: { $0.seq < $1.seq }) {
            if grouped[e.id] == nil { order.append(e.id) }
            grouped[e.id, default: []].append(e)
        }
        var out: [ProfileChange] = []
        for id in order {
            guard let group = grouped[id], let first = group.first, let last = group.last else { continue }
            if let own = ownThread, last.thread == own, last.lane != "wrapup" { continue }
            let existedBefore = first.op != "add"
            let existsAfter = last.op != "delete"
            let before: String? = first.op == "update" ? first.prevValue : (first.op == "delete" ? first.value : nil)
            switch (existedBefore, existsAfter) {
            case (false, false):
                continue
            case (false, true):
                out.append(ProfileChange(kind: .added, category: last.category, key: last.key,
                                         value: last.value, oldValue: nil, last: last))
            case (true, false):
                out.append(ProfileChange(kind: .removed, category: last.category, key: last.key,
                                         value: before ?? last.value, oldValue: nil, last: last))
            case (true, true):
                if before == last.value { continue }
                out.append(ProfileChange(kind: .changed, category: last.category, key: last.key,
                                         value: last.value, oldValue: before, last: last))
            }
        }
        return out.sorted { $0.last.seq < $1.last.seq }
    }

    // MARK: - 渲染

    /// 给模型的同步正文。`round` 是本进程第几次同步,写进正文让每次内容都不同(内核按值去重)。
    /// `through` 是同步到的序号,写成末行注释:线程恢复时据此知道上下文里已有哪些变化。
    static func syncText(_ changes: [ProfileChange], round: Int, through: Int? = nil) -> String? {
        guard !changes.isEmpty else { return nil }
        var lines = ["共享记忆在你的快照之后有这些变化,以此为准(覆盖指令里「关于你」的旧内容)。同步 #\(round)。"]
        for c in changes.prefix(maxLines) {
            let label = categoryLabel(c.category)
            let origin = originLabel(c.last)
            let when = shortTime(c.last.ts)
            let tail = "(\(origin)\(when.isEmpty ? "" : ",\(when)"))"
            switch c.kind {
            case .added:
                lines.append("+ [\(label)] \(c.key):\(clip(c.value))\(tail)")
            case .changed:
                lines.append("~ [\(label)] \(c.key):\(clip(c.oldValue ?? "")) → \(clip(c.value))\(tail)")
            case .removed:
                lines.append("- [\(label)] \(c.key):\(clip(c.value))\(tail)")
            }
        }
        if changes.count > maxLines {
            lines.append("另有 \(changes.count - maxLines) 条变化没列出,需要时用 recall 查。")
        }
        if let through { lines.append("<!-- profile_seq: \(through) -->") }
        return lines.joined(separator: "\n")
    }

    /// `memory_history` 工具的正文:一条(或同名几条)记忆的全部改动,从旧到新。
    static func historyText(_ events: [ProfileEvent], query: String) -> String {
        guard !events.isEmpty else { return "没有「\(query)」的改动记录。历史从 2026-10-26 起记录,更早的条目只有当前值。" }
        var lines = ["「\(query)」的改动记录,从旧到新,共 \(events.count) 次:"]
        for e in events {
            let head = "#\(e.seq) \(shortTime(e.ts, withYear: true)) [\(categoryLabel(e.category))] \(e.key)"
            let what: String
            switch e.op {
            case "add": what = "新增:\(e.value)"
            case "update":
                var w = "修改:\(e.prevValue ?? "") → \(e.value)"
                if let pk = e.prevKey, pk != e.key { w += "(原名「\(pk)」)" }
                what = w
            case "delete":
                what = "删除:\(e.value)" + (e.mergedInto.map { "(并入 \($0))" } ?? "")
            default: what = e.op
            }
            let chain = e.prevSeq.map { ",接 #\($0)" } ?? ""
            lines.append("\(head) \(what)(\(originLabel(e))\(chain))")
        }
        return lines.joined(separator: "\n")
    }

    static func categoryLabel(_ category: String) -> String {
        switch category {
        case "identity": return "身份"
        case "preference": return "偏好"
        case "communication": return "沟通"
        case "context": return "在做"
        case "tool": return "常用"
        case "decision": return "决定"
        case "person": return "人物"
        default: return "其他"
        }
    }

    /// 这次改动是谁做的,写成给模型看的一句短语。
    static func originLabel(_ e: ProfileEvent) -> String {
        switch e.source {
        case "panel": return e.op == "delete" ? "用户在设置里删除" : "用户在设置里修改"
        case "distill": return "后台从对话里学到"
        case "consolidate": return "合并重复条目"
        default:
            switch e.lane {
            case "main": return "主会话写入"
            case "side":
                if let t = e.title, !t.isEmpty { return "侧聊「\(t)」写入" }
                return "侧聊写入"
            case "wrapup":
                if let t = e.title, !t.isEmpty { return "侧聊「\(t)」收尾整理写入" }
                return "侧聊收尾整理写入"
            case "bot", "worker":   // 旧记录里这一类来源记作 worker
                if let t = e.title, !t.isEmpty { return "工单「\(t)」写入" }
                return "工单写入"
            case "job":
                if let t = e.title, !t.isEmpty { return "定时任务「\(t)」写入" }
                return "定时任务写入"
            default: return "写入"
            }
        }
    }

    private static func clip(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > valueCap ? String(one.prefix(valueCap)) + "…" : one
    }

    /// `2026-10-26T15:42:07+08:00` → `10-26 15:42`(withYear 时带年份)。
    static func shortTime(_ ts: String, withYear: Bool = false) -> String {
        guard ts.count >= 16 else { return ts }
        let date = ts.prefix(10), time = ts.dropFirst(11).prefix(5)
        return (withYear ? String(date) : String(date.dropFirst(5))) + " " + time
    }
}
