import Foundation

extension Notification.Name {
    /// 提供商列表或用途选择变了；设置页与岛上模型菜单收到即刷新。
    static let modelProvidersChanged = Notification.Name("wai.modelProvidersChanged")
}

/// 一家模型提供商：地址、协议、勾选进下拉的模型清单。Key 不进 JSON，按 id 存钥匙串。
struct ModelProvider: Codable, Identifiable, Equatable {
    /// 协议取这个值时按模型名选（`WireRouting.autoWire`）。
    static let autoWire = "auto"

    var id = UUID()
    var name: String
    var baseURL: String
    /// "auto" 或内核 wire_api：chat / responses / anthropic
    var wireApi: String
    /// 测试探出的网关兼容头（仅 Anthropic 协议用）
    var anthropicBeta: String?
    /// 获取到或手动添加的全部模型，保持原顺序
    var models: [String] = []
    /// 勾选进用途下拉与岛上菜单的模型
    var enabled: [String] = []
    /// 上次测试结论：nil 表示还没测过
    var lastTestOK: Bool?

    var enabledModels: [String] {
        let on = Set(enabled)
        return models.filter { on.contains($0) }
    }

    func resolvedWire(for model: String) -> String {
        wireApi == Self.autoWire ? WireRouting.autoWire(forModel: model) : wireApi
    }

    /// 列表副标题：主机名（本地网关带端口）。
    var host: String { Self.host(of: baseURL) }

    static func host(of url: String) -> String {
        guard let u = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = u.host else { return url }
        return u.port.map { "\(host):\($0)" } ?? host
    }

    static let googleOfficialHost = "generativelanguage.googleapis.com"

    static func isGoogleOfficialHost(_ url: String) -> Bool {
        URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased()
            == googleOfficialHost
    }

    /// 去首尾空白与尾斜杠；Google 官方域名统一收成 `/v1beta/openai`（兼容 `/v1beta`、`/v1beta/interactions`
    /// 等粘贴写法），其余网关尾部 `/v1beta` 收成 `/v1`。
    static func trimmedBase(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if isGoogleOfficialHost(s) {
            return "https://\(googleOfficialHost)/v1beta/openai"
        }
        if s.hasSuffix("/v1beta/interactions") {
            return String(s.dropLast("/v1beta/interactions".count)) + "/v1"
        }
        return s.hasSuffix("/v1beta") ? String(s.dropLast("/v1beta".count)) + "/v1" : s
    }

    /// 地址比较键：去空白与尾斜杠、小写。
    static func normalizedBase(_ url: String) -> String {
        trimmedBase(url).lowercased()
    }
}

/// 四个用途。每个用途存一对「提供商 id + 模型 id」；生图留空 = 未配置，后台摘要与蒸馏留空 = 跟随对话模型。
enum ModelRole: String, CaseIterable, Identifiable {
    case chat, image, summary, distill
    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat:    return "对话模型"
        case .image:   return "生图模型"
        case .summary: return "后台摘要模型"
        case .distill: return "蒸馏模型"
        }
    }

    var providerKey: String {
        switch self {
        case .chat:    return SettingsKeys.chatProviderID
        case .image:   return SettingsKeys.imageProviderID
        case .summary: return SettingsKeys.skysightProviderID
        case .distill: return SettingsKeys.distillProviderID
        }
    }

    var modelKey: String {
        switch self {
        case .chat:    return SettingsKeys.model
        case .image:   return SettingsKeys.imageModel
        case .summary: return SettingsKeys.skysightModel
        case .distill: return SettingsKeys.distillModel
        }
    }

    /// 推理强度只给后台两个用途；对话模型在岛上按会话选，生图模型无此档位。
    var effortKey: String? {
        switch self {
        case .chat, .image: return nil
        case .summary:      return SettingsKeys.skysightEffort
        case .distill:      return SettingsKeys.distillEffort
        }
    }

    var canFollowChat: Bool { self == .summary || self == .distill }
    var canClear: Bool { self == .image }
}

/// 提供商列表的持久化（UserDefaults 内 JSON）与 Key 读写。
enum ModelProviderStore {
    static let storeKey = "wai.modelProviders.v1"

    static func load(defaults: UserDefaults = .standard) -> [ModelProvider] {
        guard let data = defaults.data(forKey: storeKey) else { return [] }
        return (try? JSONDecoder().decode([ModelProvider].self, from: data)) ?? []
    }

    static func save(_ providers: [ModelProvider], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(providers) else { return }
        defaults.set(data, forKey: storeKey)
    }

    static func provider(id: UUID?, defaults: UserDefaults = .standard) -> ModelProvider? {
        guard let id else { return nil }
        return load(defaults: defaults).first { $0.id == id }
    }

    static func apiKey(for id: UUID) -> String { ProviderSecret.providerKey(id: id) ?? "" }

    /// 写入并回读核对。返回 false 表示钥匙串里存的不是这把(写失败或授权被拒)。
    @discardableResult
    static func setApiKey(_ key: String, for id: UUID) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if apiKey(for: id) != key { ProviderSecret.setProviderKey(key, id: id) }
        return apiKey(for: id) == key
    }

    /// 改一家并落盘、回写用途、广播。找不到 id 时什么都不做。
    static func update(_ provider: ModelProvider, defaults: UserDefaults = .standard) {
        var all = load(defaults: defaults)
        guard let i = all.firstIndex(where: { $0.id == provider.id }), all[i] != provider else { return }
        all[i] = provider
        save(all, defaults: defaults)
        ModelRoles.sync(defaults: defaults)
        notify()
    }

    static func add(_ provider: ModelProvider, apiKey: String, defaults: UserDefaults = .standard) {
        var all = load(defaults: defaults)
        all.append(provider)
        save(all, defaults: defaults)
        setApiKey(apiKey, for: provider.id)
        notify()
    }

    /// 删除一家：在用它的非对话用途清回默认（生图清空，后台用途改为跟随对话模型）。对话模型在用的那家由界面挡住。
    static func remove(id: UUID, defaults: UserDefaults = .standard) {
        save(load(defaults: defaults).filter { $0.id != id }, defaults: defaults)
        for role in ModelRole.allCases where role != .chat && ModelRoles.providerID(role, defaults: defaults) == id {
            ModelRoles.select(role, providerID: nil, model: "", defaults: defaults)
        }
        ProviderSecret.deleteProviderKey(id: id)
        ModelRoles.sync(defaults: defaults)
        notify()
    }

    static func notify() {
        NotificationCenter.default.post(name: .modelProvidersChanged, object: nil)
    }
}

/// 用途选择的读写，以及把选择回写成内核与后台工具一直在读的那套旧键。
enum ModelRoles {
    static func providerID(_ role: ModelRole, defaults: UserDefaults = .standard) -> UUID? {
        defaults.nonEmpty(role.providerKey).flatMap(UUID.init(uuidString:))
    }

    static func model(_ role: ModelRole, defaults: UserDefaults = .standard) -> String {
        defaults.nonEmpty(role.modelKey) ?? ""
    }

    /// 设置页改一个用途。providerID 为 nil = 跟随对话模型（仅后台用途）。
    static func select(_ role: ModelRole, providerID: UUID?, model: String,
                       defaults: UserDefaults = .standard) {
        defaults.set(providerID?.uuidString ?? "", forKey: role.providerKey)
        defaults.set(providerID == nil ? "" : model, forKey: role.modelKey)
        if let effortKey = role.effortKey,
           providerID == nil || !EffortCatalog.isValid(defaults.string(forKey: effortKey) ?? "") {
            defaults.set("", forKey: effortKey)   // 跟随或换模型后旧档位失配 → 回到默认
        }
        // 换对话模型时协议跟着新模型走；其它情形保留现有协议（可能是岛上手动选的）
        let chatWire = role == .chat
            ? ModelProviderStore.provider(id: providerID, defaults: defaults)?.resolvedWire(for: model) : nil
        sync(defaults: defaults, chatWire: chatWire)
        ModelProviderStore.notify()
    }

    /// 哪些用途正在用这家的这个模型（模型清单里据此锁住勾选框）。
    static func roles(using providerID: UUID, model: String? = nil,
                      defaults: UserDefaults = .standard) -> [ModelRole] {
        ModelRole.allCases.filter { role in
            self.providerID(role, defaults: defaults) == providerID
                && (model == nil || self.model(role, defaults: defaults) == model)
        }
    }

    /// 把三个用途解析成旧键。对话模型协议：传了 `chatWire` 用它；否则固定协议的提供商用它的协议，
    /// 「自动」的保留已存的协议，免得改别的设置时冲掉岛上手动选的协议。
    static func sync(defaults: UserDefaults = .standard, chatWire: String? = nil) {
        let providers = ModelProviderStore.load(defaults: defaults)
        func find(_ role: ModelRole) -> ModelProvider? {
            guard let id = providerID(role, defaults: defaults) else { return nil }
            return providers.first { $0.id == id }
        }

        if let p = find(.chat) {
            let model = model(.chat, defaults: defaults)
            let wire = chatWire ?? (p.wireApi == ModelProvider.autoWire
                ? defaults.nonEmpty(SettingsKeys.wireApi) ?? p.resolvedWire(for: model)
                : p.wireApi)
            setIfChanged(defaults, SettingsKeys.wireApi, wire)
            setIfChanged(defaults, SettingsKeys.baseURL, p.baseURL)
            setIfChanged(defaults, SettingsKeys.anthropicBeta, p.anthropicBeta ?? "")
        }

        project(find(.image), model: model(.image, defaults: defaults), defaults: defaults,
                base: SettingsKeys.imageBaseURL, wire: SettingsKeys.imageWireApi,
                beta: nil)
        project(find(.summary), model: model(.summary, defaults: defaults), defaults: defaults,
                base: SettingsKeys.skysightBaseURL, wire: SettingsKeys.skysightWireApi,
                beta: SettingsKeys.skysightAnthropicBeta)
        project(find(.distill), model: model(.distill, defaults: defaults), defaults: defaults,
                base: SettingsKeys.distillBaseURL, wire: SettingsKeys.distillWireApi,
                beta: SettingsKeys.distillAnthropicBeta)
        if find(.chat) != nil { ProviderSecret.dropRoleKeyCopies() }
        if defaults === UserDefaults.standard {
            Task { await SharedAppServerDaemon.restartAllIfEnvChanged() }
        }
    }

    /// 这个用途自己选的那一家的 Key;用途没选提供商(跟随对话模型)时为 nil。
    /// Key 只存在提供商那一份里，用的时候现取，不再复制给各用途。
    static func ownKey(_ role: ModelRole, defaults: UserDefaults = .standard) -> String? {
        guard let id = providerID(role, defaults: defaults),
              ModelProviderStore.provider(id: id, defaults: defaults) != nil else { return nil }
        return ModelProviderStore.apiKey(for: id)
    }

    /// 对话模型的 Key。还没迁移成提供商的老配置读旧主 Key。
    static func chatKey(defaults: UserDefaults = .standard) -> String? {
        ownKey(.chat, defaults: defaults) ?? ProviderSecret.apiKey()
    }

    /// 非对话用途：选了提供商就写全套；清空/跟随时移除旧键。
    private static func project(_ p: ModelProvider?, model: String, defaults: UserDefaults,
                                base: String, wire: String, beta: String?) {
        if let p, !model.isEmpty {
            let w = p.resolvedWire(for: model)
            setIfChanged(defaults, wire, w)
            setIfChanged(defaults, base, p.baseURL)
            if let beta { setIfChanged(defaults, beta, p.anthropicBeta ?? "") }
        } else {
            let keys = [base, wire] + (beta.map { [$0] } ?? [])
            for k in keys where defaults.object(forKey: k) != nil { defaults.removeObject(forKey: k) }
        }
    }

    private static func setIfChanged(_ defaults: UserDefaults, _ key: String, _ value: String) {
        if defaults.string(forKey: key) != value { defaults.set(value, forKey: key) }
    }
}

// MARK: - 首次启动迁移

/// 把旧版三块独立配置与已存预设折成提供商列表。同一地址且 Key 相同（或一方为空）合成一家。
enum ModelProviderMigration {
    struct Source {
        var baseURL: String
        var wireApi: String
        var apiKey: String
        var anthropicBeta: String?
        var models: [String]
        /// 这一份配置当时选中的模型（用于推断协议是否可以设成「自动」）
        var model: String
    }

    struct Result {
        var providers: [ModelProvider]
        var keys: [UUID: String]
        /// 每个用途指向的提供商；nil = 跟随对话模型
        var roles: [ModelRole: UUID]
    }

    static func run(defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: ModelProviderStore.storeKey) == nil else { return }
        let presets = ProviderPresetStore.load().map {
            let retired = $0.wireApi == GeminiWireRetirement.legacyWire
            return Source(baseURL: retired ? GeminiWireRetirement.chatBase($0.baseURL) : $0.baseURL,
                          wireApi: retired ? "chat" : $0.wireApi, apiKey: $0.apiKey,
                          anthropicBeta: $0.anthropicBeta, models: $0.model.isEmpty ? [] : [$0.model],
                          model: $0.model)
        }
        let result = build(defaults: defaults,
                           chatKey: ProviderSecret.apiKey() ?? "",
                           summaryKey: ProviderSecret.skysightApiKey() ?? "",
                           distillKey: ProviderSecret.distillApiKey() ?? "",
                           presets: presets)
        ModelProviderStore.save(result.providers, defaults: defaults)
        for (id, key) in result.keys where !key.isEmpty { ProviderSecret.setProviderKey(key, id: id) }
        for role in ModelRole.allCases {
            defaults.set(result.roles[role]?.uuidString ?? "", forKey: role.providerKey)
            if result.roles[role] == nil, role != .chat { defaults.set("", forKey: role.modelKey) }
        }
        ModelRoles.sync(defaults: defaults, chatWire: defaults.nonEmpty(SettingsKeys.wireApi))
        ModelProviderStore.notify()
    }

    /// 纯计算部分（不碰钥匙串），便于测试。
    static func build(defaults: UserDefaults, chatKey: String, summaryKey: String,
                      distillKey: String, presets: [Source]) -> Result {
        var providers: [ModelProvider] = []
        var keys: [UUID: String] = [:]
        var pairs: [UUID: [(wire: String, model: String)]] = [:]

        func fetched(_ key: String) -> [String] {
            (defaults.string(forKey: key) ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        }

        func absorb(_ s: Source) -> UUID {
            let norm = ModelProvider.normalizedBase(s.baseURL)
            if let i = providers.firstIndex(where: {
                ModelProvider.normalizedBase($0.baseURL) == norm
                    && (keys[$0.id, default: ""] == s.apiKey || keys[$0.id, default: ""].isEmpty || s.apiKey.isEmpty)
            }) {
                let id = providers[i].id
                if keys[id, default: ""].isEmpty { keys[id] = s.apiKey }
                for m in s.models + [s.model] where !m.isEmpty && !providers[i].models.contains(m) {
                    providers[i].models.append(m)
                }
                if providers[i].anthropicBeta == nil { providers[i].anthropicBeta = s.anthropicBeta }
                if !s.model.isEmpty { pairs[id, default: []].append((s.wireApi, s.model)) }
                return id
            }
            var name = ModelProvider.host(of: s.baseURL)
            if providers.contains(where: { $0.name == name }) { name += " \(providers.count + 1)" }
            var models: [String] = []
            for m in s.models + [s.model] where !m.isEmpty && !models.contains(m) { models.append(m) }
            let p = ModelProvider(name: name, baseURL: ModelProvider.trimmedBase(s.baseURL),
                                  wireApi: s.wireApi, anthropicBeta: s.anthropicBeta, models: models)
            providers.append(p)
            keys[p.id] = s.apiKey
            if !s.model.isEmpty { pairs[p.id, default: []].append((s.wireApi, s.model)) }
            return p.id
        }

        var roles: [ModelRole: UUID] = [:]
        roles[.chat] = absorb(Source(
            baseURL: defaults.nonEmpty(SettingsKeys.baseURL) ?? SettingsKeys.defaultBaseURL,
            wireApi: defaults.nonEmpty(SettingsKeys.wireApi) ?? SettingsKeys.defaultWireApi,
            apiKey: chatKey, anthropicBeta: defaults.nonEmpty(SettingsKeys.anthropicBeta),
            models: fetched(SettingsKeys.fetchedModels),
            model: defaults.nonEmpty(SettingsKeys.model) ?? SettingsKeys.defaultModel))

        // 旧版后台用途填了地址才独立；没填模型的那份当作跟随对话模型。
        let background: [(ModelRole, String, String, String, String, String)] = [
            (.summary, SettingsKeys.skysightBaseURL, SettingsKeys.skysightWireApi, SettingsKeys.skysightModel,
             SettingsKeys.skysightFetchedModels, summaryKey),
            (.distill, SettingsKeys.distillBaseURL, SettingsKeys.distillWireApi, SettingsKeys.distillModel,
             SettingsKeys.distillFetchedModels, distillKey),
        ]
        for (role, baseKey, wireKey, modelKey, fetchedKey, key) in background {
            guard let base = defaults.nonEmpty(baseKey) else { continue }
            let model = defaults.nonEmpty(modelKey) ?? ""
            let id = absorb(Source(baseURL: base, wireApi: defaults.nonEmpty(wireKey) ?? SettingsKeys.defaultWireApi,
                                   apiKey: key, anthropicBeta: nil, models: fetched(fetchedKey), model: model))
            if !model.isEmpty { roles[role] = id }
        }
        for preset in presets { _ = absorb(preset) }

        for i in providers.indices {
            providers[i].enabled = providers[i].models
            providers[i].wireApi = inferredWire(pairs[providers[i].id] ?? [], fallback: providers[i].wireApi)
        }
        return Result(providers: providers, keys: keys, roles: roles)
    }

    /// 每份配置的协议都与模型名推断一致 → 「自动」；否则沿用第一份的协议。
    static func inferredWire(_ pairs: [(wire: String, model: String)], fallback: String) -> String {
        guard let first = pairs.first else { return fallback }
        return pairs.allSatisfy({ $0.wire == WireRouting.autoWire(forModel: $0.model) })
            ? ModelProvider.autoWire : first.wire
    }
}

// MARK: - Gemini 原生协议下线

/// 内核已删掉 Gemini 原生协议，Gemini 改走 OpenAI 兼容的 Chat Completions。已存的 "gemini"
/// 原样下发会让内核起不来，所以每次启动先把它改成 chat，地址换到 OpenAI 兼容入口；没有旧值时什么都不写。
enum GeminiWireRetirement {
    static let legacyWire = "gemini"

    static func run(defaults: UserDefaults = .standard) {
        let roleKeys = [(SettingsKeys.wireApi, SettingsKeys.baseURL),
                        (SettingsKeys.imageWireApi, SettingsKeys.imageBaseURL),
                        (SettingsKeys.skysightWireApi, SettingsKeys.skysightBaseURL),
                        (SettingsKeys.distillWireApi, SettingsKeys.distillBaseURL)]
        for (wireKey, baseKey) in roleKeys where defaults.string(forKey: wireKey) == legacyWire {
            defaults.set("chat", forKey: wireKey)
            if let base = defaults.string(forKey: baseKey) { defaults.set(chatBase(base), forKey: baseKey) }
        }

        var providers = ModelProviderStore.load(defaults: defaults)
        var changed = false
        for i in providers.indices where providers[i].wireApi == legacyWire || isGoogle(providers[i].baseURL) {
            let wire = providers[i].wireApi == legacyWire ? "chat" : providers[i].wireApi
            let base = chatBase(providers[i].baseURL)
            guard wire != providers[i].wireApi || base != providers[i].baseURL else { continue }
            providers[i].wireApi = wire
            providers[i].baseURL = base
            changed = true
        }
        if changed { ModelProviderStore.save(providers, defaults: defaults) }
    }

    /// 原生入口 → OpenAI 兼容入口：Google 官方是 `/v1beta/openai`，网关是 `/v1`。
    static func chatBase(_ url: String) -> String {
        isGoogle(url) ? "https://\(ModelProvider.googleOfficialHost)/v1beta/openai" : ModelProvider.trimmedBase(url)
    }

    private static func isGoogle(_ url: String) -> Bool {
        ModelProvider.isGoogleOfficialHost(url)
    }
}
