import Foundation

/// 工单工具的岛内执行端:主会话的 ticket_open/send/read/list/end 与 bot 的 ticket_report/ticket_handback。
/// 定义与审批档在内核,内核经 island/tool/call 转来;这里做调用方校验、参数校验与结果成形(JSON 文本)。
enum TicketTools {
    static let mainNames: Set<String> = ["ticket_open", "ticket_send", "ticket_read", "ticket_list", "ticket_end"]
    static let botNames: Set<String> = ["ticket_report", "ticket_handback"]

    static let entryLimit = 3000
    static let summaryLimit = 6000

    enum Failure: Error {
        case notFound(String)
        /// 结束前一轮都没跑完、没有线程可接
        case cannotResume(String)
        case badArgs(String)
        case spawnFailed(String)
        case forbidden(String)

        var code: String {
            switch self {
            case .notFound: return "not_found"
            case .cannotResume: return "cannot_resume"
            case .badArgs: return "bad_args"
            case .spawnFailed: return "spawn_failed"
            case .forbidden: return "forbidden"
            }
        }

        var message: String {
            switch self {
            case .notFound(let id): return "没有这张工单:\(id)"
            case .cannotResume(let id):
                return "工单 \(id) 结束前没留下会话记录,接不回来;用 ticket_open 重新开一张"
            case .badArgs(let m), .spawnFailed(let m), .forbidden(let m): return m
            }
        }
    }

    /// 已结束的工单能不能接回来:要有线程可 resume;问进度只对正在跑的有效。
    static func checkResume(_ t: Ticket, mode: String) throws {
        guard t.thread != nil else { throw Failure.cannotResume(t.id) }
        if mode == "progress" { throw Failure.badArgs("progress 只对正在跑的工单有效,它已经结束") }
    }

    typealias Outcome = EventKitService.Outcome

    /// 不是工单工具返回 nil。`caller` 是发起调用的会话;无头测试入口没有调用方,按主会话对待。
    @MainActor
    static func call(_ name: String, _ args: [String: Any], island: IslandViewModel?,
                     caller: ChatSession?) async -> Outcome? {
        guard mainNames.contains(name) || botNames.contains(name) else { return nil }
        guard let island else { return fail("spawn_failed", "岛还没就绪。") }
        let cluster = island.center.botCluster
        do {
            if botNames.contains(name) {
                guard let caller, caller.role == .bot, caller.ticketID != nil else {
                    throw Failure.forbidden("\(name) 只有工单的 bot 能调用。")
                }
                return try botCall(name, args, bot: caller, center: island.center)
            }
            if let caller, caller.role != .main {
                throw Failure.forbidden("\(name) 只有主会话能调用。")
            }
            switch name {
            case "ticket_open":
                return try await open(args, cluster: cluster, center: island.center)
            case "ticket_send":
                let id = try requireString(args, "ticket")
                let mode = (args["mode"] as? String) ?? "follow_up"
                guard ["follow_up", "steer", "progress"].contains(mode) else {
                    throw Failure.badArgs("mode 只能是 follow_up、steer 或 progress")
                }
                let message = mode == "progress" ? "" : try requireString(args, "message")
                let disposition = try await island.center.sendToTicket(id, message: message, mode: mode)
                return ok(["ticket": id, "disposition": disposition, "stage": cluster.stage(id).rawValue,
                           "queued": cluster.ticket(id)?.inputs.count ?? 0])
            case "ticket_read":
                return try await read(args, cluster: cluster, center: island.center)
            case "ticket_list":
                return try list(args, cluster: cluster, center: island.center)
            case "ticket_end":
                let id = try requireString(args, "ticket")
                guard let t = cluster.ticket(id) else { throw Failure.notFound(id) }
                let raw = (args["outcome"] as? String) ?? TicketEnd.Outcome.stopped.rawValue
                guard let outcome = TicketEnd.Outcome(rawValue: raw), outcome != .dropped else {
                    throw Failure.badArgs("outcome 只能是 stopped 或 completed")
                }
                // 排着队还没发出去的输入随结束作废,告诉主会话,别以为交代过了
                let dropped = t.inputs.count
                island.center.endTicket(id, outcome: outcome, by: .main)
                var out: [String: Any] = ["ticket": id, "stage": cluster.stage(id).rawValue]
                if let ended = cluster.ticket(id)?.ended { out["outcome"] = ended.outcome.rawValue }
                if dropped > 0 {
                    out["dropped_queued"] = dropped
                    out["note"] = "还有 \(dropped) 条排队的消息没发出去,随结束作废;要做的话再 ticket_send 给它"
                }
                return ok(out)
            default:
                return nil
            }
        } catch let f as Failure {
            return fail(f.code, f.message)
        } catch {
            return fail("spawn_failed", error.localizedDescription)
        }
    }

    @MainActor
    private static func botCall(_ name: String, _ args: [String: Any], bot: ChatSession,
                                center: SessionCenter) throws -> Outcome {
        if name == "ticket_report" {
            guard let state = ReportState(rawValue: try requireString(args, "state")) else {
                throw Failure.badArgs("state 只能是 progress、waiting、ready、blocked、failed 或 dropped")
            }
            let summary = try requireString(args, "summary")
            guard let t = center.recordBotReport(bot, state: state, summary: truncate(summary, summaryLimit)) else {
                throw Failure.notFound(bot.ticketID ?? "")
            }
            var out: [String: Any] = ["ticket": t.id, "recorded": state.rawValue]
            if state.endsTicket { out["note"] = "这一轮结束时工单随之结束;之后有人再发消息,它会重新打开" }
            return ok(out)
        }
        let request = try requireString(args, "request")
        let reason = try requireString(args, "reason")
        let sent = center.handBackFromBot(bot, request: request, reason: reason)
        return ok(["ticket": bot.ticketID ?? "", "handed_back": sent,
                   "note": sent ? "已交还主会话,你手上的工单照常继续" : "这条请求之前已经交还过"])
    }

    @MainActor
    private static func open(_ args: [String: Any], cluster: BotCluster, center: SessionCenter) async throws -> Outcome {
        let title = try requireString(args, "title")
        let task = try requireString(args, "task")
        let directory = try nonEmpty(args["cwd"]).map(existingDirectory)
        // 一件事一张工单:同目录下有同标题、不在跑的,就交给它而不另开
        if let directory,
           let t = SessionCenter.claimableTicket(Array(cluster.tickets.values), title: title, directory: directory,
                                                 isTurnActive: cluster.isTurnActive) {
            let disposition = try await center.sendToTicket(t.id, message: SessionCenter.claimMessage(task),
                                                            mode: "follow_up")
            cluster.update(t.id) { $0.title = title }
            cluster.chat(t.id)?.customTitle = title
            return ok(["ticket": t.id, "title": title, "directory": t.directory, "claimed": true,
                       "disposition": disposition, "stage": cluster.stage(t.id).rawValue,
                       "note": "这件事之前开过工单 \(t.id),已把新任务发给它,沿用它之前的上下文"])
        }
        let t = try center.openTicket(title: title, task: task, directory: directory,
                                      model: nonEmpty(args["model"]), effort: nonEmpty(args["effort"]))
        return ok(["ticket": t.id, "title": t.title, "directory": t.directory, "stage": cluster.stage(t.id).rawValue])
    }

    @MainActor
    private static func read(_ args: [String: Any], cluster: BotCluster, center: SessionCenter) async throws -> Outcome {
        let id = try requireString(args, "ticket")
        guard let t = cluster.ticket(id) else { throw Failure.notFound(id) }
        let messages = await center.ensureBotChat(id)?.messages ?? []
        let entries = SessionCenter.ticketEntries(messages)
        let limit = min(max((args["limit"] as? NSNumber)?.intValue ?? 20, 1), 60)
        let start: Int
        switch nonEmpty(args["from"]) {
        case nil: start = (t.cursor ?? -1) + 1
        case "start"?: start = 0
        case let raw?:
            guard let n = Int(raw), entries.indices.contains(n) else { throw Failure.badArgs("找不到记录 id:\(raw)") }
            start = n + 1
        }
        var out: [[String: Any]] = []
        var used = 0
        var index = max(start, 0)
        while index < entries.count, out.count < limit {
            let e = entries[index]
            var item: [String: Any] = ["id": String(e.id), "role": e.role]
            if e.role == "tool" {
                item["tool"] = e.tool ?? "tool"
                item["summary"] = e.summary ?? ""
                item["result"] = truncate(e.text, entryLimit)
                item["is_error"] = e.isError
            } else {
                item["text"] = truncate(e.text, entryLimit)
            }
            let size = min(e.text.count, entryLimit) + (e.summary?.count ?? 0)
            if !out.isEmpty, used + size > 12_000 { break }
            used += size
            out.append(item)
            index += 1
        }
        var result: [String: Any] = ["ticket": id, "stage": cluster.stage(id).rawValue, "total": entries.count,
                                     "entries": out, "has_more": index < entries.count,
                                     "reports": t.reports.suffix(5).map(reportJSON)]
        if let last = out.last?["id"] as? String, let n = Int(last) {
            result["next"] = last
            if n > (t.cursor ?? -1) { cluster.update(id) { $0.cursor = n } }
        }
        return ok(result)
    }

    @MainActor
    private static func list(_ args: [String: Any], cluster: BotCluster, center: SessionCenter) throws -> Outcome {
        let only = nonEmpty(args["ticket"])
        let includeEnded = args["include_ended"] as? Bool ?? false
        var shown: [Ticket]
        if let only {
            guard let t = cluster.ticket(only) else { throw Failure.notFound(only) }
            shown = [t]
        } else {
            let all = cluster.tickets.values.sorted { $0.lastWokenAt > $1.lastWokenAt }
            shown = all.filter { $0.ended == nil }
            if includeEnded { shown += all.filter { $0.ended != nil }.prefix(10) }
        }
        let tickets: [[String: Any]] = shown.map { t in
            let stage = cluster.stage(t.id)
            let chat = cluster.chat(t.id)
            var item: [String: Any] = [
                "ticket": t.id, "title": t.title, "directory": t.directory, "stage": stage.rawValue,
                "watching": chat.map { c in center.surfaces.contains { $0.selectedChat === c } } ?? false,
                "last_activity": isoString(t.lastTurnEndedAt ?? t.lastWokenAt),
            ]
            if stage.isTurnActive, let started = cluster.turnStartedAt[t.id] {
                item["elapsed_sec"] = Int(Date().timeIntervalSince(started))
            }
            if let report = t.conclusion {
                var json = reportJSON(report)
                json["summary"] = truncate(report.summary, 300)
                item["latest_report"] = json
            }
            if let ended = t.ended { item["ended"] = ["outcome": ended.outcome.rawValue, "by": ended.by.rawValue] }
            if let chat {
                let total = SessionCenter.ticketEntries(chat.messages).count
                item["unread"] = max(0, total - (t.cursor ?? -1) - 1)
            }
            if !t.inputs.isEmpty { item["queued"] = t.inputs.count }
            return item
        }
        return ok(["tickets": tickets])
    }

    // MARK: - 小工具

    private static func reportJSON(_ r: TicketReport) -> [String: Any] {
        ["state": r.state.rawValue, "summary": truncate(r.summary, entryLimit), "at": isoString(r.at)]
    }

    private static func isoString(_ date: Date) -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        return iso.string(from: date)
    }

    private static func existingDirectory(_ given: String) throws -> String {
        let path = (NSString(string: given).expandingTildeInPath as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure.badArgs("cwd 不是存在的目录:\(given)")
        }
        return path
    }

    private static func nonEmpty(_ v: Any?) -> String? {
        (v as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    private static func requireString(_ args: [String: Any], _ k: String) throws -> String {
        guard let s = nonEmpty(args[k]) else { throw Failure.badArgs("\(k) 不能为空") }
        return s
    }

    static func truncate(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + "\n…(截断,共 \(s.count) 字)" : s
    }

    private static func ok(_ obj: [String: Any]) -> Outcome {
        var o = obj
        o["ok"] = true
        return .done(json(o))
    }

    private static func fail(_ code: String, _ msg: String) -> Outcome {
        .fail(json(["ok": false, "error": code, "msg": msg]))
    }

    private static func json(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
}
