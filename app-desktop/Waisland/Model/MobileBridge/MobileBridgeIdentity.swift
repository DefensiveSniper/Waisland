import CryptoKit
import Foundation
import WaiMobileCore

/// 已配对的移动端设备；长期 staticKey 随记录存于合并钥匙串，吊销即彻底销毁。
struct PairedDevice: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    let kind: BridgeDeviceKind
    let publicKey: String
    let staticKey: String
    let pairedAt: Date
}

protocol MobileBridgeSecretStore: AnyObject {
    func get(account: String) -> String?
    @discardableResult func set(_ value: String, account: String) -> Bool
    @discardableResult func delete(account: String) -> Bool
}

/// 默认走桌面端合并钥匙串（vault.v1），避免为移动端新增额外的钥匙串授权弹窗。
final class KeychainMobileBridgeSecretStore: MobileBridgeSecretStore {
    func get(account: String) -> String? { KeychainStore.get(account: account) }
    @discardableResult func set(_ value: String, account: String) -> Bool { KeychainStore.set(value, account: account) }
    @discardableResult func delete(account: String) -> Bool { KeychainStore.delete(account: account) }
}

/// 内存存储替身，供单测与无头自检使用，不触碰真实钥匙串。
final class InMemoryMobileBridgeSecretStore: MobileBridgeSecretStore {
    private var values: [String: String] = [:]
    func get(account: String) -> String? { values[account] }
    @discardableResult func set(_ value: String, account: String) -> Bool {
        values[account] = value
        return true
    }
    @discardableResult func delete(account: String) -> Bool {
        values.removeValue(forKey: account)
        return true
    }
}

/// 岛侧长期身份密钥与多设备配对台账。
@MainActor
final class MobileBridgeIdentity {
    static let shared = MobileBridgeIdentity(storage: KeychainMobileBridgeSecretStore())

    private static let identityAccount = "mobileBridge.v2.identity"
    private static let devicesAccount = "mobileBridge.v2.devices"

    private let storage: MobileBridgeSecretStore
    private var cachedKey: Curve25519.KeyAgreement.PrivateKey?

    init(storage: MobileBridgeSecretStore) {
        self.storage = storage
    }

    func privateKey() -> Curve25519.KeyAgreement.PrivateKey {
        if let cachedKey { return cachedKey }
        if let stored = storage.get(account: Self.identityAccount),
           let raw = Data(base64Encoded: stored),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            cachedKey = key
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        _ = storage.set(key.rawRepresentation.base64EncodedString(), account: Self.identityAccount)
        cachedKey = key
        return key
    }

    var publicKeyBase64: String {
        privateKey().publicKey.rawRepresentation.base64EncodedString()
    }

    var fingerprint: String {
        MobileBridgeCrypto.fingerprint(of: privateKey().publicKey)
    }

    func devices() -> [PairedDevice] {
        guard let json = storage.get(account: Self.devicesAccount),
              let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([PairedDevice].self, from: data)
        else { return [] }
        return list
    }

    func device(id: String) -> PairedDevice? {
        devices().first { $0.id == id }
    }

    func staticKey(for deviceID: String) -> SymmetricKey? {
        guard let device = device(id: deviceID),
              let raw = Data(base64Encoded: device.staticKey)
        else { return nil }
        return SymmetricKey(data: raw)
    }

    @discardableResult
    func register(_ device: PairedDevice) -> Bool {
        var list = devices().filter { $0.id != device.id && $0.publicKey != device.publicKey }
        list.append(device)
        return save(list)
    }

    @discardableResult
    func revoke(id: String) -> Bool {
        save(devices().filter { $0.id != id })
    }

    func reset() {
        cachedKey = nil
        _ = storage.delete(account: Self.identityAccount)
        _ = storage.delete(account: Self.devicesAccount)
    }

    private func save(_ list: [PairedDevice]) -> Bool {
        guard let data = try? JSONEncoder().encode(list),
              let json = String(data: data, encoding: .utf8)
        else { return false }
        return storage.set(json, account: Self.devicesAccount)
    }
}
