import Foundation

@MainActor
final class DesktopToolDispatcher {
    static let shared = DesktopToolDispatcher()
    weak var island: IslandViewModel?

    // HTTP 调用受公开列表约束，内核转发还要核对会话身份。
    func callTool(_ name: String, _ args: [String: Any],
                          callerKey: String? = nil, expectedRole: SessionRole? = nil,
                          permission: PermissionMode = .ask) async -> EventKitService.Outcome {
        func str(_ k: String) -> String? { (args[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let caller = callerKey.flatMap { island?.session(forToolKey: $0) }
        if let expectedRole {
            guard let caller, caller.role == expectedRole else { return .fail("调用会话已失效。") }
        } else if !EventKitHTTPServer.isCallableOverHTTP(name) || (callerKey != nil && caller == nil) {
            return .fail("工具或调用会话不可用。")
        }
        if let outcome = await EventKitTools.call(name, args) { return outcome }
        if let outcome = await AbleSciTools.call(name, args, caller: caller, island: island) { return outcome }
        if let outcome = await TicketTools.call(name, args, island: island, caller: caller) { return outcome }
        if let outcome = await CredentialTools.call(name, args, island: island, caller: caller) { return outcome }
        if let outcome = await BrowserTools.call(name, args, island: island, caller: caller, permission: permission) { return outcome }
        if let outcome = await TerminalTools.call(name, args, island: island, caller: caller) { return outcome }
        if let outcome = await SpaceTools.call(name, args) { return outcome }
        switch name {
        case "internal_file_check":
            guard expectedRole != nil, let caller, let panel = BrowserTools.panel,
                  let paths = args["paths"] as? [String] else { return .fail("文件核对所需的会话已失效。") }
            return panel.roll.checks.checkFiles(paths, for: caller, panel: panel)
        case "internal_context":
            guard let caller, let snapshot = BrowserTools.panel?.context(for: caller, target: str("target")) else {
                return .done("当前会话没有相关操作。")
            }
            return .done(snapshot.application + "\n" + snapshot.untrusted)
        case "internal_watch":
            guard expectedRole != nil, let caller, let island, let panel = BrowserTools.panel,
                  [.main, .side, .research].contains(caller.role) else { return .fail("需要有效的桌面会话。") }
            return await panel.watch(args: args, chat: caller, center: island.center, permission: permission)
        case "internal_unwatch":
            guard let caller, let id = str("id"), let roll = BrowserTools.panel?.roll,
                  let wait = roll.waits.values.first(where: { $0.chat == caller.id && $0.id.uuidString == id }) else {
                return .fail("该会话没有这项等待。")
            }
            roll.stop(tab: wait.tab)
            return .done("已停止等待。")
        case "wiki_search":
            let q = (str("query") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return .fail("query 不能为空。") }
            let k = (args["k"] as? Int) ?? Int(str("k") ?? "") ?? 5
            guard let out = await WikiBridge.run(["search", "--query", q, "--k", String(k)]) else {
                return .fail("知识库检索失败(知识库可能未启用:设置 ▸ 学到的关于我 ▸ 知识库)。")
            }
            return EventKitService.Outcome(ok: true, message: out)
        case "wiki_read":
            let path = (str("path") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return .fail("path 不能为空。") }
            guard let out = await WikiBridge.run(["read", "--path", path]) else {
                return .fail("读取失败:\(path) 不存在或不在 wiki/、raw/ 下。")
            }
            return EventKitService.Outcome(ok: true, message: out)
        case "wiki_submit":
            var payload: [String: Any] = [:]
            for key in ["target", "op", "body", "raw_text", "title", "agent"] {
                if let v = str(key) { payload[key] = v }
            }
            guard let out = await WikiBridge.run(["submit"], stdinJSON: payload),
                  let data = out.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .fail("投稿失败(知识库可能未启用)。")
            }
            let message = obj["message"] as? String ?? out
            guard obj["ok"] as? Bool ?? false else { return .fail(message) }
            WikiTickScheduler.shared.kick()   // 不等 30 分钟的定时:静置期过后就处理
            return EventKitService.Outcome(ok: true, message: message)
        case "ax_wake_list", "ax_wake_scan", "ax_wake_set", "ax_wake_verify":
            return await Self.axWakeTool(name, args)
        case "jobs_add", "jobs_update":
            guard let caller, expectedRole != nil, caller.role != .job else { return .fail("需要任务创建会话。") }
            return Self.jobModels(caller, model: str("model"))
        case "jobs_run":
            guard caller?.role == .main || caller?.role == .side else { return .fail("当前会话不能启动任务。") }
            return await jobsRun(args)
        case "read_session_reference":
            guard caller?.role == .main, let island, let id = str("id") else { return .fail("需要主会话和来源 ID。") }
            return await island.center.sessionReference(id: id)
        case "list_sidechats":
            guard let island else { return .fail("岛还没就绪。") }
            let limit = (args["limit"] as? Int) ?? Int(str("limit") ?? "") ?? 10
            let out = await island.sidechatList(includeClosed: (args["include_closed"] as? Bool) ?? false, limit: limit)
            return .done(out)
        case "read_sidechat":
            guard let island else { return .fail("岛还没就绪。") }
            let start = (args["start"] as? Int) ?? Int(str("start") ?? "")
            let limit = (args["limit"] as? Int) ?? Int(str("limit") ?? "") ?? IslandViewModel.sidechatReadDefault
            let result = await island.center.sidechatTranscript(id: str("id") ?? "", start: start, limit: limit, allowMainHistory: caller?.role == .main)
            if let text = result.text { return .done(text) }
            return .fail(result.error ?? "读取失败。")
        default:
            return .fail("未知工具：\(name)")
        }
    }

    // 内核负责锁内写入。这里只按已验证的调用会话解析模型，不接收外部网关或凭证。
    private static func jobModels(_ caller: ChatSession, model: String?) -> EventKitService.Outcome {
        let created = JobModel.capture(caller)
        var result = ["created": created]
        if let model {
            if model == created.model {
                result["selected"] = created
            } else {
                let matches = ModelProviderStore.load().filter { $0.enabledModels.contains(model) }
                guard let provider = matches.first(where: { $0.id == created.providerID })
                        ?? (matches.count == 1 ? matches.first : nil) else {
                    return .fail("请在设置 ▸ 任务中选择提供商和模型「\(model)」。")
                }
                result["selected"] = created.selecting(model, provider: provider)
            }
        }
        guard let data = try? JSONEncoder().encode(result) else { return .fail("无法保存模型配置。") }
        return .done(String(decoding: data, as: UTF8.self))
    }

    private func jobsRun(_ args: [String: Any]) async -> EventKitService.Outcome {
        guard let id = args["id"] as? String, let job = JobStore.load().first(where: { $0.id == id }) else {
            return .fail("没有这条任务。")
        }
        let started = island?.runJob(job) ?? false
        if !started, island?.center.runningJobIDs.contains(id) != true {
            return .fail(JobStore.load().first { $0.id == id }?.failure ?? "无法启动任务「\(job.title)」。")
        }
        return .done(started ? "已在后台开始跑「\(job.title)」;跑完有值得说的,结果会以 <job_report> 送到主会话。"
                             : "「\(job.title)」正在跑,这次没有另起一份。")
    }

    private static func axWakeTool(_ name: String, _ args: [String: Any]) async -> EventKitService.Outcome {
        let result: Any? = await Task.detached { () -> Any? in
            switch name {
            case "ax_wake_list":
                return AXWakeStore.list(app: args["app"] as? String)
            case "ax_wake_scan":
                return AXWakeStore.scan(apps: args["apps"] as? [String] ?? [])
            case "ax_wake_set":
                guard let id = args["bundle_id"] as? String, !id.isEmpty else { return nil }
                let relaunch = (args["cef_relaunch"] as? String).flatMap { ["ask", "always", "never"].contains($0) ? $0 : nil }
                return AXWakeStore.set(bundleID: id, enabled: args["enabled"] as? Bool, cefRelaunch: relaunch)
            default:
                guard let app = args["app"] as? String, !app.isEmpty else { return nil }
                return AXWakeStore.verify(app: app)
            }
        }.value
        guard let result,
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return .fail("参数不完整:\(name == "ax_wake_set" ? "需要 bundle_id" : "需要 app")。")
        }
        return EventKitService.Outcome(ok: true, message: text)
    }
}
