import Foundation

/// 凭证卡要问的事:取用卡(挑一条交给 WAI)或保存卡(核对后存起来)。
/// 卡片走问答卡那一套(`UserInputRequest.credential` 非 nil 就画成凭证卡),排队、撤卡、
/// 等你处理的状态、首页「需要你」都不用另接;用户的决定按 `CredentialDecision` 编进答案字典回传。
struct CredentialPrompt: Sendable {
    enum Kind: Sendable { case request, save }

    let kind: Kind
    /// 卡片上那句说明,模型写的:要拿去做什么,或为什么要存(再弹一次时写着为什么又弹)。回执上也留着
    let purpose: String
    /// 取用卡:要用在哪个网站,配得上的凭证排在前面
    var site: String? = nil
    /// 取用卡:模型要的几项;空 = 选中那条存了的全部。
    /// 保存卡:模型点名的几项(传了空串的也算),没值的留空框让用户填
    var fields: [CredentialField] = []
    /// 取用卡:预先选中的那条
    var preselect: UUID? = nil
    /// 保存卡:预填的内容(有 id 就是更新那条)
    var draft: CredentialDraft? = nil

    /// 卡片标题,收起条、首页与通知共用
    var title: String { kind == .request ? "WAI 想用一条凭证" : "WAI 想存一条凭证" }

    /// 问答卡位上的占位问题:收起条摘要、首页「需要你」、系统通知都读第一题的题面。
    /// 答案不按它的 id 回传,通用问答卡画到它也只会当成拒绝。
    var placeholderQuestion: UserInputQuestion {
        UserInputQuestion(id: "credential.placeholder", header: title, question: purpose, isSecret: true, options: [])
    }

    /// 取用卡上默认勾选的几项:模型点名的且这条存了的;没点名就是这条存了的全部。
    func defaultFields(filled: [CredentialField]) -> [CredentialField] {
        fields.isEmpty ? filled : fields.filter(filled.contains)
    }

    /// 取用卡上列出来让用户勾的几项:模型点名的(没存的也列出来,画成灰的),没点名就是存了的全部。
    func offeredFields(filled: [CredentialField]) -> [CredentialField] {
        fields.isEmpty ? filled : CredentialField.allCases.filter(fields.contains)
    }
}

/// 用户在凭证卡上的决定。
enum CredentialDecision: Equatable, Sendable {
    /// 交出已存的那一条里勾选的几项
    case provide(id: UUID, fields: [CredentialField])
    /// 当场新填一条交出去;`store` = 同时存进凭证存储
    case provideNew(CredentialDraft, fields: [CredentialField], store: Bool)
    /// 保存卡上点了保存(内容是用户改过的)
    case save(CredentialDraft)
    /// 拒绝、不存,或卡被收走
    case decline

    private enum Key {
        static let action = "credential.action"
        static let id = "credential.id"
        static let fields = "credential.fields"
        static let draft = "credential.draft"
        static let store = "credential.store"
    }

    /// 编成问答卡的答案字典,经 `UserInputRequest.respond` 回传。
    var answers: [String: [String]] {
        switch self {
        case .provide(let id, let fields):
            return [Key.action: ["provide"], Key.id: [id.uuidString], Key.fields: fields.map(\.rawValue)]
        case .provideNew(let draft, let fields, let store):
            return [Key.action: ["provide_new"], Key.draft: [Self.encode(draft)],
                    Key.fields: fields.map(\.rawValue), Key.store: [store ? "1" : "0"]]
        case .save(let draft):
            return [Key.action: ["save"], Key.draft: [Self.encode(draft)]]
        case .decline:
            return [Key.action: ["decline"]]
        }
    }

    /// 从答案字典读回;空答(卡被收走、会话被停)和认不出的都算拒绝。
    init(answers: [String: [String]]) {
        let fields = (answers[Key.fields] ?? []).compactMap(CredentialField.init(rawValue:))
        let draft = answers[Key.draft]?.first.flatMap(Self.decode)
        switch answers[Key.action]?.first {
        case "provide"?:
            if let raw = answers[Key.id]?.first, let id = UUID(uuidString: raw), !fields.isEmpty {
                self = .provide(id: id, fields: fields)
            } else { self = .decline }
        case "provide_new"?:
            if let draft, !fields.isEmpty {
                self = .provideNew(draft, fields: fields, store: answers[Key.store]?.first == "1")
            } else { self = .decline }
        case "save"?:
            self = draft.map { .save($0) } ?? .decline
        default:
            self = .decline
        }
    }

    private static func encode(_ draft: CredentialDraft) -> String {
        (try? JSONEncoder().encode(draft)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private static func decode(_ text: String) -> CredentialDraft? {
        text.data(using: .utf8).flatMap { try? JSONDecoder().decode(CredentialDraft.self, from: $0) }
    }
}
