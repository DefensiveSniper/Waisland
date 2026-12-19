import Darwin
import Foundation
import Security

/// 机密治理(代码审查 2026-06-11 加固)。
///
/// 历史实现把 API Key 明文存在 UserDefaults(~/Library/Preferences 的 plist,
/// 任何同用户进程可读、明文进备份),并作为命令行参数传给子进程(ps 可见),
/// 还可能经 http:// 明文上网。本文件集中三道治理:
///   - `KeychainStore`:把机密放进钥匙串,而非明文 plist;
///   - `ProviderSecret`:provider API Key 的读写 + 旧明文一次性迁移;
///   - `NetworkPolicy`:非回环地址携带 Key 时强制 https,杜绝明文上网。

// MARK: - 钥匙串

/// 通用密码项的极简封装。对外仍是 account → 明文的键值接口,对内**全部机密只占一个钥匙串条目**。
///
/// 为什么要合并(2026-08-02):macOS 旧式钥匙串的授权 ACL 是**按条目**记录的。用**不受信任的自签名
/// 证书**签名时,ACL 钉的是写入那一刻二进制的 cdhash(实测:换受信任的 Apple 开发证书签名,ACL 才
/// 会钉在「签名者」上、可跨重编译存活)。于是每重新打包一次,全部条目的 ACL 一起失效,读一条弹一次
/// 「输入登录密码」:启动读 3 条弹 3 次,打开模型设置再读 5 条弹 5 次。
/// 本文件治标的两步(不改签名身份、不动 TCC 授权):
///   ① 8 条并成单条 `vault.v1`(JSON blob)+ 进程内缓存 → 每次启动最多只碰一次钥匙串;
///   ② 授权通过后立刻用当前构建重写该条目,把 ACL 重钉到这版二进制 → 同一构建后续启动零弹框。
/// 净效果:重新打包后弹 1 次,之后 0 次。要连那 1 次也消掉,需改用受信任证书签名(代价是 TCC 重授权)。
/// (更现代的数据保护钥匙串没有 ACL、永不弹框,但需 Apple 开发者证书 + 描述文件:自签名下
/// SecItemAdd 返回 -34018,硬加 keychain-access-groups entitlement 则进程被 AMFI 直接杀掉,故不走。)
enum KeychainStore {
    /// 跟随实际 bundle id(构建时由 waisland.env 决定);裸二进制无 bundle 时回退。
    private static let service = Bundle.main.bundleIdentifier ?? "com.example.waisland"
    /// 唯一的合并条目;旧的逐 account 条目一律视为待迁移的遗留项。
    private static let vaultAccount = "vault.v1"

    /// 离屏快照/无头场景跳过钥匙串。未签名的 debug 快照二进制去读签名版 app 写入的钥匙串项,
    /// 会弹系统授权框、离屏无人点 → 整个渲染卡死。置位此开关(SnapshotRenderer 启动时设)或设
    /// 环境变量 WAI_NO_KEYCHAIN,即让 get→nil、set/delete→no-op,绕开弹框。
    static var bypass = false
    private static var skipping: Bool {
        bypass || ProcessInfo.processInfo.environment["WAI_NO_KEYCHAIN"] != nil
    }

    /// 合并条目的内容。`migrated` 记录已尝试迁移过的旧 account:哪怕用户在授权框上点了「拒绝」,
    /// 也不再每次启动重试、反复弹框。
    private struct Vault: Codable {
        var secrets: [String: String] = [:]
        var migrated: [String] = []
    }

    // 进程内只读一次。ACL 弹框按「条目 × 每次访问」计,缓存住就等于把弹框次数压到 0~1 次。
    private static let lock = NSLock()
    private static var cache: Vault?
    /// 本次加载因用户拒绝授权而落空。此时缓存里是空 Vault,直接回写会抹掉盘上已有机密,
    /// 故写入前先补读一次(见 mutate)。
    private static var loadDenied = false

    /// 写入(value 为 nil/空 → 删除该项)。
    @discardableResult
    static func set(_ value: String?, account: String) -> Bool {
        if skipping { return false }
        guard let value, !value.isEmpty else { return delete(account: account) }
        return mutate { $0.secrets[account] = value }
    }

    /// 读取明文;不存在或失败返回 nil。
    static func get(account: String) -> String? {
        if skipping { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let s = loadLocked().secrets[account], !s.isEmpty else { return nil }
        return s
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        if skipping { return true }
        return mutate { $0.secrets.removeValue(forKey: account) }
    }

    // MARK: 合并条目的读写

    private static func mutate(_ body: (inout Vault) -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var vault = loadLocked()
        // 上次读被拒 → 缓存是空的,直接写会覆盖盘上机密。先再读一次(会弹框);仍读不到就照写,
        // 因为那些内容对本 app 本就不可读,而用户此刻正在明确保存新 Key。
        if loadDenied, let recovered = readVault() {
            vault = recovered
            loadDenied = false
        }
        body(&vault)
        guard writeVault(vault) else { return false }
        cache = vault
        loadDenied = false
        return true
    }

    /// 调用方须已持锁。先静默探一次:ACL 认当前构建就直接用(零弹框、零写入);不认才弹一次授权框,
    /// 读到后立刻重写、把 ACL 重钉到这版二进制,使同一构建后续启动不再弹。
    private static func loadLocked() -> Vault {
        if let cache { return cache }
        var vault: Vault
        switch probeVault() {
        case .found(let v):
            vault = v
        case .denied:
            if let v = readVault() {          // 这一次会弹授权框
                vault = v
                _ = writeVault(v)             // 重钉 ACL;删不掉的条目只原地改,放行过的构建已记进它的 partition 名单
            } else {
                vault = Vault()               // 用户拒绝:本次会话取不到 Key,但绝不覆盖已存内容
                loadDenied = true
            }
        case .missing:
            vault = Vault()
            // 首次运行:吸收旧的逐条项(每条弹一次,仅此一次)。**必须先落盘再删旧条目**,
            // 否则写失败时新旧两头皆空 = 机密全丢。
            let absorbed = migrateLegacy(into: &vault)
            if writeVault(vault) { purgeLegacy(absorbed) }
        }
        cache = vault
        return vault
    }

    private enum VaultProbe { case found(Vault), missing, denied }

    /// 关掉用户交互探一次:该弹框的情形直接变成错误码,绝不打扰用户。
    private static func probeVault() -> VaultProbe {
        var query = itemQuery(account: vaultAccount)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let st = withoutPrompts { SecItemCopyMatching(query as CFDictionary, &out) }
        if st == errSecItemNotFound { return .missing }
        guard st == errSecSuccess, let data = out as? Data else { return .denied }
        // 能读出来但解不开 = 内容损坏,按「不存在」重建,而不是当成没权限。
        guard let vault = try? JSONDecoder().decode(Vault.self, from: data) else { return .missing }
        return .found(vault)
    }

    private typealias SetUserInteractionFn = @convention(c) (DarwinBoolean) -> OSStatus
    private static let setUserInteractionAllowed: SetUserInteractionFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                              "SecKeychainSetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(sym, to: SetUserInteractionFn.self)
    }()

    /// 在禁止钥匙串弹授权框的状态下执行 body：旧式文件钥匙串的 ACL 弹框只能由此开关拦截。
    private static func withoutPrompts<T>(_ body: () -> T) -> T {
        _ = setUserInteractionAllowed?(false)
        defer { _ = setUserInteractionAllowed?(true) }
        return body()
    }

    private static func readVault() -> Vault? {
        guard let data = readItemData(account: vaultAccount) else { return nil }
        return try? JSONDecoder().decode(Vault.self, from: data)
    }

    private static func writeVault(_ vault: Vault) -> Bool {
        guard let data = try? JSONEncoder().encode(vault) else { return false }
        let base = itemQuery(account: vaultAccount)
        // 先原地改内容:条目 ACL 的 encrypt 一项对所有 app 开放,改内容不用删条目。删条目要 delete 授权,
        // 条目由更早的构建创建时当前构建拿不到(2026-11-16 实测 vault.v1 停在 11-04,之后每次删了重建都被拒、
        // 新建又撞同名,写入全部失败)。改不动(没有这条或被拒)才走老路:删了重建。
        let updated = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return true }
        SecItemDelete(base as CFDictionary)   // 先删后加:避免 duplicate,并用当前签名重建 ACL
        var add = base
        add[kSecValueData as String] = data
        // AfterFirstUnlock:开机解锁一次后台即可读(内核启动早于用户交互)。
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private static func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func readItemData(account: String) -> Data? {
        var query = itemQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    // MARK: 遗留逐条项的一次性迁移

    /// 把旧的逐 account 条目吸收进合并条目,返回**成功吸收**的 account(交由调用方在落盘后再删)。
    /// 枚举只取属性不取数据,不触发 ACL 授权 → 无遗留项时零弹框;有遗留项时逐条读明文各弹一次,
    /// 这是**最后一次**。无论读没读到都记入 `migrated`,免得读失败的条目每次启动都再弹一轮
    /// (真丢了就在设置里重填一次,比无限弹框强)。
    private static func migrateLegacy(into vault: inout Vault) -> [String] {
        let done = Set(vault.migrated)
        let pending = legacyAccounts().filter { !done.contains($0) }
        guard !pending.isEmpty else { return [] }
        var absorbed: [String] = []
        for account in pending {
            if let data = readItemData(account: account),
               let text = String(data: data, encoding: .utf8), !text.isEmpty {
                vault.secrets[account] = text
                absorbed.append(account)   // 读失败的不删,留在钥匙串里便于人工找回
            }
            vault.migrated.append(account)
        }
        return absorbed
    }

    private static func legacyAccounts() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items
            .compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0 != vaultAccount }
    }

    /// 删掉已迁移的旧条目。实测删除不需要 ACL 授权,这里仍关掉交互兜底:
    /// 万一被挡也只返回错误码,绝不在读明文之外再多弹一次框(删不掉也无妨,`migrated` 保证不重读)。
    private static func purgeLegacy(_ accounts: [String]) {
        withoutPrompts {
            for account in accounts {
                SecItemDelete(itemQuery(account: account) as CFDictionary)
            }
        }
    }
}

// MARK: - Provider API Key(钥匙串 + 旧明文迁移)

/// provider 主 Key 与各预设 Key 的存取入口。统一走钥匙串;首次读取时把遗留在
/// UserDefaults 里的明文 Key 迁移进钥匙串并抹除明文,对老用户无感。
enum ProviderSecret {
    private static let mainAccount = "provider.apiKey"

    static func apiKey() -> String? {
        if let k = KeychainStore.get(account: mainAccount), !k.isEmpty { return k }
        return migrateLegacyMainKey()
    }

    static func setApiKey(_ value: String) {
        KeychainStore.set(value, account: mainAccount)
        // 抹掉可能存在的旧明文(迁移后不再回写 UserDefaults)。
        UserDefaults.standard.removeObject(forKey: SettingsKeys.apiKey)
    }

    /// 预设 Key 以 preset.id 为 account,与预设元数据(URL/协议/模型)分离存储。
    static func presetKey(id: UUID) -> String? { KeychainStore.get(account: "preset.\(id.uuidString)") }
    static func setPresetKey(_ value: String, id: UUID) { KeychainStore.set(value, account: "preset.\(id.uuidString)") }

    /// 模型提供商的 Key,以提供商 id 为 account。
    static func providerKey(id: UUID) -> String? { KeychainStore.get(account: "modelProvider.\(id.uuidString)") }
    @discardableResult
    static func setProviderKey(_ value: String, id: UUID) -> Bool {
        KeychainStore.set(value, account: "modelProvider.\(id.uuidString)")
    }
    static func deleteProviderKey(id: UUID) { KeychainStore.delete(account: "modelProvider.\(id.uuidString)") }

    /// 后台「摘要模型」Provider 的独立 Key(与对话模型 Key 分开存)。
    private static let skysightAccount = "skysight.apiKey"
    static func skysightApiKey() -> String? { KeychainStore.get(account: skysightAccount) }

    /// 自进化「蒸馏模型」Provider 的独立 Key。留空则整块跟随对话模型(含其 Key)。
    private static let distillAccount = "distill.apiKey"
    static func distillApiKey() -> String? { KeychainStore.get(account: distillAccount) }

    /// 删掉旧版按用途复制出来的三份 Key。迁移成提供商后 Key 只存提供商那一份，
    /// 留着副本只会在改 Key 后跟真值对不上。没有副本时不碰钥匙串。
    static func dropRoleKeyCopies() {
        for account in [mainAccount, skysightAccount, distillAccount]
        where KeychainStore.get(account: account) != nil {
            KeychainStore.delete(account: account)
        }
    }

    /// 远程 embedding(OpenAI 兼容 /v1/embeddings)的 Key。
    private static let embedAccount = "embed.apiKey"
    static func embedApiKey() -> String? { KeychainStore.get(account: embedAccount) }
    static func setEmbedApiKey(_ value: String) { KeychainStore.set(value, account: embedAccount) }

    /// 联网搜索各 provider 的 Key(逐个独立存;经环境变量下发给内核,不进命令行参数)。
    static func webSearchApiKey(provider: String) -> String? {
        KeychainStore.get(account: "webSearch.\(provider).apiKey")
    }
    static func setWebSearchApiKey(_ value: String, provider: String) {
        KeychainStore.set(value, account: "webSearch.\(provider).apiKey")
    }

    /// 旧版把 Key 明文存在 UserDefaults(SettingsKeys.apiKey)。迁移到钥匙串后抹除。
    private static func migrateLegacyMainKey() -> String? {
        guard let legacy = UserDefaults.standard.nonEmpty(SettingsKeys.apiKey) else { return nil }
        KeychainStore.set(legacy, account: mainAccount)
        UserDefaults.standard.removeObject(forKey: SettingsKeys.apiKey)
        return legacy
    }
}

// MARK: - 传输安全

enum NetworkPolicy {
    static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// 本地网关绕过系统 HTTP 代理。每个调用方独立持有会话与超时设置。
    static func providerConfiguration(direct: Bool, requestTimeout: TimeInterval,
                                      resourceTimeout: TimeInterval? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        if direct {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
            ]
        }
        config.timeoutIntervalForRequest = requestTimeout
        if let resourceTimeout { config.timeoutIntervalForResource = resourceTimeout }
        return config
    }


    /// 非回环主机携带 API Key 时必须用 https,否则 Key 会明文上网。
    /// 返回 nil = 放行;非 nil = 应拒绝并展示给用户的原因。仅在请求确实带 Key 时调用。
    static func insecureKeyTransport(baseURL: String) -> String? {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased() else { return nil }  // URL 非法交由后续解析报错
        if scheme == "https" { return nil }
        if isLoopback(url) { return nil }
        let host = (url.host ?? "").lowercased()
        return "为保护 API Key,非本地地址必须使用 https(当前 \(scheme)://\(host))"
    }
}
