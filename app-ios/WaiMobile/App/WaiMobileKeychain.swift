import CryptoKit
import Foundation
import Security

struct PairedIslandProfile: Codable, Equatable, Sendable {
    let relayURL: String
    let islandFingerprint: String
    let staticKeyBase64: String
    let pairedAt: Date

    var staticKeyData: Data? { Data(base64Encoded: staticKeyBase64) }
}

/// iOS 侧钥匙串存储：持久化本机 deviceId、X25519 私钥与已配对的 Mac 凭证。
enum WaiMobileKeychain {
    // service 名来自构建配置 WAI_APP_KEYCHAIN_SERVICE
    private static let service = Bundle.main.object(forInfoDictionaryKey: "WAIKeychainService") as? String
        ?? "\(Bundle.main.bundleIdentifier ?? "waisland.mobile").v2"
    private static let deviceIDAccount = "device.id"
    private static let privateKeyAccount = "device.x25519"
    private static let profileAccount = "island.profile"

    static func deviceID() -> String {
        if let existing = readString(account: deviceIDAccount), !existing.isEmpty {
            return existing
        }
        let created = "iphone-\(UUID().uuidString.lowercased())"
        _ = writeString(created, account: deviceIDAccount)
        return created
    }

    static func identityPrivateKey() -> Curve25519.KeyAgreement.PrivateKey {
        if let stored = readData(account: privateKeyAccount),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: stored) {
            return key
        }
        let created = Curve25519.KeyAgreement.PrivateKey()
        _ = writeData(created.rawRepresentation, account: privateKeyAccount)
        return created
    }

    static func loadProfile() -> PairedIslandProfile? {
        guard let data = readData(account: profileAccount) else { return nil }
        return try? JSONDecoder().decode(PairedIslandProfile.self, from: data)
    }

    @discardableResult
    static func saveProfile(_ profile: PairedIslandProfile) -> Bool {
        guard let data = try? JSONEncoder().encode(profile) else { return false }
        return writeData(data, account: profileAccount)
    }

    static func clearProfile() {
        delete(account: profileAccount)
    }

    private static func readString(account: String) -> String? {
        readData(account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    private static func writeString(_ value: String, account: String) -> Bool {
        writeData(Data(value.utf8), account: account)
    }

    private static func readData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    private static func writeData(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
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
