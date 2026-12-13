import Foundation

/// 询问卡 / 审批卡答完后留在会话里的回执:写明问了什么、答了什么,或允许 / 拒绝了什么。
/// 挂在那一轮的助手回复上,按 `segment` 内联在正文段之间(见 SegmentedReplyView)。
struct CardReceipt: Identifiable, Equatable, Sendable {
    /// 一个问题的问与答。
    struct Answer: Equatable, Sendable {
        let header: String
        let question: String
        /// 选中的选项名,或自己写的原文;敏感题是圆点。多选用顿号连接。
        let answer: String
        /// 选中选项的说明;自己写的回答没有。
        let detail: String?
        /// 没用给出的选项,自己写的
        let isCustom: Bool
        /// 全部选项名,展开时列出,选中的打勾
        let options: [String]
    }

    /// 凭证回执上的一项:字段名与值。密码一律是圆点;Key 只露前 5 位与后 4 位(见 `keyMask`)。
    struct CredentialItem: Equatable, Sendable {
        let label: String
        let value: String
        /// Key 用等宽字排,露出的头尾好对
        var monospaced = false
    }

    /// 凭证卡的结果:取用或保存。
    struct CredentialResult: Equatable, Sendable {
        let kind: CredentialPrompt.Kind
        /// 那条凭证的名字
        let name: String?
        /// 模型写在卡上的那句说明:拿去做什么、为什么要存;连着弹几张卡时靠它分清每张为什么弹
        var purpose: String? = nil
        /// 保存卡改的是已有的那一条
        var updated = false
        let items: [CredentialItem]
        /// 提供了 / 存下了
        let accepted: Bool
        /// 结果的补充:存不进钥匙串(没存下,或交出了但没存进凭证存储)
        var note: String? = nil
    }

    enum Body: Equatable, Sendable {
        case question([Answer])
        case approval(kind: ApprovalRequest.Kind, subject: String?, command: String,
                      cwd: String?, reason: String?, approved: Bool)
        case credential(CredentialResult)
        /// 不是卡的回执:内核把一条后台命令的结束报告交给了模型,回复里在交到的位置留一行起因
        case execReport(ExecReport)
    }

    let id: UUID
    let body: Body
    let at: Date?
    /// 答的时候这条回复已经写完几段正文:回执排在第这么多段之前、同段的步骤车道之后。
    let segment: Int

    static let secretMask = "••••••"

    /// 回执上的 Key:同设置里的 Key 输入框露前 5 位与后 4 位,中间固定 6 个 *(不透露长度);
    /// 不到 16 位的短 Key 露头尾就等于露了大半,整串遮住。
    static func keyMask(_ key: String) -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count >= 16 else { return String(repeating: "*", count: 6) }
        return "\(key.prefix(5))******\(key.suffix(4))"
    }
}

// MARK: - 生成(实时链与 rollout 重建共用同一套判定)

extension CardReceipt {
    /// 一道题的原始材料:题面、选项(名与说明)、是否敏感。
    struct QuestionSource: Sendable {
        let id: String
        let header: String
        let question: String
        let isSecret: Bool
        let options: [(label: String, description: String)]
    }

    /// 按题逐一配上答案。全部没答(空答 = 卡被收走)返回 nil —— 那不是用户的决定。
    static func question(_ questions: [QuestionSource], answers: [String: [String]],
                         segment: Int, at: Date?) -> CardReceipt? {
        let rows: [Answer] = questions.compactMap { q in
            let picked = (answers[q.id] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !picked.isEmpty else { return nil }
            let labels = q.options.map(\.label)
            let isCustom = picked.contains { !labels.contains($0) }
            let detail = isCustom || picked.count != 1 ? nil
                : q.options.first { $0.label == picked[0] }.map(\.description).flatMap { $0.isEmpty ? nil : $0 }
            return Answer(header: q.header, question: q.question,
                          answer: q.isSecret ? secretMask : picked.joined(separator: "、"),
                          detail: q.isSecret ? nil : detail,
                          isCustom: isCustom, options: labels)
        }
        guard !rows.isEmpty else { return nil }
        return CardReceipt(id: UUID(), body: .question(rows), at: at, segment: segment)
    }

    static func question(_ request: UserInputRequest, answers: [String: [String]],
                         segment: Int, at: Date?) -> CardReceipt? {
        // 凭证卡的答案里有密码与 Key 原文,绝不能当问答回执照抄;凭证回执由凭证工具按实际结果另记
        guard request.credential == nil else { return nil }
        let sources = request.questions.map {
            QuestionSource(id: $0.id, header: $0.header, question: $0.question, isSecret: $0.isSecret,
                           options: $0.options.map { ($0.label, $0.description) })
        }
        return question(sources, answers: answers, segment: segment, at: at)
    }

    /// 凭证卡的回执:交出或存下了哪几项。账号、网址照写,密码与 Key 只写圆点。工具办完才记,
    /// `stored` 为 false 表示要存却没存进钥匙串(保存卡 = 没存下;当场新填 = 照样交出了但没存)。
    static func credential(_ prompt: CredentialPrompt, decision: CredentialDecision, stored: Bool = true,
                           segment: Int, at: Date?) -> CardReceipt {
        let storeFailed = stored ? nil : "写进钥匙串失败，没有存进凭证存储。"
        func items(_ draft: CredentialDraft, _ fields: [CredentialField]) -> [CredentialItem] {
            fields.compactMap { field in
                let value = draft.value(field).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return nil }
                if field == .key { return CredentialItem(label: field.label, value: keyMask(value), monospaced: true) }
                return CredentialItem(label: field.label, value: field.isSecret ? secretMask : value)
            }
        }
        let trimmed = prompt.purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        let purpose = trimmed.isEmpty ? nil : trimmed
        let result: CredentialResult
        switch decision {
        case .provide(let id, let fields):
            let found = CredentialStore.credential(id: id)
            // 密码只写圆点,不为它去碰钥匙串;Key 要露头尾,读一次(刚交出时已读过,同一个合并条目不再弹框)
            var draft = CredentialDraft()
            draft.url = found?.url ?? ""
            draft.account = found?.account ?? ""
            draft.baseURL = found?.baseURL ?? ""
            draft.password = found?.hasPassword == true ? secretMask : ""
            draft.key = found?.hasKey == true ? CredentialStore.key(id: id) ?? "" : ""
            result = CredentialResult(kind: .request, name: found?.displayName, purpose: purpose,
                                      items: items(draft, fields), accepted: true)
        case .provideNew(let draft, let fields, _):
            result = CredentialResult(kind: .request, name: draft.name.isEmpty ? nil : draft.name, purpose: purpose,
                                      items: items(draft, fields), accepted: true, note: storeFailed)
        case .save(let draft):
            result = CredentialResult(kind: .save, name: draft.name.isEmpty ? nil : draft.name, purpose: purpose,
                                      updated: draft.id != nil, items: items(draft, CredentialField.allCases),
                                      accepted: stored, note: storeFailed)
        case .decline:
            result = CredentialResult(kind: prompt.kind, name: nil, purpose: purpose, items: [], accepted: false)
        }
        return CardReceipt(id: UUID(), body: .credential(result), at: at, segment: segment)
    }

    static func approval(_ request: ApprovalRequest, approved: Bool, segment: Int, at: Date?) -> CardReceipt {
        CardReceipt(id: UUID(),
                    body: .approval(kind: request.kind, subject: request.subject, command: request.command,
                                    cwd: request.cwd, reason: request.reason, approved: approved),
                    at: at, segment: segment)
    }

    /// rollout 里的 request_user_input:参数是 `{"questions":[…]}`,
    /// 输出是 `{"answers":{题 id:{"answers":[…]}}}`。
    static func question(arguments: [String: Any], output: String,
                         segment: Int, at: Date?) -> CardReceipt? {
        guard let list = arguments["questions"] as? [[String: Any]],
              let data = output.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byID = parsed["answers"] as? [String: Any] else { return nil }
        let sources = list.compactMap { q -> QuestionSource? in
            guard let id = q["id"] as? String else { return nil }
            let options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> (String, String)? in
                guard let label = o["label"] as? String else { return nil }
                return (label, (o["description"] as? String) ?? "")
            }
            return QuestionSource(id: id, header: (q["header"] as? String) ?? "",
                                  question: (q["question"] as? String) ?? "",
                                  isSecret: (q["isSecret"] as? Bool) ?? (q["is_secret"] as? Bool) ?? false,
                                  options: options)
        }
        var answers: [String: [String]] = [:]
        for (id, value) in byID {
            if let inner = value as? [String: Any], let list = inner["answers"] as? [String] { answers[id] = list }
            else if let list = value as? [String] { answers[id] = list }
        }
        return question(sources, answers: answers, segment: segment, at: at)
    }
}
