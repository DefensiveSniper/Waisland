import Foundation

/// 「设置 ▸ 凭证存储」里的一条凭证。这里只放能显示在列表上的信息;密码与 Key 存在钥匙串里
/// (`KeychainStore`,与模型 Key 同一个合并条目,不会多弹授权框),`hasPassword`、`hasKey` 记有没有存。
struct Credential: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var url = ""
    var account = ""
    var baseURL = ""
    var note = ""
    var hasPassword = false
    var hasKey = false
    var updatedAt = Date()

    /// 网址的域名(去掉 www.),没填网址就取 Base URL 的;都没填为空。
    var host: String { CredentialStore.host(of: url) ?? CredentialStore.host(of: baseURL) ?? "" }

    /// 存了哪几项(按列表上的信息判断,不读钥匙串)
    var filledFields: [CredentialField] {
        CredentialField.allCases.filter { field in
            switch field {
            case .url: return !url.isEmpty
            case .account: return !account.isEmpty
            case .password: return hasPassword
            case .baseURL: return !baseURL.isEmpty
            case .key: return hasKey
            }
        }
    }

    /// 没起名字时用域名,域名也没有就叫「未命名凭证」。
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        return host.isEmpty ? "未命名凭证" : host
    }
}

/// 凭证的五项内容。交给 WAI 时按这几项挑,原始值与工具参数里的写法一致。
enum CredentialField: String, CaseIterable, Codable, Sendable {
    case url, account, password
    case baseURL = "base_url"
    case key

    var label: String {
        switch self {
        case .url: return "网址"
        case .account: return "账号"
        case .password: return "密码"
        case .baseURL: return "Base URL"
        case .key: return "Key"
        }
    }

    var isSecret: Bool { self == .password || self == .key }
}

/// 一条凭证连同密码与 Key 的全部内容:卡片上新填的、要存的都是这个形状。
struct CredentialDraft: Codable, Equatable, Sendable {
    /// 更新已有的那条时是它的 id;新的一条为 nil。
    var id: UUID?
    var name = ""
    var url = ""
    var account = ""
    var password = ""
    var baseURL = ""
    var key = ""
    var note = ""

    func value(_ field: CredentialField) -> String {
        switch field {
        case .url: return url
        case .account: return account
        case .password: return password
        case .baseURL: return baseURL
        case .key: return key
        }
    }

    mutating func set(_ field: CredentialField, _ newValue: String) {
        switch field {
        case .url: url = newValue
        case .account: account = newValue
        case .password: password = newValue
        case .baseURL: baseURL = newValue
        case .key: key = newValue
        }
    }

    /// 五项里填了的那几项
    var filledFields: [CredentialField] {
        CredentialField.allCases.filter { !value($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

extension Notification.Name {
    /// 凭证增删改之后发出,设置页据此刷新。
    static let credentialsChanged = Notification.Name("waisland.credentialsChanged")
}

/// 凭证的读写。列表存在 UserDefaults(`SettingsKeys.credentials`),密码与 Key 按
/// `credential.<id>.password`、`credential.<id>.key` 存进钥匙串;先写钥匙串,写成了才改列表。
enum CredentialStore {
    static func load(_ defaults: UserDefaults = .standard) -> [Credential] {
        guard let data = defaults.data(forKey: SettingsKeys.credentials),
              let list = try? JSONDecoder().decode([Credential].self, from: data) else { return [] }
        return list
    }

    private static func write(_ list: [Credential], _ defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: SettingsKeys.credentials)
        NotificationCenter.default.post(name: .credentialsChanged, object: nil)
    }

    static func credential(id: UUID, _ defaults: UserDefaults = .standard) -> Credential? {
        load(defaults).first { $0.id == id }
    }

    static func password(id: UUID) -> String? { KeychainStore.get(account: passwordAccount(id)) }
    static func key(id: UUID) -> String? { KeychainStore.get(account: keyAccount(id)) }

    /// 读出一条凭证的全部内容(会读钥匙串)。
    static func draft(of c: Credential) -> CredentialDraft {
        CredentialDraft(id: c.id, name: c.name, url: c.url, account: c.account,
                        password: c.hasPassword ? password(id: c.id) ?? "" : "",
                        baseURL: c.baseURL, key: c.hasKey ? key(id: c.id) ?? "" : "", note: c.note)
    }

    /// 存一条(有 id 且在列表里就是改那条)。`password`、`key` 为 nil = 不动,空串 = 清掉。
    /// 钥匙串写不进去时整条不存,返回 nil。
    @discardableResult
    static func save(_ meta: Credential, password: String?, key: String?,
                     _ defaults: UserDefaults = .standard) -> Credential? {
        var c = meta
        c.name = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
        c.url = c.url.trimmingCharacters(in: .whitespacesAndNewlines)
        c.account = c.account.trimmingCharacters(in: .whitespacesAndNewlines)
        c.baseURL = c.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        c.note = c.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if let password {
            guard writeSecret(password, account: passwordAccount(c.id)) else { return nil }
            c.hasPassword = !password.isEmpty
        }
        if let key {
            let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard writeSecret(k, account: keyAccount(c.id)) else { return nil }
            c.hasKey = !k.isEmpty
        }
        c.updatedAt = Date()
        var list = load(defaults)
        if let i = list.firstIndex(where: { $0.id == c.id }) { list[i] = c } else { list.insert(c, at: 0) }
        write(list, defaults)
        return c
    }

    /// 按草稿存:有 id 且在列表里就改那条,否则新存一条。密码与 Key 只在和 `original`(编辑前读出的那份)
    /// 不一样时才写:钥匙串当时没读出来,框里是空的,原样保存也不会把已存的抹掉;用户清空了才删。
    @discardableResult
    static func save(_ draft: CredentialDraft, original: CredentialDraft?,
                     _ defaults: UserDefaults = .standard) -> Credential? {
        var meta = draft.id.flatMap { credential(id: $0, defaults) } ?? Credential()
        meta.name = draft.name
        meta.url = draft.url
        meta.account = draft.account
        meta.baseURL = draft.baseURL
        meta.note = draft.note
        let before = original ?? CredentialDraft()
        return save(meta, password: draft.password == before.password ? nil : draft.password,
                    key: draft.key == before.key ? nil : draft.key, defaults)
    }

    static func remove(id: UUID, _ defaults: UserDefaults = .standard) {
        KeychainStore.delete(account: passwordAccount(id))
        KeychainStore.delete(account: keyAccount(id))
        write(load(defaults).filter { $0.id != id }, defaults)
    }

    /// 按名称、网址、账号、Base URL、备注里包含查询词筛选(不分大小写);查询为空返回全部。
    static func filter(_ list: [Credential], query: String?) -> [Credential] {
        let q = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { c in
            [c.name, c.url, c.account, c.baseURL, c.note].contains { $0.lowercased().contains(q) }
        }
    }

    /// 和 `site` 配得上的程度:3 = 域名一致,2 = 子域名,1 = 名称对得上,0 = 不相干。
    static func matchScore(_ c: Credential, site: String?) -> Int {
        let raw = (site ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty else { return 0 }
        let wanted = host(of: raw) ?? raw
        var best = 0
        for candidate in [host(of: c.url), host(of: c.baseURL)].compactMap({ $0 }) {
            if candidate == wanted { return 3 }
            if candidate.hasSuffix("." + wanted) || wanted.hasSuffix("." + candidate) { best = max(best, 2) }
        }
        let name = c.name.lowercased()
        if !name.isEmpty, name.contains(raw) || raw.contains(name) { best = max(best, 1) }
        return best
    }

    /// 卡片上的排序:配得上的在前,同档里最近改过的在前。
    static func ranked(_ list: [Credential], site: String?) -> [Credential] {
        list.map { ($0, matchScore($0, site: site)) }
            .sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.0.updatedAt > b.0.updatedAt }
            .map(\.0)
    }

    /// 网址或裸域名的主机名(小写、去掉 www.);认不出主机名返回 nil。
    static func host(of text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URLComponents(string: withScheme)?.host, host.contains(".") || host == "localhost" else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func passwordAccount(_ id: UUID) -> String { "credential.\(id.uuidString).password" }
    private static func keyAccount(_ id: UUID) -> String { "credential.\(id.uuidString).key" }

    /// 空串 = 删掉这一项。
    private static func writeSecret(_ value: String, account: String) -> Bool {
        value.isEmpty ? KeychainStore.delete(account: account) : KeychainStore.set(value, account: account)
    }
}
