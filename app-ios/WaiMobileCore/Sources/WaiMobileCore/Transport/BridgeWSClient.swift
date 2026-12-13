import CryptoKit
import Foundation

/// 客户端侧 E2EE 传输层：iOS 默认走 WebSocket，watchOS 真机走标准 HTTPS 长轮询以遵守 TN3135 网络约束。
@MainActor
public final class BridgeWSClient {
    public enum TransportMode: Equatable, Sendable {
        case webSocket
        case httpLongPoll
    }

    public enum HTTPEndpoint: String, Sendable {
        case send
        case poll
        case close
    }

    public enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case pairing
        case handshaking
        case live(islandOnline: Bool)
    }

    public struct PairResult: Equatable, Sendable {
        public let deviceId: String
        public let islandPublicKey: String
        public let islandFingerprint: String
        public let staticKey: Data
    }

    public enum PairError: Error, Equatable, Sendable {
        case invalidRelayURL
        case invalidPairingCode
        case fingerprintMismatch(expected: String, actual: String)
        case transportClosed
        case handshakeFailed
    }

    public private(set) var state: ConnectionState = .disconnected
    public private(set) var islandOnline = false
    public private(set) var lastTransportError: String?

    public var onStateChange: ((ConnectionState) -> Void)?
    public var onEvent: ((IslandEvent) -> Void)?
    /// 中转预存的历史首页，验签解密后交给上层；可能比 Mac 实时下发的旧
    public var onHistoryCache: ((BridgeHistoryCache) -> Void)?

    private static let maxRetryDelay: TimeInterval = 30
    private static let outboxLimit = 64
    private static let httpPollWaitMs = 20_000
    private static let httpHandshakeWaitMs = 4_500
    private static let pairTimeoutSeconds: UInt64 = 15

    private struct HTTPSendItem {
        let data: Data
        let waitMs: Int?
        let startPollAfter: Bool
    }

    private struct HTTPSendResponse: Decodable, Sendable {
        let ok: Bool?
        let connId: String?
        let delivered: Int?
        let envelopes: [String]?
    }

    private let deviceId: String
    private let deviceKind: BridgeDeviceKind
    private let session: URLSession
    private let transportMode: TransportMode
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var relayBaseURL: String?
    private var staticKey: SymmetricKey?
    private var liveKey: SymmetricKey?
    private var ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey?
    private var activeHandshakeID: String?
    private var sendCounter: UInt64 = 0
    private var replayGuard = MobileBridgeCrypto.ReplayGuard()

    private var task: URLSessionWebSocketTask?
    private var httpConnID: String?
    private var httpPollTask: Task<Void, Never>?
    private var httpSendPumpTask: Task<Void, Never>?
    private var httpSendQueue: [HTTPSendItem] = []
    private var deferHelloDuringBatch = false
    private var pendingDeferredHello = false
    private var hasReceivedSnapshotInCurrentSession = false
    private var stopped = true
    private var retryDelay: TimeInterval = 1
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var pairTimeoutTask: Task<Void, Never>?
    private var outbox: [ClientCommand] = []

    private var pendingPair: (
        code: String,
        expectedFingerprint: String?,
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        continuation: CheckedContinuation<PairResult, Error>
    )?

    public init(
        deviceId: String,
        deviceKind: BridgeDeviceKind,
        session: URLSession = .shared,
        transportMode: TransportMode = .webSocket
    ) {
        self.deviceId = deviceId
        self.deviceKind = deviceKind
        self.session = session
        self.transportMode = transportMode
    }

    /// 执行一次配对握手并返回绑定本设备的长期 staticKey；成功后由调用方存入 Keychain。
    public func pair(
        relayURL: String,
        code: String,
        expectedFingerprint: String?,
        deviceName: String,
        privateKey: Curve25519.KeyAgreement.PrivateKey
    ) async throws -> PairResult {
        let normalized = MobileBridgeCrypto.normalizePairingCode(code)
        guard normalized.count == MobileBridgeCrypto.pairingCodeLength else {
            throw PairError.invalidPairingCode
        }
        let validatedWSURL: URL?
        switch transportMode {
        case .webSocket:
            guard let wsURL = Self.clientWebSocketURL(base: relayURL, deviceId: deviceId) else {
                throw PairError.invalidRelayURL
            }
            validatedWSURL = wsURL
        case .httpLongPoll:
            guard Self.clientHTTPURL(base: relayURL, endpoint: .send, deviceId: deviceId, connId: "h-check") != nil else {
                throw PairError.invalidRelayURL
            }
            validatedWSURL = nil
        }

        disconnect()
        stopped = false
        lastTransportError = nil
        relayBaseURL = relayURL
        updateState(.pairing)

        return try await withCheckedThrowingContinuation { continuation in
            pendingPair = (normalized, expectedFingerprint, privateKey, continuation)
            startPairTimeout()

            switch transportMode {
            case .webSocket:
                guard let wsURL = validatedWSURL else {
                    finishPendingPair(with: .failure(PairError.invalidRelayURL))
                    return
                }
                let socket = session.webSocketTask(with: wsURL)
                task = socket
                socket.resume()
                receiveLoop(on: socket)
            case .httpLongPoll:
                let connID = Self.newHTTPConnID()
                httpConnID = connID
            }

            let body = PairHelloBody(
                deviceId: deviceId,
                deviceName: deviceName,
                deviceKind: deviceKind,
                publicKey: privateKey.publicKey.rawRepresentation.base64EncodedString()
            )
            let pairingKey = MobileBridgeCrypto.pairingKey(code: normalized)
            guard let plain = try? encoder.encode(body),
                  let sealed = try? MobileBridgeCrypto.seal(plain, using: pairingKey)
            else {
                finishPendingPair(with: .failure(PairError.handshakeFailed))
                return
            }
            sendEnvelope(.pairHello(
                deviceId: deviceId,
                connId: nil,
                payload: sealed.base64EncodedString()
            ))
        }
    }

    public func connect(relayURL: String, staticKeyData: Data) {
        relayBaseURL = relayURL
        staticKey = SymmetricKey(data: staticKeyData)
        stopped = false
        lastTransportError = nil
        retryDelay = 1
        reconnectTask?.cancel()
        reconnectTask = nil
        openConnection()
    }

    public func disconnect() {
        stopped = true
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTask?.cancel()
        pingTask = nil
        pairTimeoutTask?.cancel()
        pairTimeoutTask = nil
        resetLiveSession()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        teardownHTTPTransport(notifyClose: true)
        islandOnline = false
        finishPendingPair(with: .failure(PairError.transportClosed))
        updateState(.disconnected)
    }

    /// 主动探测当前连接活性，若后台挂起导致底层套接字静默失效则立即触发重连。
    public func probeConnection() {
        guard !stopped, staticKey != nil, pendingPair == nil else { return }
        switch transportMode {
        case .webSocket:
            guard let socket = task else {
                reconnectTask?.cancel()
                reconnectTask = nil
                retryDelay = 1
                openConnection()
                return
            }
            socket.sendPing { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor in
                    guard let self, self.task === socket else { return }
                    self.scheduleReconnect()
                }
            }
        case .httpLongPoll:
            if httpConnID == nil {
                reconnectTask?.cancel()
                reconnectTask = nil
                retryDelay = 1
                openConnection()
            } else if httpPollTask == nil && httpSendPumpTask == nil {
                startHTTPPollLoop(connID: httpConnID!)
            } else if liveKey == nil && ephemeralPrivate == nil && islandOnline {
                initiateSessionHandshake()
            }
        }
    }

    public func send(_ command: ClientCommand) {
        guard staticKey != nil else { return }
        guard liveKey != nil else {
            outbox.append(command)
            if outbox.count > Self.outboxLimit { outbox.removeFirst() }
            return
        }
        deliver(command)
    }

    // MARK: - 内部连接与握手

    private func openConnection() {
        guard !stopped, let relayBaseURL else { return }
        switch transportMode {
        case .webSocket:
            guard task == nil, let wsURL = Self.clientWebSocketURL(base: relayBaseURL, deviceId: deviceId) else { return }
            updateState(.connecting)
            let socket = session.webSocketTask(with: wsURL)
            task = socket
            socket.resume()
            receiveLoop(on: socket)
            startPingLoop(on: socket)
            initiateSessionHandshake()
        case .httpLongPoll:
            guard httpConnID == nil else { return }
            let connID = Self.newHTTPConnID()
            httpConnID = connID
            updateState(.connecting)
            // 握手包经 POST /http/send?waitMs 同步带回 sessionAck 与初始快照，完成后再启动长轮询。
            initiateSessionHandshake()
        }
    }

    private func startPairTimeout() {
        pairTimeoutTask?.cancel()
        pairTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.pairTimeoutSeconds * 1_000_000_000)
            guard let self, !Task.isCancelled, self.pendingPair != nil else { return }
            self.lastTransportError = "等待 Mac 响应超时"
            self.finishPendingPair(with: .failure(PairError.transportClosed))
            self.disconnect()
        }
    }

    /// 定期发送 WS ping 保活，防止边缘 CDN 或反代提前掐断空闲连接。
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

    private func initiateSessionHandshake() {
        guard let staticKey else { return }
        let mine = MobileBridgeCrypto.ephemeralKeyPair()
        let handshakeID = UUID().uuidString
        ephemeralPrivate = mine
        activeHandshakeID = handshakeID
        liveKey = nil
        sendCounter = 0
        replayGuard = MobileBridgeCrypto.ReplayGuard()
        updateState(.handshaking)

        let body = SessionHelloBody(
            ephemeralPublicKey: mine.publicKey.rawRepresentation.base64EncodedString(),
            handshakeId: handshakeID
        )
        guard let plain = try? encoder.encode(body),
              let sealed = try? MobileBridgeCrypto.seal(plain, using: staticKey)
        else { return }
        sendEnvelope(.sessionHello(
            deviceId: deviceId,
            connId: nil,
            payload: sealed.base64EncodedString()
        ))
    }

    private struct HTTPPollResponse: Decodable, Sendable {
        let connId: String?
        let envelopes: [String]
    }

    private func receiveLoop(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === socket else { return }
                switch result {
                case .failure(let error):
                    self.handleTransportFailure(Self.describeTransportError(error))
                case .success(let message):
                    self.handle(message)
                    self.receiveLoop(on: socket)
                }
            }
        }
    }

    private func startHTTPPollLoop(connID: String) {
        httpPollTask?.cancel()
        httpPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped, self.httpConnID == connID,
                      let relayBaseURL = self.relayBaseURL,
                      let pollURL = Self.clientHTTPURL(
                          base: relayBaseURL,
                          endpoint: .poll,
                          deviceId: self.deviceId,
                          connId: connID,
                          waitMs: Self.httpPollWaitMs
                      )
                else { return }

                var request = URLRequest(url: pollURL)
                request.httpMethod = "GET"
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                request.timeoutInterval = 30

                do {
                    let (data, response) = try await self.session.data(for: request)
                    guard !Task.isCancelled, !self.stopped, self.httpConnID == connID else { return }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        self.handleTransportFailure("HTTP \(http.statusCode)")
                        return
                    }
                    let decoded = try self.decoder.decode(HTTPPollResponse.self, from: data)
                    self.retryDelay = 1
                    self.processHTTPBatch(decoded.envelopes, connID: connID)
                } catch {
                    guard !Task.isCancelled, !self.stopped, self.httpConnID == connID else { return }
                    self.handleTransportFailure(Self.describeTransportError(error))
                    return
                }
            }
        }
    }

    // 按 FIFO 串行发送 HTTP 上行包，保证 E2EE 递增计数器严格按序抵达 Mac。
    private func pumpHTTPSendQueue(connID: String) {
        guard httpSendPumpTask == nil else { return }
        httpSendPumpTask = Task { @MainActor [weak self] in
            defer { self?.httpSendPumpTask = nil }
            while !Task.isCancelled {
                guard let self, !self.stopped, self.httpConnID == connID else { return }
                guard !self.httpSendQueue.isEmpty else { return }
                let item = self.httpSendQueue.removeFirst()
                guard let relayBaseURL = self.relayBaseURL,
                      let sendURL = Self.clientHTTPURL(
                          base: relayBaseURL,
                          endpoint: .send,
                          deviceId: self.deviceId,
                          connId: connID,
                          waitMs: item.waitMs
                      )
                else { return }

                var request = URLRequest(url: sendURL)
                request.httpMethod = "POST"
                request.httpBody = item.data
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                request.timeoutInterval = item.waitMs != nil ? 18 : 15

                do {
                    let (data, response) = try await self.session.data(for: request)
                    guard !Task.isCancelled, !self.stopped, self.httpConnID == connID else { return }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        self.handleTransportFailure("HTTP \(http.statusCode)")
                        return
                    }
                    if let decoded = try? self.decoder.decode(HTTPSendResponse.self, from: data),
                       let envelopes = decoded.envelopes, !envelopes.isEmpty {
                        self.retryDelay = 1
                        self.processHTTPBatch(envelopes, connID: connID)
                    }
                    if item.startPollAfter, !self.stopped, self.httpConnID == connID, self.httpPollTask == nil {
                        self.startHTTPPollLoop(connID: connID)
                    }
                } catch {
                    guard !Task.isCancelled, !self.stopped, self.httpConnID == connID else { return }
                    self.handleTransportFailure(Self.describeTransportError(error))
                    return
                }
            }
        }
    }

    private func processHTTPBatch(_ envelopes: [String], connID: String) {
        deferHelloDuringBatch = true
        for raw in envelopes {
            guard httpConnID == connID, !stopped else { break }
            handle(envelopeData: Data(raw.utf8))
        }
        deferHelloDuringBatch = false
        if pendingDeferredHello {
            pendingDeferredHello = false
            guard !stopped, httpConnID == connID, liveKey != nil else { return }
            if !hasReceivedSnapshotInCurrentSession {
                deliver(.hello(clientVersion: "2.0", deviceKind: deviceKind, capabilities: ["needsYou", "tickets", "watchBootstrap"]))
            }
            flushOutbox()
        }
    }

    private func teardownHTTPTransport(notifyClose: Bool) {
        httpPollTask?.cancel()
        httpPollTask = nil
        httpSendPumpTask?.cancel()
        httpSendPumpTask = nil
        httpSendQueue.removeAll()

        guard let connID = httpConnID else { return }
        httpConnID = nil
        guard notifyClose,
              let relayBaseURL,
              let closeURL = Self.clientHTTPURL(base: relayBaseURL, endpoint: .close, deviceId: deviceId, connId: connID)
        else { return }

        let session = self.session
        Task.detached {
            var request = URLRequest(url: closeURL)
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.timeoutInterval = 5
            _ = try? await session.data(for: request)
        }
    }

    private func handleTransportFailure(_ reason: String) {
        lastTransportError = reason
        if pendingPair != nil {
            finishPendingPair(with: .failure(PairError.transportClosed))
            disconnect()
        } else {
            scheduleReconnect()
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data?
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let raw): data = raw
        @unknown default: data = nil
        }
        guard let data else { return }
        handle(envelopeData: data)
    }

    private func handle(envelopeData data: Data) {
        guard let envelope = try? decoder.decode(RelayEnvelope.self, from: data) else { return }

        switch envelope {
        case .peerStatus(let online, _):
            islandOnline = online
            if !online {
                // 岛断线后会销毁前向保密会话密钥，客户端必须同步清掉旧 liveKey。
                resetLiveSession()
                if pendingPair == nil {
                    updateState(.live(islandOnline: false))
                }
            } else if liveKey == nil && ephemeralPrivate == nil && staticKey != nil && pendingPair == nil {
                initiateSessionHandshake()
            } else if case .live = state {
                updateState(.live(islandOnline: true))
            }

        case .sessionReset:
            guard staticKey != nil, pendingPair == nil else { return }
            // 已有握手在途时忽略重复 sessionReset，避免并发握手互相覆盖临时私钥。
            if liveKey == nil, activeHandshakeID != nil { return }
            resetLiveSession()
            initiateSessionHandshake()

        case .pairAck(_, _, let payload):
            handlePairAck(payload)

        case .sessionAck(_, _, let payload):
            handleSessionAck(payload)

        case .enc(_, _, let payload):
            handleEncrypted(payload)

        case .historyCache(_, let payload):
            handleHistoryCache(payload)

        case .pairHello, .sessionHello:
            break
        }
    }

    private func handleHistoryCache(_ payloadBase64: String) {
        guard let staticKey,
              let sealed = Data(base64Encoded: payloadBase64),
              let plain = try? MobileBridgeCrypto.open(sealed, using: MobileBridgeCrypto.historyCacheKey(staticKey: staticKey)),
              let cache = try? decoder.decode(BridgeHistoryCache.self, from: plain)
        else { return }
        onHistoryCache?(cache)
    }

    private func handlePairAck(_ payloadBase64: String) {
        guard let pending = pendingPair else { return }
        let pairingKey = MobileBridgeCrypto.pairingKey(code: pending.code)
        guard let sealed = Data(base64Encoded: payloadBase64),
              let plain = try? MobileBridgeCrypto.open(sealed, using: pairingKey),
              let ack = try? decoder.decode(PairAckBody.self, from: plain),
              let islandRaw = Data(base64Encoded: ack.publicKey),
              let islandPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: islandRaw)
        else {
            finishPendingPair(with: .failure(PairError.handshakeFailed))
            return
        }

        let computedFP = MobileBridgeCrypto.fingerprint(of: islandPub)
        if let expected = pending.expectedFingerprint,
           expected.uppercased() != computedFP.uppercased() {
            finishPendingPair(with: .failure(PairError.fingerprintMismatch(expected: expected, actual: computedFP)))
            disconnect()
            return
        }

        guard let derived = try? MobileBridgeCrypto.staticSessionKey(
            privateKey: pending.privateKey,
            peerPublicKey: islandPub,
            deviceID: deviceId,
            code: pending.code
        ) else {
            finishPendingPair(with: .failure(PairError.handshakeFailed))
            return
        }

        staticKey = derived
        let result = PairResult(
            deviceId: deviceId,
            islandPublicKey: ack.publicKey,
            islandFingerprint: computedFP,
            staticKey: derived.rawBytes
        )
        finishPendingPair(with: .success(result))
        initiateSessionHandshake()
    }

    private func handleSessionAck(_ payloadBase64: String) {
        guard let staticKey, let mine = ephemeralPrivate,
              let sealed = Data(base64Encoded: payloadBase64),
              let plain = try? MobileBridgeCrypto.open(sealed, using: staticKey),
              let ack = try? decoder.decode(SessionAckBody.self, from: plain),
              ack.handshakeId == nil || ack.handshakeId == activeHandshakeID,
              let peerRaw = Data(base64Encoded: ack.ephemeralPublicKey),
              let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw),
              let key = try? MobileBridgeCrypto.liveSessionKey(
                  staticKey: staticKey,
                  ephemeralPrivate: mine,
                  peerEphemeralPublic: peerPub,
                  deviceID: deviceId
              )
        else { return }

        ephemeralPrivate = nil
        activeHandshakeID = nil
        liveKey = key
        sendCounter = 0
        replayGuard = MobileBridgeCrypto.ReplayGuard()
        retryDelay = 1
        lastTransportError = nil
        islandOnline = true
        updateState(.live(islandOnline: true))
        if deferHelloDuringBatch {
            pendingDeferredHello = true
        } else {
            deliver(.hello(clientVersion: "2.0", deviceKind: deviceKind, capabilities: ["needsYou", "tickets", "watchBootstrap"]))
            flushOutbox()
        }
    }

    private func handleEncrypted(_ payloadBase64: String) {
        guard let liveKey,
              let sealed = Data(base64Encoded: payloadBase64),
              let opened = try? MobileBridgeCrypto.openCounted(sealed, using: liveKey),
              replayGuard.accept(direction: opened.direction, expected: .island, counter: opened.counter),
              let event = try? decoder.decode(IslandEvent.self, from: opened.plaintext)
        else { return }
        if case .snapshot = event {
            hasReceivedSnapshotInCurrentSession = true
        }
        onEvent?(event)
    }

    private func flushOutbox() {
        guard liveKey != nil else { return }
        let queued = outbox
        outbox.removeAll()
        for command in queued { deliver(command) }
    }

    private func deliver(_ command: ClientCommand) {
        guard let liveKey,
              let plain = try? encoder.encode(command),
              let sealed = try? MobileBridgeCrypto.seal(
                  plain, using: liveKey, direction: .client, counter: sendCounter
              )
        else { return }
        sendCounter &+= 1
        sendEnvelope(.enc(deviceId: deviceId, targetDeviceId: nil, payload: sealed.base64EncodedString()))
    }

    private func sendEnvelope(_ envelope: RelayEnvelope) {
        guard let data = try? encoder.encode(envelope) else { return }
        switch transportMode {
        case .webSocket:
            guard let task, let text = String(data: data, encoding: .utf8) else { return }
            task.send(.string(text)) { [weak self] error in
                guard let error else { return }
                Task { @MainActor in
                    self?.handleTransportFailure(Self.describeTransportError(error))
                }
            }
        case .httpLongPoll:
            guard let connID = httpConnID else { return }
            let isHandshake: Bool
            switch envelope {
            case .sessionHello, .pairHello: isHandshake = true
            default: isHandshake = false
            }
            httpSendQueue.append(HTTPSendItem(
                data: data,
                waitMs: isHandshake ? Self.httpHandshakeWaitMs : nil,
                startPollAfter: isHandshake
            ))
            pumpHTTPSendQueue(connID: connID)
        }
    }

    private func scheduleReconnect() {
        guard !stopped, reconnectTask == nil else { return }
        pingTask?.cancel()
        pingTask = nil
        resetLiveSession()
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        teardownHTTPTransport(notifyClose: false)
        updateState(.connecting)

        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.openConnection()
        }
    }

    private func resetLiveSession() {
        liveKey = nil
        ephemeralPrivate = nil
        activeHandshakeID = nil
        sendCounter = 0
        replayGuard = MobileBridgeCrypto.ReplayGuard()
        pendingDeferredHello = false
        hasReceivedSnapshotInCurrentSession = false
    }

    private func finishPendingPair(with result: Result<PairResult, Error>) {
        pairTimeoutTask?.cancel()
        pairTimeoutTask = nil
        guard let pending = pendingPair else { return }
        pendingPair = nil
        pending.continuation.resume(with: result)
    }

    private func updateState(_ next: ConnectionState) {
        guard state != next else { return }
        state = next
        onStateChange?(next)
    }

    private static func newHTTPConnID() -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return "h-\(token)"
    }

    private static func describeTransportError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return "网络错误 (\(nsError.code))"
        }
        return error.localizedDescription
    }

    nonisolated public static func clientWebSocketURL(base: String, deviceId: String) -> URL? {
        guard var components = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss"
        else { return nil }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "role" || $0.name == "deviceId" }
        items.append(URLQueryItem(name: "role", value: "client"))
        items.append(URLQueryItem(name: "deviceId", value: deviceId))
        components.queryItems = items
        return components.url
    }

    nonisolated public static func clientHTTPURL(
        base: String,
        endpoint: HTTPEndpoint,
        deviceId: String,
        connId: String,
        waitMs: Int? = nil
    ) -> URL? {
        guard var components = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased()
        else { return nil }
        switch scheme {
        case "wss", "https": components.scheme = "https"
        case "ws", "http": components.scheme = "http"
        default: return nil
        }

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = "\(path)/http/\(endpoint.rawValue)"

        var items = components.queryItems ?? []
        items.removeAll {
            $0.name == "role" || $0.name == "deviceId" || $0.name == "connId" || $0.name == "waitMs"
        }
        items.append(URLQueryItem(name: "deviceId", value: deviceId))
        items.append(URLQueryItem(name: "connId", value: connId))
        if let waitMs {
            items.append(URLQueryItem(name: "waitMs", value: String(waitMs)))
        }
        components.queryItems = items
        return components.url
    }
}
