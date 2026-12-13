import CryptoKit
import Foundation
import WaiMobileCore

/// 岛侧配对状态机：同时维护交互式配对槽（60 秒）与 Watch 零输入引导槽（12 分钟）。
@MainActor
final class MobileBridgePairing {
    static let shared = MobileBridgePairing(identity: .shared)

    static let interactiveWindow: TimeInterval = 60
    static let watchBootstrapWindow: TimeInterval = 12 * 60

    struct Slot {
        let code: String
        let allowedKind: BridgeDeviceKind?
        let issuedAt: Date
        let expiresAt: Date
    }

    private let identity: MobileBridgeIdentity
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private(set) var interactiveSlot: Slot?
    private(set) var watchBootstrapSlot: Slot?

    init(identity: MobileBridgeIdentity) {
        self.identity = identity
    }

    func activeInteractiveCode(now: Date = Date()) -> String? {
        guard let slot = interactiveSlot, now < slot.expiresAt else { return nil }
        return slot.code
    }

    func isInteractivePairing(now: Date = Date()) -> Bool {
        activeInteractiveCode(now: now) != nil
    }

    func beginInteractive(code: String? = nil, now: Date = Date()) -> String {
        let resolved = code.map(MobileBridgeCrypto.normalizePairingCode) ?? MobileBridgeCrypto.newPairingCode()
        interactiveSlot = Slot(
            code: resolved,
            allowedKind: nil,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(Self.interactiveWindow)
        )
        return resolved
    }

    func cancelInteractive() {
        interactiveSlot = nil
    }

    /// 方案 A：由已认证 iPhone 申请的 12 分钟一次性 Watch 引导码，只允许 `.watch` 消费。
    func issueWatchBootstrap(relayURL: String, code: String? = nil, now: Date = Date()) -> BridgeWatchBootstrapDTO {
        let resolved = code.map(MobileBridgeCrypto.normalizePairingCode) ?? MobileBridgeCrypto.newPairingCode()
        let expiresAt = now.addingTimeInterval(Self.watchBootstrapWindow)
        watchBootstrapSlot = Slot(
            code: resolved,
            allowedKind: .watch,
            issuedAt: now,
            expiresAt: expiresAt
        )
        return BridgeWatchBootstrapDTO(
            code: resolved,
            relayURL: relayURL,
            islandFingerprint: identity.fingerprint,
            issuedAtMs: Int64(now.timeIntervalSince1970 * 1000),
            expiresAtMs: Int64(expiresAt.timeIntervalSince1970 * 1000)
        )
    }

    func cancelWatchBootstrap() {
        watchBootstrapSlot = nil
    }

    /// 校验 pairHello 并登记设备；失败静默返回 nil，不向对端泄露配对码探测线索。
    func handlePairHello(
        deviceId: String,
        connId: String?,
        payloadBase64: String,
        now: Date = Date()
    ) -> (reply: RelayEnvelope, device: PairedDevice)? {
        guard !deviceId.isEmpty, let sealed = Data(base64Encoded: payloadBase64) else { return nil }

        let candidates: [(isWatchSlot: Bool, slot: Slot)] = [
            interactiveSlot.map { (false, $0) },
            watchBootstrapSlot.map { (true, $0) },
        ].compactMap { $0 }.filter { now < $0.slot.expiresAt }

        for (isWatchSlot, slot) in candidates {
            let pairingKey = MobileBridgeCrypto.pairingKey(code: slot.code)
            guard let plain = try? MobileBridgeCrypto.open(sealed, using: pairingKey),
                  let hello = try? decoder.decode(PairHelloBody.self, from: plain),
                  hello.deviceId == deviceId,
                  let peerRaw = Data(base64Encoded: hello.publicKey),
                  let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw)
            else { continue }

            if let allowedKind = slot.allowedKind, hello.deviceKind != allowedKind {
                continue
            }

            guard let staticKey = try? MobileBridgeCrypto.staticSessionKey(
                privateKey: identity.privateKey(),
                peerPublicKey: peerKey,
                deviceID: deviceId,
                code: slot.code
            ) else { continue }

            let device = PairedDevice(
                id: deviceId,
                name: hello.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (hello.deviceKind == .watch ? "Apple Watch" : "iPhone")
                    : hello.deviceName,
                kind: hello.deviceKind,
                publicKey: hello.publicKey,
                staticKey: staticKey.rawBytes.base64EncodedString(),
                pairedAt: now
            )
            identity.register(device)
            if isWatchSlot {
                watchBootstrapSlot = nil
            } else {
                interactiveSlot = nil
            }

            let ack = PairAckBody(
                deviceId: deviceId,
                publicKey: identity.publicKeyBase64,
                fingerprint: identity.fingerprint
            )
            guard let ackPlain = try? encoder.encode(ack),
                  let ackSealed = try? MobileBridgeCrypto.seal(ackPlain, using: pairingKey)
            else { return nil }

            return (
                reply: .pairAck(
                    targetDeviceId: deviceId,
                    connId: connId,
                    payload: ackSealed.base64EncodedString()
                ),
                device: device
            )
        }
        return nil
    }
}
