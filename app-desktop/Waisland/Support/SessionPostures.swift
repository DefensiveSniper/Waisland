import Foundation

/// 侧聊各自的模型姿态与权限档(threadId → 模型、推理强度、协议、提供商、权限档),存 UserDefaults。
/// 关掉的侧聊重新打开、应用重启后都按它接着用;主会话那份就是设置页的模板,不记在这里。
enum SessionPostures {
    private static let key = "sessionPostures"   // [threadId: [字段: 值]]

    /// 记下侧聊此刻的姿态与权限档;还没有线程(首轮前)时不记,首轮开始再记。
    @MainActor
    static func save(_ chat: ChatSession) {
        guard let threadID = chat.threadID, !threadID.isEmpty else { return }
        var all = stored()
        var entry = ["model": chat.posture.model, "effort": chat.posture.effort,
                     "wireApi": chat.posture.wireApi, "permission": chat.permissionMode.rawValue]
        if let pid = chat.posture.providerID { entry["providerID"] = pid.uuidString }
        guard all[threadID] != entry else { return }
        all[threadID] = entry
        UserDefaults.standard.set(all, forKey: key)
    }

    static func posture(thread threadID: String) -> ModelPosture? {
        guard let entry = stored()[threadID], let model = entry["model"], !model.isEmpty else { return nil }
        return ModelPosture(model: model, effort: entry["effort"] ?? "",
                            wireApi: entry["wireApi"] ?? SettingsKeys.defaultWireApi,
                            providerID: entry["providerID"].flatMap(UUID.init(uuidString:)))
    }

    static func permission(thread threadID: String) -> PermissionMode? {
        stored()[threadID]?["permission"].flatMap(PermissionMode.init(rawValue:))
    }

    static func remove(thread threadID: String) {
        var all = stored()
        guard all.removeValue(forKey: threadID) != nil else { return }
        UserDefaults.standard.set(all, forKey: key)
    }

    private static func stored() -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
    }
}
