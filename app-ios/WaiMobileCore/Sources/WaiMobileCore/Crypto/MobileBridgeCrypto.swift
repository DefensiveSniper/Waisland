import CryptoKit
import Foundation
import Security

/// 移动端桥接 v2 密码学原语：X25519 协商 + HKDF-SHA256 + ChaCha20-Poly1305。
public enum MobileBridgeCrypto {
    /// 20 位无混淆 Base32 配对码（100-bit 熵），同时充当配对握手层的预共享密钥。
    public static let pairingCodeLength = 20
    private static let base32Alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    private static let pairingSalt = Data("waisland.mobile.pairing.v2".utf8)
    private static let staticSessionSalt = Data("waisland.mobile.session.v2".utf8)
    private static let liveSessionInfoPrefix = "waisland.mobile.live.v2|"

    public enum Direction: UInt8, Sendable {
        case island = 0
        case client = 1
    }

    public enum CryptoError: Error, Equatable, Sendable {
        case invalidCiphertext
        case invalidKeyMaterial
        case randomGenerationFailed(OSStatus)
    }

    /// 接收端防重放状态：要求同方向计数器严格递增，杜绝首包（counter == 0）重放。
    public struct ReplayGuard: Sendable, Equatable {
        public private(set) var nextExpectedCounter: UInt64 = 0

        public init() {}

        public mutating func accept(direction: UInt8, expected: Direction, counter: UInt64) -> Bool {
            guard direction == expected.rawValue, counter >= nextExpectedCounter else { return false }
            guard counter < UInt64.max else { return false }
            nextExpectedCounter = counter + 1
            return true
        }
    }

    public static func newPairingCode() -> String {
        var bytes = [UInt8](repeating: 0, count: pairingCodeLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return String(bytes.map { base32Alphabet[Int($0) % base32Alphabet.count] })
    }

    public static func formatPairingCode(_ code: String) -> String {
        let normalized = normalizePairingCode(code)
        return stride(from: 0, to: normalized.count, by: 5).map { offset in
            let start = normalized.index(normalized.startIndex, offsetBy: offset)
            let end = normalized.index(start, offsetBy: min(5, normalized.count - offset))
            return String(normalized[start..<end])
        }.joined(separator: "-")
    }

    public static func normalizePairingCode(_ input: String) -> String {
        String(input.uppercased().filter { base32Alphabet.contains($0) })
    }

    /// 由配对码派生握手保护密钥，隔离中转方对公钥交换的窃听与篡改。
    public static func pairingKey(code: String) -> SymmetricKey {
        let normalized = normalizePairingCode(code)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(normalized.utf8)),
            salt: pairingSalt,
            outputByteCount: 32
        )
    }

    /// 绑定设备 ID 与配对码的长期共享密钥，仅用于认证每次连接的临时密钥协商。
    public static func staticSessionKey(
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey,
        deviceID: String,
        code: String
    ) throws -> SymmetricKey {
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
        let normalized = normalizePairingCode(code)
        let info = Data("\(deviceID)|\(normalized)".utf8)
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: staticSessionSalt,
            sharedInfo: info,
            outputByteCount: 32
        )
    }

    /// 单次连接现协商的前向保密数据密钥；断线即弃，重连必须重新协商。
    public static func liveSessionKey(
        staticKey: SymmetricKey,
        ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey,
        peerEphemeralPublic: Curve25519.KeyAgreement.PublicKey,
        deviceID: String
    ) throws -> SymmetricKey {
        let shared = try ephemeralPrivate.sharedSecretFromKeyAgreement(with: peerEphemeralPublic)
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: staticKey.rawBytes,
            sharedInfo: Data("\(liveSessionInfoPrefix)\(deviceID)".utf8),
            outputByteCount: 32
        )
    }

    /// 中转历史缓存专用子密钥：与握手用的 staticKey 隔离；缓存无前向保密，只放会话标题与时间
    public static func historyCacheKey(staticKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: staticKey,
            salt: Data("waisland.mobile.history-cache.v1".utf8),
            info: Data("history-cache".utf8),
            outputByteCount: 32
        )
    }

    public static func ephemeralKeyPair() -> Curve25519.KeyAgreement.PrivateKey {
        Curve25519.KeyAgreement.PrivateKey()
    }

    public static func seal(_ plaintext: Data, using key: SymmetricKey) throws -> Data {
        try ChaChaPoly.seal(plaintext, using: key).combined
    }

    public static func open(_ ciphertext: Data, using key: SymmetricKey) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: ciphertext), using: key)
    }

    /// 方向化计数器 nonce（4B 方向 ‖ 8B 大端序号），避免同密钥下双端 nonce 碰撞。
    public static func nonceBytes(direction: Direction, counter: UInt64) -> Data {
        var data = Data([0, 0, 0, direction.rawValue])
        var bigEndian = counter.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    public static func seal(
        _ plaintext: Data,
        using key: SymmetricKey,
        direction: Direction,
        counter: UInt64
    ) throws -> Data {
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes(direction: direction, counter: counter))
        return try ChaChaPoly.seal(plaintext, using: key, nonce: nonce).combined
    }

    public static func openCounted(
        _ ciphertext: Data,
        using key: SymmetricKey
    ) throws -> (plaintext: Data, direction: UInt8, counter: UInt64) {
        guard ciphertext.count >= 28 else { throw CryptoError.invalidCiphertext }
        let plaintext = try open(ciphertext, using: key)
        let head = [UInt8](ciphertext.prefix(12))
        let counter = head[4...11].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return (plaintext, head[3], counter)
    }

    /// 人工核对用的公钥指纹：SHA-256 前 8 字节，4 组 4 位十六进制。
    public static func fingerprint(of publicKey: Curve25519.KeyAgreement.PublicKey) -> String {
        let digest = SHA256.hash(data: publicKey.rawRepresentation)
        return digest.prefix(8)
            .map { String(format: "%02X", $0) }
            .enumerated()
            .reduce(into: [String]()) { result, entry in
                if entry.offset % 2 == 0 {
                    result.append(entry.element)
                } else {
                    result[result.count - 1] += entry.element
                }
            }
            .joined(separator: " ")
    }

    // MARK: - 配对二维码 URI

    public struct PairingURI: Equatable, Sendable {
        public let relayURL: String
        public let code: String
        public let fingerprint: String

        public init(relayURL: String, code: String, fingerprint: String) {
            self.relayURL = relayURL
            self.code = MobileBridgeCrypto.normalizePairingCode(code)
            self.fingerprint = fingerprint
        }
    }

    public static func pairingURIString(relayURL: String, code: String, fingerprint: String) -> String? {
        var components = URLComponents()
        components.scheme = "waisland"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "relay", value: relayURL),
            URLQueryItem(name: "code", value: normalizePairingCode(code)),
            URLQueryItem(name: "fp", value: fingerprint),
        ]
        return components.string
    }

    public static func parsePairingURI(_ raw: String) -> PairingURI? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "waisland",
              components.host?.lowercased() == "pair",
              let items = components.queryItems
        else { return nil }
        let values = Dictionary(items.compactMap { item in
            item.value.map { (item.name, $0) }
        }, uniquingKeysWith: { _, latest in latest })
        guard let relay = values["relay"], !relay.isEmpty,
              let codeRaw = values["code"],
              let fp = values["fp"], !fp.isEmpty
        else { return nil }
        let code = normalizePairingCode(codeRaw)
        guard code.count == pairingCodeLength else { return nil }
        return PairingURI(relayURL: relay, code: code, fingerprint: fp)
    }
}

public extension SymmetricKey {
    var rawBytes: Data {
        withUnsafeBytes { Data($0) }
    }
}
