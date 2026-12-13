import Foundation

/// 凭证工具的岛内执行端:credential_list / credential_request / credential_save。
/// 定义与审批档在内核(island_specs/credentials.json),内核经 island/tool/call 转来。
/// 取用与保存都在调用方会话里弹凭证卡,用户点了才交出或存下;列表永远不带密码与 Key。
enum CredentialTools {
    static let names: Set<String> = ["credential_list", "credential_request", "credential_save"]
    /// 内核看不出占位符要发往哪个网站时请岛问用户的那张卡;不是给模型的工具
    static let useConfirmName = "credential_use_confirm"

    /// 卡片挂多久没人理就撤下,告诉模型超时
    static let cardTimeout: TimeInterval = 600

    typealias Outcome = EventKitService.Outcome

    /// 不是凭证工具返回 nil。`caller` 是发起调用的会话;没有调用方(后台自动化轮)就弹不了卡。
    @MainActor
    static func call(_ name: String, _ args: [String: Any], island: IslandViewModel?,
                     caller: ChatSession?) async -> Outcome? {
        guard names.contains(name) || name == useConfirmName else { return nil }
        if name == useConfirmName {
            return await confirmUse(args, center: island?.center, chat: caller)
        }
        if name == "credential_list" {
            let list = CredentialStore.filter(CredentialStore.load(), query: string(args, "query"))
            return ok(["credentials": list.map(summary), "total": list.count])
        }
        guard let island else { return .fail("岛还没就绪,稍后再试。") }
        guard let caller else { return .fail("这次调用没有能弹卡的会话,凭证只能在用户看得到的会话里取用或保存。") }
        switch name {
        case "credential_request":
            return await request(args, center: island.center, chat: caller)
        default:
            return await save(args, center: island.center, chat: caller)
        }
    }

    // MARK: credential_request

    @MainActor
    private static func request(_ args: [String: Any], center: SessionCenter, chat: ChatSession) async -> Outcome {
        guard let purpose = string(args, "purpose") else { return .fail("purpose 不能为空:说明要拿凭证去做什么。") }
        let rawFields = (args["fields"] as? [Any] ?? []).compactMap { $0 as? String }
        let fields = rawFields.compactMap(CredentialField.init(rawValue:))
        if fields.count != rawFields.count {
            return .fail("fields 只能是 url、account、password、base_url、key")
        }
        var preselect: UUID?
        if let raw = string(args, "credential") {
            guard let id = UUID(uuidString: raw), CredentialStore.credential(id: id) != nil else {
                return .fail("没有这条凭证:\(raw)。先用 credential_list 看有哪些。")
            }
            preselect = id
        }
        let prompt = CredentialPrompt(kind: .request, purpose: purpose, site: string(args, "site"),
                                      fields: fields, preselect: preselect)
        guard let decision = await center.askCredential(in: chat, prompt: prompt) else { return timeout() }
        switch decision {
        case .provide(let id, let picked):
            guard let c = CredentialStore.credential(id: id) else { return .fail("这条凭证刚被删掉了。") }
            receipt(prompt, decision, center: center, chat: chat)
            return ok(handover(CredentialStore.draft(of: c), fields: picked, storedID: c.id))
        case .provideNew(let draft, let picked, let store):
            // 存不进钥匙串也照样交出:用户点的是「提供」,存只是顺手
            let stored = store ? CredentialStore.save(draft, original: nil) : nil
            receipt(prompt, decision, stored: !store || stored != nil, center: center, chat: chat)
            var out = handover(draft, fields: picked, storedID: stored?.id)
            if store && stored == nil { out["store_error"] = "写进钥匙串失败,没有存进凭证存储;这次照样交出了" }
            return ok(out)
        case .save, .decline:
            receipt(prompt, .decline, center: center, chat: chat)
            return declined("用户没有提供凭证。不要为这件事再要;确实需要的话,直接问用户。")
        }
    }

    /// 交给内核的内容只在这里成形:名称加上用户勾选的那几项原文,勾了但是空的列进 missing;
    /// 另带凭证短号与网站(网址与 Base URL 的主机)。内核把密码与 Key 的原文留在自己那边,
    /// 换成占位符 `{{cred:<短号>.<项>}}` 再交给模型,并按网站限定占位符能用在哪。
    static func handover(_ draft: CredentialDraft, fields: [CredentialField], storedID: UUID?) -> [String: Any] {
        var credential: [String: Any] = ["name": displayName(draft)]
        if let storedID { credential["id"] = storedID.uuidString }
        let handle = String((storedID ?? UUID()).uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        let hosts = [CredentialStore.host(of: draft.url), CredentialStore.host(of: draft.baseURL)]
            .compactMap { $0 }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        var missing: [String] = []
        for field in fields {
            let raw = draft.value(field)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 密码原样交出(首尾空格可能是密码的一部分),其余去掉首尾空白
            if trimmed.isEmpty { missing.append(field.rawValue) }
            else { credential[field.rawValue] = field == .password ? raw : trimmed }
        }
        var out: [String: Any] = ["status": "provided", "credential": credential, "handle": handle, "hosts": hosts]
        if !missing.isEmpty { out["missing"] = missing }
        if storedID == nil { out["stored"] = false }   // 当场填的,没存进凭证存储
        return out
    }

    // MARK: 看不出网站时的确认

    /// 内核发来:占位符要用在网站对不上号或看不出来的地方(或这条凭证没填网址)。在调用方会话里问一句,
    /// 卡上带着要执行的内容;每次都问。5 分钟没人理按拒绝。
    @MainActor
    private static func confirmUse(_ args: [String: Any], center: SessionCenter?, chat: ChatSession?) async -> Outcome {
        guard let center, let chat else { return ok(["allowed": false]) }
        let label = string(args, "credential") ?? "这条凭证"
        let reason = string(args, "reason") ?? "这次看不出会发往哪个网站"
        let place = toolPlace(string(args, "tool") ?? "")
        // 卡上带着这次要执行的内容(还是占位符),用户看清楚再放行;每次都问,不记住
        let preview = string(args, "preview").map { "\n\n\($0)" } ?? ""
        let allowed = await center.askLocalConfirm(
            in: chat, header: "凭证",
            question: "WAI 要在\(place)里填入「\(label)」，\(reason)。允许这一次吗？\(preview)",
            confirm: "允许", cancel: "拒绝", timeout: 300)
        return ok(["allowed": allowed])
    }

    /// 内核的工具名换成人话
    static func toolPlace(_ tool: String) -> String {
        switch tool {
        case "exec_command", "shell_command", "shell", "local_shell": return "命令"
        case "write_stdin": return "命令的输入"
        case "apply_patch": return "文件改动"
        case "computer": return "电脑操作的输入"
        default: return tool.isEmpty ? "工具" : " \(tool) "
        }
    }

    // MARK: credential_save

    @MainActor
    private static func save(_ args: [String: Any], center: SessionCenter, chat: ChatSession) async -> Outcome {
        var draft = CredentialDraft()
        if let raw = string(args, "credential") {
            guard let id = UUID(uuidString: raw), let existing = CredentialStore.credential(id: id) else {
                return .fail("没有这条凭证:\(raw)。新存一条就不要传 credential。")
            }
            draft = CredentialStore.draft(of: existing)
        }
        if let v = string(args, "name") { draft.name = v }
        if let v = string(args, "note") { draft.note = v }
        // 五项:传了就列在卡上。有值的覆盖;空串是留空框让用户填,更新时不清掉原值。没传的保持原样(更新时)或不列
        var named: [CredentialField] = []
        for field in CredentialField.allCases {
            guard let raw = args[field.rawValue] as? String else { continue }
            named.append(field)
            // 密码原样保留首尾空格,其余去掉首尾空白
            let value = field == .password ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { draft.set(field, value) }
        }
        guard !draft.filledFields.isEmpty || !named.isEmpty else {
            return .fail("网址、账号、密码、base_url、key 至少要传一项;要用户自己填的项传空字符串。")
        }
        // purpose 在内核规格里必填;旧内核没有这一项时退回按名称拼的一句,不至于整个存不了
        let purpose = string(args, "purpose")
            ?? (draft.id == nil ? "存成「\(displayName(draft))」" : "更新「\(displayName(draft))」")
        let prompt = CredentialPrompt(kind: .save, purpose: purpose, fields: named, draft: draft)
        guard let decision = await center.askCredential(in: chat, prompt: prompt) else { return timeout() }
        guard case .save(let edited) = decision else {
            receipt(prompt, .decline, center: center, chat: chat)
            return declined("用户选择不存。不要再为这条凭证提出保存。")
        }
        // 改的是已有那条:密码与 Key 跟库里的比,卡上没动就不写
        let original = edited.id.flatMap { CredentialStore.credential(id: $0) }.map(CredentialStore.draft(of:))
        let saved = CredentialStore.save(edited, original: original)
        receipt(prompt, decision, stored: saved != nil, center: center, chat: chat)
        guard let stored = saved else {
            return .fail("写进钥匙串失败,没有存下。请用户在「设置 ▸ 凭证存储」里手动添加。")
        }
        // 直接告诉模型存了哪几项,不必再调 credential_list 核对,也就不会因为看不清而默默重弹
        let filled = stored.filledFields
        var out: [String: Any] = ["status": "saved", "id": stored.id.uuidString, "name": stored.displayName,
                                  "updated": edited.id != nil, "fields": filled.map(\.rawValue)]
        let missing = named.filter { !filled.contains($0) }
        if !missing.isEmpty {
            out["missing"] = missing.map(\.rawValue)
            out["note"] = "卡上列了 missing 里这几项,用户没有填。不要为补这几项再弹卡;确实需要的话,先在回复里问用户。"
        }
        return ok(out)
    }

    // MARK: 步骤行与详情窗里打码

    /// 步骤行、详情窗、工单记录看到的参数:credential_save 的密码与 Key 换成圆点。模型那边照常拿原文。
    static func displayArguments(tool: String?, _ arguments: Any?) -> Any? {
        guard let tool, names.contains(tool) else { return arguments }
        // 认不出形状就整个不显示,宁可少看也不漏
        guard var args = arguments as? [String: Any] else { return arguments == nil ? nil : CardReceipt.secretMask }
        for field in [CredentialField.password, .key] where !((args[field.rawValue] as? String) ?? "").isEmpty {
            args[field.rawValue] = CardReceipt.secretMask
        }
        return args
    }

    /// 步骤行、详情窗、工单记录看到的结果:交出的密码与 Key 换成圆点。
    static func displayResult(tool: String?, _ text: String?) -> String? {
        guard let tool, names.contains(tool), let text else { return text }
        // 成功的结果都是 JSON 对象;解不开又像 JSON 的(截断、被包了一层)整段隐藏,一句话的报错照常显示
        guard let data = text.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ? hiddenResult : text
        }
        guard var credential = obj["credential"] as? [String: Any] else { return text }
        for field in [CredentialField.password, .key] {
            guard let value = credential[field.rawValue] as? String, !value.hasPrefix("{{cred:") else { continue }
            credential[field.rawValue] = CardReceipt.secretMask
        }
        obj["credential"] = credential
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return hiddenResult
        }
        return String(data: out, encoding: .utf8) ?? hiddenResult
    }

    static let hiddenResult = "(凭证内容不在这里显示)"

    /// 办完才记回执,写的是实际结果(交出了、存下了,或存不进钥匙串)。
    @MainActor
    private static func receipt(_ prompt: CredentialPrompt, _ decision: CredentialDecision, stored: Bool = true,
                                center: SessionCenter, chat: ChatSession) {
        center.recordReceipt(owner: .turn, shownOn: chat) {
            CardReceipt.credential(prompt, decision: decision, stored: stored, segment: $0, at: Date())
        }
    }

    // MARK: 结果成形

    /// 列表里的一条:不带密码与 Key,只说有没有存。
    static func summary(_ c: Credential) -> [String: Any] {
        var out: [String: Any] = ["id": c.id.uuidString, "name": c.displayName,
                                  "has_password": c.hasPassword, "has_key": c.hasKey]
        if !c.url.isEmpty { out["url"] = c.url }
        if !c.account.isEmpty { out["account"] = c.account }
        if !c.baseURL.isEmpty { out["base_url"] = c.baseURL }
        if !c.note.isEmpty { out["note"] = c.note }
        return out
    }

    private static func displayName(_ draft: CredentialDraft) -> String {
        var meta = Credential()
        meta.name = draft.name
        meta.url = draft.url
        meta.baseURL = draft.baseURL
        return meta.displayName
    }

    private static func declined(_ note: String) -> Outcome { ok(["status": "declined", "note": note]) }

    private static func timeout() -> Outcome {
        ok(["status": "timeout",
            "note": "卡片挂了 \(Int(cardTimeout / 60)) 分钟没人理,已经撤下。不要马上再弹;等用户回来再问。"])
    }

    private static func ok(_ obj: [String: Any]) -> Outcome {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return .fail("结果编码失败。") }
        return Outcome(ok: true, message: text)
    }

    /// 非空字符串(去首尾空白)
    private static func string(_ args: [String: Any], _ key: String) -> String? {
        (args[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}
