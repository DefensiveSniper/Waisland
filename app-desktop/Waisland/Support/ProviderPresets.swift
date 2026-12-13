import Foundation

/// 旧版设置页存下的一份 Provider 配置：Base URL / 协议 / API Key / 模型。
struct ProviderPreset: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var baseURL: String
    /// wai 内核 wire_api 取值："chat" / "responses" / "anthropic"（旧存档可能是已下线的 "gemini"）
    var wireApi: String
    var apiKey: String
    var model: String
    /// 协议探测发现的网关兼容头（optional：旧存档无此字段时解码为 nil）
    var anthropicBeta: String?

    /// 下拉菜单里的展示名：主机名（本地网关含端口），退化为完整 URL。
    var displayName: String {
        guard let url = URL(string: baseURL), let host = url.host else { return baseURL }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    /// 协议徽记（菜单里跟在展示名后面）。
    var wireBadge: String { WireRouting.label(wireApi) }
}

/// 旧版 Provider 预设（UserDefaults 内 JSON 数组）。Embedding 远程地址菜单从这里选，
/// 首次启动迁移把它们并进模型提供商。
enum ProviderPresetStore {
    private static let key = "wai.providerPresets.v1"

    /// 归一化 URL 作比较键：去首尾空白、去尾部斜杠、小写。
    static func normalize(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func load() -> [ProviderPreset] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        var presets = (try? JSONDecoder().decode([ProviderPreset].self, from: data)) ?? []
        var migrated = false
        for i in presets.indices {
            if !presets[i].apiKey.isEmpty {
                // 旧版把 Key 明文存进 JSON → 迁移进钥匙串,并标记重写以抹除明文。
                ProviderSecret.setPresetKey(presets[i].apiKey, id: presets[i].id)
                migrated = true
            } else if let k = ProviderSecret.presetKey(id: presets[i].id) {
                presets[i].apiKey = k   // 运行时从钥匙串回填(JSON 内始终不含明文)
            }
        }
        if migrated { persist(presets) }   // 重写:把明文从 JSON 抹掉
        return presets
    }

    /// 持久化:Key 写钥匙串(按 preset.id),JSON 仅存元数据(apiKey 字段落盘恒为空)。
    private static func persist(_ presets: [ProviderPreset]) {
        var meta = presets
        for i in meta.indices {
            if !meta[i].apiKey.isEmpty {
                ProviderSecret.setPresetKey(meta[i].apiKey, id: meta[i].id)
            }
            meta[i].apiKey = ""   // JSON 内绝不落明文
        }
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
