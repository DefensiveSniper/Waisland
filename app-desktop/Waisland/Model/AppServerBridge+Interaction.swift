import Foundation

extension AppServerBridge {
    /// 三种 `*/requestApproval` 走同一入口，但正文体裁与应答形状按种类分流：命令读
    /// `command`；文件改动按 itemId 回查明细；权限升级读 `permissions` 清单。
    func handleApprovalRequest(_ call: ServerCall, params: [String: Any]) {
        let (turn, readOnly) = withLock { (activeTurn, readOnlyTurn) }
        guard let kind = Self.approvalKind(forMethod: call.method) else { call.cancel(); return }
        if readOnly, childThread(in: params) == nil {
            call.cancel()
            return
        }
        let cwd = params["cwd"] as? String
        let reason = (params["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let permissions = params["permissions"] as? [String: Any]
        let body: String
        switch kind {
        case .command, .mcp:                 // MCP 走 elicitation 入口，这里不会命中
            body = (params["command"] as? String) ?? "(未给出命令)"
        case .fileChange:
            let itemID = call.item
            body = itemID.flatMap { id in withLock { fileChangeBodies[id] } } ?? "(未收到改动明细)"
        case .permissions:
            body = Self.permissionsApprovalBody(permissions, cwd: cwd)
        }

        let req = ApprovalRequest(kind: kind, command: body, cwd: cwd, reason: reason) { approve in
            guard call.reply(ServerCall.approval(kind, permissions, approve)) else { return }
            // 决策本身是学习信号:任务层(tasks.py)读它判断这一轮用户放行了什么、拒绝了什么。
            if kind == .command {
                EvolveStore.logApproval(command: body, decision: approve ? "accept" : "cancel", params: params)
            }
        }
        deliver(call, turn: turn, child: childThread(in: params), event: .approval(req)) {
            .approval(thread: $0, req)
        }
    }

    // 订阅可能在构造卡片时结束。没有任何接收方时立即解除内核等待。
    private func deliver(_ call: ServerCall, turn: AsyncStream<AgentEvent>.Continuation?,
                         child: String?, event: AgentEvent, background: (String) -> BackgroundEvent) {
        guard call.current else { call.cancel(); return }
        if let child {
            if !emitBackground(background(child)) { call.cancel() }
        } else if let turn, case .enqueued = turn.yield(event) {
            return
        } else {
            call.cancel()
        }
    }

    static func approvalKind(forMethod method: String) -> ApprovalRequest.Kind? {
        switch RPCMethod(rawValue: method) {
        case .itemCommandExecutionRequestApproval: return .command
        case .itemFileChangeRequestApproval: return .fileChange
        case .itemPermissionsRequestApproval: return .permissions
        default: return nil
        }
    }

    /// 计划模式等场景：模型用 request_user_input 工具结构化提问，app-server 发来本请求等岛应答。
    /// 解析问题交给 UI；没有 UI / 没有问题时回空答案，避免 turn 永久挂起。
    func handleUserInputRequest(_ call: ServerCall, params: [String: Any]) {
        if withLock({ readOnlyTurn }), childThread(in: params) == nil {
            call.cancel()
            return
        }
        let turn = withLock { activeTurn }
        let rawQs = (params["questions"] as? [[String: Any]]) ?? []
        let questions: [UserInputQuestion] = rawQs.map { q in
            let opts = (q["options"] as? [[String: Any]])?.map {
                UserInputOption(label: ($0["label"] as? String) ?? "",
                                description: ($0["description"] as? String) ?? "")
            } ?? []
            return UserInputQuestion(
                id: (q["id"] as? String) ?? "",
                header: (q["header"] as? String) ?? "",
                question: (q["question"] as? String) ?? "",
                isSecret: (q["isSecret"] as? Bool) ?? false,
                options: opts)
        }
        guard !questions.isEmpty, questions.allSatisfy({ !$0.id.isEmpty }),
              Set(questions.map(\.id)).count == questions.count else {
            call.cancel()
            return
        }
        let req = UserInputRequest(questions: questions) { answers in
            call.reply(ServerCall.answers(answers))
        }
        deliver(call, turn: turn, child: childThread(in: params), event: .userInput(req)) {
            .userInput(thread: $0, req)
        }
    }

    /// 内核里的岛内工具请岛执行(侧聊查阅、工单工具、jobs_run)。条目与审批内核已出,这里只执行并回结果;
    /// 调用方按本进程绑定的会话认(子智能体线程也算在开它的会话名下)。
    func handleIslandToolCall(_ call: ServerCall, params: [String: Any]) {
        guard let invocation = IslandInvocation(params),
              let source = call.thread, let turn = call.turn else { call.cancel(); return }
        let tool = invocation.tool
        let args = invocation.arguments
        Task { @MainActor [weak self] in
            guard let self else { call.cancel(); return }
            let context = self.withLock { () -> (String, SessionRole, PermissionMode)? in
                guard self.daemonGeneration == call.generation, self.threadEpoch == call.epoch,
                      let key = self.sessionKey, let role = self.sessionRole, self.wrapupOf == nil,
                      let root = self.threadID else { return nil }
                let child = source != root
                guard IslandToolPolicy.shared?.permits(tool, role: role, child: child,
                                                       signal: !child && self.readOnlyTurn) == true else { return nil }
                if child {
                    guard let current = self.childTurns[source], current.id == turn else { return nil }
                    return (key, role, current.mode)
                }
                guard self.activeTurn != nil, !self.endedTurnIDs.contains(turn),
                      self.activeTurnID == nil || self.activeTurnID == turn else { return nil }
                return (key, role, self.turnPermission)
            }
            let outcome: EventKitService.Outcome
            if let (key, role, mode) = context {
                outcome = await DesktopToolDispatcher.shared.callTool(tool, args, callerKey: key,
                                                                  expectedRole: role, permission: mode)
            } else {
                outcome = .fail("当前会话或回合没有此工具的执行权限。")
            }
            call.reply(ServerCall.tool(outcome.message, outcome.ok))
        }
    }

    /// MCP 工具调用征询：内核把工具名/描述/入参放在 `_meta` 里（键见 protocol 的
    /// mcp_approval_meta），据此渲染「调用什么工具、带什么参数」，而不是只显示那句英文。
    func handleMcpElicitationRequest(_ call: ServerCall, params: [String: Any]) {
        let (turn, readOnly, caller) = withLock { (activeTurn, readOnlyTurn, sessionKey) }
        let server = (params["serverName"] as? String) ?? "MCP"
        let message = (params["message"] as? String) ?? "允许 \(server) 执行这次工具调用？"
        let meta = params["_meta"] as? [String: Any]
        let child = childThread(in: params)
        if readOnly, child == nil {
            call.reply(ServerCall.elicitation("decline"))
            return
        }
        guard turn != nil || child != nil else {
            call.cancel()
            return
        }
        let preview = Self.mcpPreview(meta: meta)
        let terminalBody = Self.terminalApprovalBody(meta: meta, caller: caller.flatMap(UUID.init(uuidString:)))
        let request = ApprovalRequest(
            kind: .mcp,
            // 发邮件的卡:岛上、首页与回执里看到的也是收件人、主题、正文,不是一串参数
            command: terminalBody
                ?? preview.map(Self.previewSummary)
                ?? Self.mcpApprovalBody(meta: meta, message: message, url: params["url"] as? String),
            cwd: nil,
            // 工具自带的说明是写给模型看的英文长文,卡上只标一句来源
            reason: "来自 \(server)",
            subject: Self.mcpToolLabel(meta: meta),
            preview: preview
        ) { accepted in
            call.reply(ServerCall.elicitation(accepted ? "accept" : "decline"))
        }
        deliver(call, turn: turn, child: child, event: .approval(request)) {
            .approval(thread: $0, request)
        }
    }

    /// 卡片标题里的工具名：优先服务端给的显示名，其次工具 id。
    static func mcpToolLabel(meta: [String: Any]?) -> String? {
        for key in ["tool_title", "tool_name"] {
            if let name = meta?[key] as? String, !name.isEmpty { return name }
        }
        return nil
    }

    /// 发邮件、存草稿一类的工具:把入参读成一封信,卡上先给人看收件人、主题和正文。
    /// 认法是工具名带 mail 且入参里有收件人或正文;转发(只给原信 id)这类读不出信的不算。
    static func mcpPreview(meta: [String: Any]?) -> ApprovalPreview? {
        let tool = ((meta?["tool_name"] as? String) ?? "").lowercased()
        guard tool.contains("mail") else { return nil }
        var params = meta?["tool_params"] as? [String: Any] ?? [:]
        if params.isEmpty, let display = meta?["tool_params_display"] as? [[String: Any]] {
            for param in display {
                if let name = param["name"] as? String { params[name] = param["value"] }
            }
        }
        func text(_ keys: String...) -> String? {
            for key in keys {
                if let value = params[key] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        func addresses(_ key: String) -> [String] {
            if let list = params[key] as? [String] { return list.filter { !$0.isEmpty } }
            guard let raw = params[key] as? String else { return [] }
            return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let to = addresses("to")
        let body = text("body", "text", "content", "message") ?? ""
        guard !to.isEmpty || !body.isEmpty else { return nil }
        let attachments = (params["attachments"] as? [Any])?.count ?? 0
        return .email(EmailDraft(to: to, cc: addresses("cc"), bcc: addresses("bcc"),
                                 subject: text("subject") ?? "", body: body, attachments: attachments,
                                 isDraft: tool.contains("draft")))
    }

    /// 卡上先看内容的那几行文字版:收件人、主题、正文开头
    static func previewSummary(_ preview: ApprovalPreview) -> String {
        switch preview {
        case .email(let mail):
            var lines: [String] = []
            if !mail.to.isEmpty { lines.append("收件人：" + mail.to.joined(separator: ", ")) }
            lines.append("主题：" + (mail.subject.isEmpty ? "（无主题）" : mail.subject))
            let body = mail.body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !body.isEmpty { lines.append("正文：" + (body.count > 120 ? String(body.prefix(120)) + "…" : body)) }
            return lines.joined(separator: "\n")
        }
    }

    /// 终端写入类工具的审批正文:标出终端编号与目录,并原样展示完整 `text` / `key`,绝不做 60 字截断。
    static func terminalApprovalBody(meta: [String: Any]?, caller: UUID? = nil) -> String? {
        guard let tool = meta?["tool_name"] as? String,
              tool == "terminal_run" || tool == "terminal_send_key" else { return nil }
        var params = meta?["tool_params"] as? [String: Any] ?? [:]
        if params.isEmpty, let display = meta?["tool_params_display"] as? [[String: Any]] {
            for param in display {
                if let name = param["name"] as? String { params[name] = param["value"] }
            }
        }
        let session = (params["session"] as? String) ?? "未知终端"
        let cwd = caller.flatMap { TerminalTools.location(of: session, for: $0)?.directory.path }
        let target = cwd.map { "\(session)（\($0)）" } ?? session
        if tool == "terminal_run" {
            let text = (params["text"] as? String) ?? ""
            let submit = (params["submit"] as? Bool) ?? true
            let mode = submit ? "提交执行" : "写入（不回车）"
            return "终端：\(target)\n\(mode)：\(text)"
        }
        let key = (params["key"] as? String) ?? ""
        return "终端：\(target)\n按键：\(key)"
    }

    /// MCP 审批正文：有入参就逐行列「参数：值」，否则回落到内核给的那句话；
    /// url 模式把目标地址附在末尾（点开前总得知道去哪）。
    static func mcpApprovalBody(meta: [String: Any]?, message: String, url: String? = nil) -> String {
        var lines: [String] = []
        // tool_params_display 是服务端排好序的展示形状；退化时直接读 tool_params 对象。
        if let display = meta?["tool_params_display"] as? [[String: Any]] {
            for param in display.prefix(4) {
                let name = (param["display_name"] as? String) ?? (param["name"] as? String) ?? ""
                guard !name.isEmpty else { continue }
                lines.append("\(name)：\(compactValue(param["value"]))")
            }
        } else if let raw = meta?["tool_params"] as? [String: Any] {
            for key in raw.keys.sorted().prefix(4) {
                lines.append("\(key)：\(compactValue(raw[key]))")
            }
        }
        if lines.isEmpty { lines.append(message) }
        if let url, !url.isEmpty { lines.append(url) }
        return lines.joined(separator: "\n")
    }

    /// 入参值压成一行：字符串去引号，其余走紧凑 JSON，过长截断。
    private static func compactValue(_ value: Any?) -> String {
        var text: String
        switch value {
        case let s as String: text = s
        case let n as NSNumber: text = n.stringValue
        case .none, is NSNull: text = "—"
        default:
            let data = try? JSONSerialization.data(withJSONObject: value as Any,
                                                   options: [.fragmentsAllowed, .sortedKeys])
            text = data.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: value!)
        }
        text = text.replacingOccurrences(of: "\n", with: " ")
        return text.count > 60 ? String(text.prefix(60)) + "…" : text
    }

    // MARK: - 审批卡正文

    /// 文件改动审批的正文：每个文件一行「动作 路径 +增 −删」，超过 4 个折成一行合计。
    /// 明细取自内核在请审批前已发出的 fileChange item(begin 早于 run)。
    static func fileChangeApprovalBody(_ changes: [[String: Any]], cwd: String? = nil) -> String? {
        guard !changes.isEmpty else { return nil }
        var lines: [String] = []
        for change in changes.prefix(4) {
            guard let path = change["path"] as? String else { continue }
            let kind = (change["kind"] as? [String: Any])?["type"] as? String
            let verb = switch kind {
            case "add": "新建"
            case "delete": "删除"
            default: "修改"
            }
            var line = "\(verb) \(abbreviatePath(path, cwd: cwd))"
            let (added, removed) = diffStat(change["diff"] as? String)
            if added > 0 || removed > 0 { line += "  +\(added) −\(removed)" }
            if let moved = (change["kind"] as? [String: Any])?["move_path"] as? String {
                line += " → \(abbreviatePath(moved, cwd: cwd))"
            }
            lines.append(line)
        }
        if changes.count > lines.count { lines.append("…共 \(changes.count) 个文件") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// 权限升级审批的正文：申请到的每项权限一行。参数形状见协议 RequestPermissionProfile。
    static func permissionsApprovalBody(_ permissions: [String: Any]?, cwd: String?) -> String {
        var lines: [String] = []
        if let fs = permissions?["fileSystem"] as? [String: Any] {
            // entries 是新形状；read/write 数组是待废弃的旧形状，两者都可能来。
            for entry in (fs["entries"] as? [[String: Any]] ?? []) {
                let access = entry["access"] as? String
                let verb = access == "write" ? "写入" : (access == "deny" ? "禁止" : "读取")
                guard let target = permissionPathLabel(entry["path"], cwd: cwd) else { continue }
                lines.append("\(verb) \(target)")
            }
            for path in (fs["read"] as? [String] ?? []) { lines.append("读取 \(abbreviatePath(path, cwd: cwd))") }
            for path in (fs["write"] as? [String] ?? []) { lines.append("写入 \(abbreviatePath(path, cwd: cwd))") }
        }
        if let net = permissions?["network"] as? [String: Any], net["enabled"] as? Bool == true {
            lines.append("联网访问")
        }
        return lines.isEmpty ? "(未说明具体权限)" : lines.joined(separator: "\n")
    }

    /// FileSystemPath 三态：具体路径 / glob / 特殊位置。
    private static func permissionPathLabel(_ raw: Any?, cwd: String?) -> String? {
        guard let dict = raw as? [String: Any] else { return (raw as? String).map { abbreviatePath($0, cwd: cwd) } }
        switch dict["type"] as? String {
        case "path":         return (dict["path"] as? String).map { abbreviatePath($0, cwd: cwd) }
        case "glob_pattern": return (dict["pattern"] as? String).map { abbreviatePath($0, cwd: cwd) }
        case "special":      return dict["value"] as? String
        default:             return nil
        }
    }

    /// 审批卡宽度有限：工作目录内的路径显示相对路径，家目录下折成 ~/，其余保留尾部两段。
    private static func abbreviatePath(_ path: String, cwd: String?) -> String {
        if let cwd, !cwd.isEmpty, path.hasPrefix(cwd + "/") { return String(path.dropFirst(cwd.count + 1)) }
        let home = NSHomeDirectory()
        var shown = path.hasPrefix(home + "/") ? "~/" + path.dropFirst(home.count + 1) : path
        if shown.count > 44 {
            let parts = shown.split(separator: "/").suffix(2).joined(separator: "/")
            shown = "…/" + parts
        }
        return shown
    }

    /// 统一 diff 的增删行数（不计 +++/--- 文件头）。
    static func diffStat(_ diff: String?) -> (added: Int, removed: Int) {
        guard let diff else { return (0, 0) }
        var added = 0, removed = 0
        for line in diff.split(separator: "\n") {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { added += 1 }
            else if line.hasPrefix("-"), !line.hasPrefix("---") { removed += 1 }
        }
        return (added, removed)
    }
}
