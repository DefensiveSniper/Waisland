import CryptoKit
import Foundation
import WaiMobileCore

@MainActor
protocol MobileBridgeTransport: AnyObject {
    var hasActiveLiveDevice: Bool { get }
    func broadcast(_ event: IslandEvent)
    func send(_ event: IslandEvent, to deviceId: String)
    func disconnectDevice(_ deviceId: String)
    func putHistoryCache(_ payload: String, for deviceId: String)
}

extension MobileBridgeTransport {
    var hasActiveLiveDevice: Bool { false }
    func putHistoryCache(_ payload: String, for deviceId: String) {}
}

/// 岛侧出站多设备加密传输层：单条 WSS 连接 relay，按 deviceId 隔离前向保密会话与防重放计数器。
@MainActor
final class MobileBridgeWebSocketTransport: MobileBridgeTransport {
    private struct DeviceSession {
        var liveKey: SymmetricKey
        var sendCounter: UInt64 = 0
        var replayGuard = MobileBridgeCrypto.ReplayGuard()
    }

    private static let maxRetryDelay: TimeInterval = 30
    private static let outboxLimit = 64
    private static let sessionResetCooldown: TimeInterval = 2

    let relayBaseURL: String
    private let socketURL: URL
    private let identity: MobileBridgeIdentity
    private let pairing: MobileBridgePairing
    private weak var hub: MobileBridgeHub?
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var task: URLSessionWebSocketTask?
    private var stopped = true
    private var retryDelay: TimeInterval = 1
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    private var deviceSessions: [String: DeviceSession] = [:]
    private var deviceOutboxes: [String: [IslandEvent]] = [:]
    private var lastSessionResetAt: [String: Date] = [:]

    private(set) var isConnected = false
    private(set) var onlineDeviceIDs: Set<String> = []

    var onStatusChange: (() -> Void)?
    var onDevicesChange: (() -> Void)?

    init?(
        relayBaseURL: String,
        identity: MobileBridgeIdentity,
        pairing: MobileBridgePairing,
        hub: MobileBridgeHub,
        session: URLSession = .shared
    ) {
        guard let url = Self.islandWebSocketURL(base: relayBaseURL) else { return nil }
        self.relayBaseURL = relayBaseURL
        self.socketURL = url
        self.identity = identity
        self.pairing = pairing
        self.hub = hub
        self.session = session
    }

    var liveDeviceIDs: Set<String> { Set(deviceSessions.keys) }
    var hasActiveLiveDevice: Bool { !onlineDeviceIDs.isEmpty && !deviceSessions.isEmpty }

    func connect() {
        stopped = false
        retryDelay = 1
        reconnectTask?.cancel()
        reconnectTask = nil
        openSocket()
    }

    func stop() {
        stopped = true
        isConnected = false
        onlineDeviceIDs.removeAll()
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTask?.cancel()
        pingTask = nil
        resetAllLiveSessions()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        onStatusChange?()
    }

    // MARK: - MobileBridgeTransport

    func broadcast(_ event: IslandEvent) {
        let pairedIDs = identity.devices().map(\.id)
        for deviceId in pairedIDs {
            send(event, to: deviceId)
        }
    }

    func send(_ event: IslandEvent, to deviceId: String) {
        guard identity.device(id: deviceId) != nil else { return }
        // 离线设备不堆积陈旧过程事件；重新握手后由 Mac 主动推权威快照与主会话历史。
        guard deviceSessions[deviceId] != nil else { return }
        deliver(event, to: deviceId)
    }

    func disconnectDevice(_ deviceId: String) {
        deviceSessions.removeValue(forKey: deviceId)
        deviceOutboxes.removeValue(forKey: deviceId)
        onlineDeviceIDs.remove(deviceId)
        onStatusChange?()
    }

    // MARK: - 连接与路由处理

    private func openSocket() {
        guard !stopped, task == nil else { return }
        let socket = session.webSocketTask(with: socketURL)
        task = socket
        socket.resume()
        receiveLoop(on: socket)
        startPingLoop(on: socket)
    }

    /// 定期发 WS ping 保活，防止边缘节点回收空闲长连接。
    private func startPingLoop(on socket: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, !Task.isCancelled, self.task === socket else { return }
                socket.sendPing { [weak self] error in
                    guard error != nil else { return }
                    Task { @MainActor in
                        guard let self, self.task === socket else { return }
                        self.scheduleReconnect()
                    }
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard !stopped, reconnectTask == nil else { return }
        pingTask?.cancel()
        pingTask = nil
        isConnected = false
        onlineDeviceIDs.removeAll()
        resetAllLiveSessions()
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        onStatusChange?()

        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.openSocket()
        }
    }

    private func receiveLoop(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === socket else { return }
                switch result {
                case .failure:
                    self.scheduleReconnect()
                case .success(let message):
                    if !self.isConnected {
                        self.isConnected = true
                        self.retryDelay = 1
                        self.onStatusChange?()
                    }
                    self.handle(message)
                    self.receiveLoop(on: socket)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data?
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let raw): data = raw
        @unknown default: data = nil
        }
        guard let data, let envelope = try? decoder.decode(RelayEnvelope.self, from: data) else { return }
        handleEnvelope(envelope)
    }

    /// 供连接回调与单测共用的协议信封入口。
    @discardableResult
    func handleEnvelope(_ envelope: RelayEnvelope) -> RelayEnvelope? {
        switch envelope {
        case .peerStatus(_, let devices):
            let next = Set(devices)
            for id in next where identity.device(id: id) != nil && deviceSessions[id] == nil {
                _ = emitSessionResetIfAllowed(for: id)
            }
            if onlineDeviceIDs != next {
                onlineDeviceIDs = next
                let offline = Set(deviceSessions.keys).subtracting(next)
                for id in offline { deviceSessions.removeValue(forKey: id) }
                onStatusChange?()
            }
            return nil

        case .pairHello(let deviceId, let connId, let payload):
            guard let result = pairing.handlePairHello(
                deviceId: deviceId, connId: connId, payloadBase64: payload
            ) else { return nil }
            deviceSessions.removeValue(forKey: deviceId)
            sendRawEnvelope(result.reply)
            onDevicesChange?()
            return result.reply

        case .sessionHello(let deviceId, let connId, let payload):
            return handleSessionHello(deviceId: deviceId, connId: connId, payloadBase64: payload)

        case .enc(let deviceId, _, let payload):
            guard let deviceId, let device = identity.device(id: deviceId) else { return nil }
            guard var session = deviceSessions[deviceId] else {
                return emitSessionResetIfAllowed(for: deviceId)
            }
            guard let sealed = Data(base64Encoded: payload),
                  let opened = try? MobileBridgeCrypto.openCounted(sealed, using: session.liveKey)
            else {
                deviceSessions.removeValue(forKey: deviceId)
                return emitSessionResetIfAllowed(for: deviceId)
            }
            guard session.replayGuard.accept(direction: opened.direction, expected: .client, counter: opened.counter) else {
                return nil
            }
            deviceSessions[deviceId] = session
            guard let command = try? decoder.decode(ClientCommand.self, from: opened.plaintext) else { return nil }
            hub?.handle(command, from: device)
            return nil

        case .pairAck, .sessionAck, .sessionReset, .historyCache:
            return nil
        }
    }

    private func handleSessionHello(deviceId: String, connId: String?, payloadBase64: String) -> RelayEnvelope? {
        guard let staticKey = identity.staticKey(for: deviceId),
              let sealed = Data(base64Encoded: payloadBase64),
              let plain = try? MobileBridgeCrypto.open(sealed, using: staticKey),
              let body = try? decoder.decode(SessionHelloBody.self, from: plain),
              let peerRaw = Data(base64Encoded: body.ephemeralPublicKey),
              let peerEphemeral = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw)
        else { return nil }

        let mine = MobileBridgeCrypto.ephemeralKeyPair()
        guard let liveKey = try? MobileBridgeCrypto.liveSessionKey(
            staticKey: staticKey,
            ephemeralPrivate: mine,
            peerEphemeralPublic: peerEphemeral,
            deviceID: deviceId
        ) else { return nil }

        deviceSessions[deviceId] = DeviceSession(liveKey: liveKey)
        deviceOutboxes.removeValue(forKey: deviceId)
        lastSessionResetAt.removeValue(forKey: deviceId)
        onlineDeviceIDs.insert(deviceId)

        let ack = SessionAckBody(
            ephemeralPublicKey: mine.publicKey.rawRepresentation.base64EncodedString(),
            handshakeId: body.handshakeId
        )
        guard let ackPlain = try? encoder.encode(ack),
              let ackSealed = try? MobileBridgeCrypto.seal(ackPlain, using: staticKey)
        else { return nil }

        let reply = RelayEnvelope.sessionAck(
            targetDeviceId: deviceId,
            connId: connId,
            payload: ackSealed.base64EncodedString()
        )
        sendRawEnvelope(reply)
        if let device = identity.device(id: deviceId) {
            hub?.sendInitialSync(to: device)
        }
        onStatusChange?()
        return reply
    }

    func putHistoryCache(_ payload: String, for deviceId: String) {
        sendRawEnvelope(.historyCache(targetDeviceId: deviceId, payload: payload))
    }

    private func flushOutbox(for deviceId: String) {
        guard deviceSessions[deviceId] != nil, let queued = deviceOutboxes.removeValue(forKey: deviceId) else { return }
        for event in queued { deliver(event, to: deviceId) }
    }

    private func deliver(_ event: IslandEvent, to deviceId: String) {
        guard var session = deviceSessions[deviceId],
              let plain = try? encoder.encode(event),
              let sealed = try? MobileBridgeCrypto.seal(
                  plain, using: session.liveKey, direction: .island, counter: session.sendCounter
              )
        else { return }
        session.sendCounter &+= 1
        deviceSessions[deviceId] = session
        sendRawEnvelope(.enc(
            deviceId: nil,
            targetDeviceId: deviceId,
            payload: sealed.base64EncodedString()
        ))
    }

    private func sendRawEnvelope(_ envelope: RelayEnvelope) {
        guard let task,
              let data = try? encoder.encode(envelope),
              let text = String(data: data, encoding: .utf8)
        else { return }
        task.send(.string(text)) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.scheduleReconnect() }
        }
    }

    private func emitSessionResetIfAllowed(for deviceId: String, now: Date = Date()) -> RelayEnvelope? {
        if let last = lastSessionResetAt[deviceId], now.timeIntervalSince(last) < Self.sessionResetCooldown {
            return nil
        }
        lastSessionResetAt[deviceId] = now
        let reset = RelayEnvelope.sessionReset(targetDeviceId: deviceId)
        sendRawEnvelope(reset)
        return reset
    }

    private func resetAllLiveSessions() {
        deviceSessions.removeAll()
        deviceOutboxes.removeAll()
        lastSessionResetAt.removeAll()
    }

    static func islandWebSocketURL(base: String) -> URL? {
        guard var components = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss"
        else { return nil }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "role" }
        items.append(URLQueryItem(name: "role", value: "island"))
        components.queryItems = items
        return components.url
    }
}
