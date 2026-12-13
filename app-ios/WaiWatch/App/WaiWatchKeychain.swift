import CryptoKit
import Foundation
import Security

/// Apple Watch 独立保存的直连配对档案（与 iPhone 隔离，拥有独立 staticKey 与设备身份）。
struct PairedWatchProfile: Codable, Equatable, Sendable {
    let relayURL: String
    let islandFingerprint: String
    let staticKeyBase64: String
    let pairedAt: Date

    var staticKeyData: Data? { Data(base64Encoded: staticKeyBase64) }
}

/// watchOS 侧本地钥匙串存储：托管 watch 设备 ID、Curve25519 私钥、直连档案与引导单调水位。
enum WaiWatchKeychain {
    // service 名来自构建配置 WAI_WATCH_KEYCHAIN_SERVICE
    private static let service = Bundle.main.object(forInfoDictionaryKey: "WAIKeychainService") as? String
        ?? Bundle.main.bundleIdentifier ?? "waisland.watch"
    private static let deviceIDAccount = "watch.device.id"
    private static let identityKeyAccount = "watch.identity.privateKey"
    private static let profileAccount = "watch.paired.profile"
    private static let bootstrapWatermarkKey = "wai.watch.bootstrap.lastIssuedAtMs"

    static func deviceID() -> String {
        if let data = read(account: deviceIDAccount),
           let existing = String(data: data, encoding: .utf8), !existing.isEmpty {
            return existing
        }
        let fresh = "watch-\(UUID().uuidString.lowercased())"
        _ = save(Data(fresh.utf8), account: deviceIDAccount)
        return fresh
    }

    static func identityPrivateKey() -> Curve25519.KeyAgreement.PrivateKey {
        if let data = read(account: identityKeyAccount),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return key
        }
        let fresh = Curve25519.KeyAgreement.PrivateKey()
        _ = save(fresh.rawRepresentation, account: identityKeyAccount)
        return fresh
    }

    static func loadProfile() -> PairedWatchProfile? {
        guard let data = read(account: profileAccount) else { return nil }
        return try? JSONDecoder().decode(PairedWatchProfile.self, from: data)
    }

    @discardableResult
    static func saveProfile(_ profile: PairedWatchProfile) -> Bool {
        guard let data = try? JSONEncoder().encode(profile) else { return false }
        return save(data, account: profileAccount)
    }

    static func clearProfile() {
        delete(account: profileAccount)
    }

    static func loadBootstrapWatermark() -> Int64 {
        (UserDefaults.standard.object(forKey: bootstrapWatermarkKey) as? NSNumber)?.int64Value ?? 0
    }

    static func saveBootstrapWatermark(_ issuedAtMs: Int64) {
        UserDefaults.standard.set(NSNumber(value: issuedAtMs), forKey: bootstrapWatermarkKey)
    }

    private static func read(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    private static func save(_ data: Data, account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if updated == errSecSuccess { return true }
        var insert = base
        insert.merge(attrs) { _, new in new }
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
