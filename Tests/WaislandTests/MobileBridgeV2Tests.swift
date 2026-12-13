import CryptoKit
import Foundation
import WaiMobileCore
import XCTest
@testable import Waisland

@MainActor
private final class RecordingBridgeTransport: MobileBridgeTransport {
    var broadcasted: [IslandEvent] = []
    var targeted: [(deviceId: String, event: IslandEvent)] = []
    var disconnected: [String] = []

    func broadcast(_ event: IslandEvent) {
        broadcasted.append(event)
    }

    func send(_ event: IslandEvent, to deviceId: String) {
        targeted.append((deviceId, event))
    }

    func disconnectDevice(_ deviceId: String) {
        disconnected.append(deviceId)
    }
}

@MainActor
final class MobileBridgeV2Tests: XCTestCase {

    func testInteractiveAndWatchBootstrapPairingIsolation() throws {
        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let encoder = JSONEncoder()

        // 1. 交互式 60 秒配对码：iPhone 成功配对后立即作废。
        let code = pairing.beginInteractive()
        let iphonePriv = Curve25519.KeyAgreement.PrivateKey()
        let iphoneHello = PairHelloBody(
            deviceId: "iphone-1",
            deviceName: "iPhone 13 Pro",
            deviceKind: .iphone,
            publicKey: iphonePriv.publicKey.rawRepresentation.base64EncodedString()
        )
        let sealedHello = try MobileBridgeCrypto.seal(
            try encoder.encode(iphoneHello),
            using: MobileBridgeCrypto.pairingKey(code: code)
        ).base64EncodedString()

        let paired = pairing.handlePairHello(deviceId: "iphone-1", connId: "c-1", payloadBase64: sealedHello)
        XCTAssertNotNil(paired)
        XCTAssertEqual(paired?.device.kind, .iphone)
        XCTAssertFalse(pairing.isInteractivePairing())

        // 重放同一配对码必须失败。
        XCTAssertNil(pairing.handlePairHello(deviceId: "iphone-2", connId: "c-2", payloadBase64: sealedHello))

        // 2. 方案 A Watch 引导码：只接受 .watch，拒绝 .iphone 冒用。
        let bootstrap = pairing.issueWatchBootstrap(relayURL: "wss://relay.example.com")
        let watchKey = MobileBridgeCrypto.pairingKey(code: bootstrap.code)

        let fakePhoneOnWatchSlot = PairHelloBody(
            deviceId: "iphone-evil",
            deviceName: "Fake iPhone",
            deviceKind: .iphone,
            publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        )
        let sealedEvil = try MobileBridgeCrypto.seal(try encoder.encode(fakePhoneOnWatchSlot), using: watchKey)
            .base64EncodedString()
        XCTAssertNil(pairing.handlePairHello(deviceId: "iphone-evil", connId: "c-3", payloadBase64: sealedEvil))

        let watchPriv = Curve25519.KeyAgreement.PrivateKey()
        let watchHello = PairHelloBody(
            deviceId: "watch-1",
            deviceName: "Apple Watch S12",
            deviceKind: .watch,
            publicKey: watchPriv.publicKey.rawRepresentation.base64EncodedString()
        )
        let sealedWatch = try MobileBridgeCrypto.seal(try encoder.encode(watchHello), using: watchKey)
            .base64EncodedString()
        let watchPaired = pairing.handlePairHello(deviceId: "watch-1", connId: "c-4", payloadBase64: sealedWatch)
        XCTAssertNotNil(watchPaired)
        XCTAssertEqual(watchPaired?.device.kind, .watch)
        XCTAssertEqual(identity.devices().count, 2)
    }

    func testMultiDeviceTransportReplayGuardAndRevocation() throws {
        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let hub = MobileBridgeHub(identity: identity, pairing: pairing)
        hub.relayURLProvider = { "wss://relay.example.com" }

        let transport = try XCTUnwrap(MobileBridgeWebSocketTransport(
            relayBaseURL: "ws://127.0.0.1:8787",
            identity: identity,
            pairing: pairing,
            hub: hub
        ))
        hub.transport = transport

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 配对并建立 iPhone 会话。
        let code = pairing.beginInteractive()
        let iphonePriv = Curve25519.KeyAgreement.PrivateKey()
        let hello = PairHelloBody(
            deviceId: "iphone-1",
            deviceName: "iPhone 13 Pro",
            deviceKind: .iphone,
            publicKey: iphonePriv.publicKey.rawRepresentation.base64EncodedString()
        )
        let pairPayload = try MobileBridgeCrypto.seal(
            try encoder.encode(hello),
            using: MobileBridgeCrypto.pairingKey(code: code)
        ).base64EncodedString()

        let pairReply = try XCTUnwrap(transport.handleEnvelope(.pairHello(
            deviceId: "iphone-1", connId: "c-1", payload: pairPayload
        )))
        guard case .pairAck(let ackDevice, let ackConn, let ackBlob) = pairReply else {
            return XCTFail("Expected pairAck")
        }
        XCTAssertEqual(ackDevice, "iphone-1")
        XCTAssertEqual(ackConn, "c-1")

        let ackPlain = try MobileBridgeCrypto.open(
            try XCTUnwrap(Data(base64Encoded: ackBlob)),
            using: MobileBridgeCrypto.pairingKey(code: code)
        )
        let ackBody = try decoder.decode(PairAckBody.self, from: ackPlain)
        let islandPub = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: try XCTUnwrap(Data(base64Encoded: ackBody.publicKey))
        )
        let staticKey = try MobileBridgeCrypto.staticSessionKey(
            privateKey: iphonePriv, peerPublicKey: islandPub, deviceID: "iphone-1", code: code
        )

        // sessionHello -> sessionAck
        let clientEph = MobileBridgeCrypto.ephemeralKeyPair()
        let sessPayload = try MobileBridgeCrypto.seal(
            try encoder.encode(SessionHelloBody(ephemeralPublicKey: clientEph.publicKey.rawRepresentation.base64EncodedString())),
            using: staticKey
        ).base64EncodedString()
        let sessReply = try XCTUnwrap(transport.handleEnvelope(.sessionHello(
            deviceId: "iphone-1", connId: "c-1", payload: sessPayload
        )))
        guard case .sessionAck(_, _, let sessAckBlob) = sessReply else {
            return XCTFail("Expected sessionAck")
        }
        let sessAckPlain = try MobileBridgeCrypto.open(
            try XCTUnwrap(Data(base64Encoded: sessAckBlob)), using: staticKey
        )
        let sessAckBody = try decoder.decode(SessionAckBody.self, from: sessAckPlain)
        let islandEphPub = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: try XCTUnwrap(Data(base64Encoded: sessAckBody.ephemeralPublicKey))
        )
        let liveKey = try MobileBridgeCrypto.liveSessionKey(
            staticKey: staticKey, ephemeralPrivate: clientEph, peerEphemeralPublic: islandEphPub, deviceID: "iphone-1"
        )

        // 用 counter=0 发一条审批裁决，验证首包生效且重放被拦截。
        var decisionCount = 0
        let req = ApprovalRequest(kind: .command, command: "echo ok", cwd: "/tmp") { _ in decisionCount += 1 }
        hub.publishApproval(req, targetId: BridgeTargetID.ticket("t-1").rawValue, sourceName: "工单")

        let cmd = ClientCommand.approvalDecision(id: req.id, approve: true, attemptId: "att-1")
        let pkt0 = try MobileBridgeCrypto.seal(
            try encoder.encode(cmd), using: liveKey, direction: .client, counter: 0
        ).base64EncodedString()

        transport.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: pkt0))
        XCTAssertEqual(decisionCount, 1)

        // 同一个 counter=0 再发一条不同的 ticketEnd 指令也不可能被执行（即使重放原包也丢弃）。
        var endedTickets: [String] = []
        hub.onTicketEnded = { endedTickets.append($0) }
        let replayEnd = try MobileBridgeCrypto.seal(
            try encoder.encode(ClientCommand.ticketEnd(ticketId: "t-1")), using: liveKey, direction: .client, counter: 0
        ).base64EncodedString()
        transport.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: replayEnd))
        XCTAssertTrue(endedTickets.isEmpty)

        // counter=1 正常生效。
        let pkt1 = try MobileBridgeCrypto.seal(
            try encoder.encode(ClientCommand.ticketEnd(ticketId: "t-1")), using: liveKey, direction: .client, counter: 1
        ).base64EncodedString()
        transport.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: pkt1))
        XCTAssertEqual(endedTickets, ["t-1"])

        // 岛重连后若收到已配对设备的旧密文（当前无 liveKey），必须回复 sessionReset 触发自动重协商。
        let transportAfterRestart = try XCTUnwrap(MobileBridgeWebSocketTransport(
            relayBaseURL: "ws://127.0.0.1:8787",
            identity: identity,
            pairing: pairing,
            hub: hub
        ))
        let resetReply = transportAfterRestart.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: pkt1))
        XCTAssertEqual(resetReply, .sessionReset(targetDeviceId: "iphone-1"))
        // 冷却窗口内的重复旧密文不得连发第二条 sessionReset，防握手乒乓振荡。
        let secondReset = transportAfterRestart.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: pkt1))
        XCTAssertNil(secondReset)

        // 吊销后，counter=2 也被彻底阻断，且不回复 sessionReset。
        identity.revoke(id: "iphone-1")
        transport.disconnectDevice("iphone-1")
        let pkt2 = try MobileBridgeCrypto.seal(
            try encoder.encode(ClientCommand.ticketEnd(ticketId: "t-2")), using: liveKey, direction: .client, counter: 2
        ).base64EncodedString()
        let revokedReply = transport.handleEnvelope(.enc(deviceId: "iphone-1", targetDeviceId: nil, payload: pkt2))
        XCTAssertNil(revokedReply)
        XCTAssertEqual(endedTickets, ["t-1"])
    }

    func testHubCredentialRedactionEmailPreviewAndWatchBootstrapPermission() {
        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let hub = MobileBridgeHub(identity: identity, pairing: pairing)
        let recorder = RecordingBridgeTransport()
        hub.transport = recorder
        hub.relayURLProvider = { "wss://relay.example.com" }

        let iphone = PairedDevice(
            id: "iphone-1", name: "iPhone", kind: .iphone, publicKey: "pk", staticKey: "sk", pairedAt: Date()
        )
        let watch = PairedDevice(
            id: "watch-1", name: "Watch", kind: .watch, publicKey: "pk2", staticKey: "sk2", pairedAt: Date()
        )

        // 1. 邮件预览保留收件人、抄送、密送与附件数量。
        let draft = EmailDraft(
            to: ["a@example.com"], cc: ["b@example.com", "c@example.com"], bcc: ["d@example.com"],
            subject: "发布确认", body: "请确认发布", attachments: 2, isDraft: false
        )
        let approval = ApprovalRequest(
            kind: .mcp, command: "send_mail", cwd: nil, subject: "gmail_send", preview: .email(draft)
        ) { _ in }
        hub.publishApproval(approval, targetId: BridgeTargetID.ticket("t-mail").rawValue, sourceName: "工单「发邮件」")

        guard case .approvalRequested(let approvalDTO)? = recorder.broadcasted.last else {
            return XCTFail("Expected approvalRequested")
        }
        XCTAssertEqual(approvalDTO.emailPreview?.ccCount, 2)
        XCTAssertEqual(approvalDTO.emailPreview?.bccCount, 1)
        XCTAssertEqual(approvalDTO.emailPreview?.attachmentCount, 2)

        // 2. 凭证卡脱敏并拒绝非 decline 回传；只有 decline=true 才以 CredentialDecision.decline 结案。
        var capturedDecision: CredentialDecision?
        let prompt = CredentialPrompt(kind: .request, purpose: "登录内部后台", site: "admin.example.com")
        let credReq = UserInputRequest(questions: [prompt.placeholderQuestion], credential: prompt) { answers in
            capturedDecision = CredentialDecision(answers: answers)
        }
        hub.publishUserInput(credReq, targetId: BridgeTargetID.chat(UUID()).rawValue, sourceName: "主会话")

        guard case .userInputRequested(let inputDTO)? = recorder.broadcasted.last else {
            return XCTFail("Expected userInputRequested")
        }
        XCTAssertTrue(inputDTO.restrictedOnMobile)
        XCTAssertEqual(inputDTO.questions.count, 1)

        // 试图绕过安全红线提交明文答案必须被拒绝，卡片保持待决。
        hub.handle(.userInputAnswer(id: credReq.id, answers: ["credential.action": ["provide"]], decline: false), from: iphone)
        XCTAssertNil(capturedDecision)

        // 显式拒绝则编码为 CredentialDecision.decline 并广播消解。
        hub.handle(.userInputAnswer(id: credReq.id, answers: [:], decline: true), from: iphone)
        XCTAssertEqual(capturedDecision, .decline)
        XCTAssertEqual(recorder.broadcasted.last, .userInputSettled(id: credReq.id))

        // 3. Watch 引导权限边界：Watch 自己不能申请，仅已认证 iPhone 可申请。
        hub.handle(.requestWatchBootstrap, from: watch)
        guard case .watchBootstrapDenied? = recorder.targeted.last?.event else {
            return XCTFail("Expected watchBootstrapDenied for watch device")
        }

        hub.handle(.requestWatchBootstrap, from: iphone)
        guard case .watchBootstrapIssued(let issued)? = recorder.targeted.last?.event else {
            return XCTFail("Expected watchBootstrapIssued for iPhone")
        }
        XCTAssertEqual(issued.relayURL, "wss://relay.example.com")
        XCTAssertEqual(issued.code.count, MobileBridgeCrypto.pairingCodeLength)
    }

    func testForwardBotUserInputPreservesCredential() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-mobile-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cluster = BotCluster(directory: dir)
        let center = SessionCenter(botCluster: cluster)

        let botChat = ChatSession(role: .bot, agent: EchoAgentBridge(), permissionMode: .auto)
        botChat.customTitle = "测试工单"
        botChat.ticketID = "t-cred"

        let prompt = CredentialPrompt(kind: .request, purpose: "拉取私有仓", site: "github.com")
        let req = UserInputRequest(questions: [prompt.placeholderQuestion], credential: prompt) { _ in }
        center.forwardBotUserInput(botChat, req)

        XCTAssertNotNil(botChat.pendingUserInput?.credential)
        XCTAssertEqual(botChat.pendingUserInput?.credential?.site, "github.com")
        XCTAssertTrue(MobileBridgeHub.isRestrictedOnMobile(botChat.pendingUserInput!))
    }

    func testLiveSegmentTailAndSealedSegmentBroadcast() {
        XCTAssertEqual(MobileBridgeHub.liveSegmentTail(fullText: "半截正文", sealedSegments: []), "半截正文")
        XCTAssertEqual(
            MobileBridgeHub.liveSegmentTail(fullText: "第一段\n\n第二段流式中", sealedSegments: ["第一段"]),
            "第二段流式中"
        )
        XCTAssertEqual(
            MobileBridgeHub.liveSegmentTail(fullText: "第一段", sealedSegments: ["第一段"]),
            ""
        )

        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let hub = MobileBridgeHub(identity: identity, pairing: pairing)
        let recorder = RecordingBridgeTransport()
        hub.transport = recorder

        let chat = ChatSession(role: .main, agent: EchoAgentBridge(), permissionMode: .auto)
        let t0 = Date(timeIntervalSince1970: 1_765_240_000)
        hub.publishAssistantSegment(chat: chat, segmentId: "r1#0", text: "前导", sealed: false, now: t0)
        // 200ms 节流窗内第二次未封板增量暂存，不立刻连发
        hub.publishAssistantSegment(chat: chat, segmentId: "r1#0", text: "前导继续", sealed: false, now: t0.addingTimeInterval(0.05))
        XCTAssertEqual(recorder.broadcasted.count, 1)

        // 封板时立即直推权威段并取消节流尾巴
        hub.publishAssistantSegment(chat: chat, segmentId: "r1#0", text: "前导完成。", sealed: true, now: t0.addingTimeInterval(0.08))
        XCTAssertEqual(recorder.broadcasted.count, 2)
        if case .assistantText(_, let text, _, _, let segId, let sealed) = recorder.broadcasted.last {
            XCTAssertEqual(text, "前导完成。")
            XCTAssertEqual(segId, "r1#0")
            XCTAssertTrue(sealed)
        } else {
            XCTFail("Expected sealed assistantText")
        }
    }

    func testOfflinePushProviderParsingAndPayloads() throws {
        // 自动识别自建 /bark/<key>（并裁掉示例尾部）、官方 api.day.app、飞书与通用 Webhook
        XCTAssertEqual(
            MobileOfflinePushService.suggestedBarkServerURL(fromRelayURL: "wss://relay.example.com/wai-bridge?token=abc"),
            "https://relay.example.com/bark"
        )
        XCTAssertEqual(
            MobileOfflinePushService.parseProvider(from: "https://relay.example.com/bark/myKey123/这里改成推送内容"),
            .bark(endpoint: URL(string: "https://relay.example.com/bark/myKey123")!)
        )
        XCTAssertEqual(
            MobileOfflinePushService.parseProvider(from: "https://api.day.app/officialKey/示例"),
            .bark(endpoint: URL(string: "https://api.day.app/officialKey")!)
        )
        XCTAssertEqual(
            MobileOfflinePushService.parseProvider(from: "https://open.feishu.cn/open-apis/bot/v2/hook/abc-123"),
            .feishu(endpoint: URL(string: "https://open.feishu.cn/open-apis/bot/v2/hook/abc-123")!)
        )
        XCTAssertEqual(
            MobileOfflinePushService.parseProvider(from: "https://hooks.example.com/webhook/wai"),
            .webhook(endpoint: URL(string: "https://hooks.example.com/webhook/wai")!)
        )
        XCTAssertNil(MobileOfflinePushService.parseProvider(from: "ftp://invalid.example.com/key"))

        // Bark 载荷携带 timeSensitive、group、url 与可撤回 id
        let barkProvider = try XCTUnwrap(MobileOfflinePushService.parseProvider(from: "https://relay.example.com/bark/myKey123"))
        let payload = MobileOfflinePushService.PushPayload(
            id: "wai-approval-1",
            category: .approval,
            title: "主会话 · 等待审批",
            subtitle: nil,
            body: "等待命令执行审批",
            deepLinkURL: "waisland://inbox",
            urgent: true
        )
        let req = try XCTUnwrap(MobileOfflinePushService.buildRequest(for: payload, provider: barkProvider))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(json["id"] as? String, "wai-approval-1")
        XCTAssertEqual(json["level"] as? String, "timeSensitive")
        XCTAssertEqual(json["group"] as? String, "WAI")
        XCTAssertEqual(json["url"] as? String, "waisland://inbox")

        // 撤回请求生成 Bark silent delete=1 载荷，非 Bark 通道不发撤回
        let withdraw = try XCTUnwrap(MobileOfflinePushService.buildWithdrawRequest(id: "wai-approval-1", provider: barkProvider))
        let wJson = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(withdraw.httpBody)) as? [String: Any])
        XCTAssertEqual(wJson["id"] as? String, "wai-approval-1")
        XCTAssertEqual(wJson["delete"] as? String, "1")

        let feishu = try XCTUnwrap(MobileOfflinePushService.parseProvider(from: "https://open.feishu.cn/open-apis/bot/v2/hook/abc"))
        XCTAssertNil(MobileOfflinePushService.buildWithdrawRequest(id: "wai-approval-1", provider: feishu))
    }

    func testInitialSyncProactivelyPushesSnapshotAndDeduplicatesHello() {
        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let hub = MobileBridgeHub(identity: identity, pairing: pairing)
        let recorder = RecordingBridgeTransport()
        hub.transport = recorder

        let watchDevice = PairedDevice(
            id: "watch-1",
            name: "Apple Watch",
            kind: .watch,
            publicKey: "pk",
            staticKey: "sk",
            pairedAt: Date()
        )
        let t0 = Date(timeIntervalSince1970: 1_765_242_000)
        hub.sendInitialSync(to: watchDevice, now: t0)
        XCTAssertEqual(recorder.targeted.count, 1)
        if case .snapshot = recorder.targeted[0].event {} else {
            XCTFail("Expected proactive snapshot on initial sync")
        }

        // 2 秒内紧随其后的 .hello 不重复下发 snapshot，避免 1-RTT 握手后冗余流量。
        hub.handle(.hello(clientVersion: "2.0", deviceKind: .watch, capabilities: []), from: watchDevice, now: t0.addingTimeInterval(0.5))
        XCTAssertEqual(recorder.targeted.count, 1)

        // 超过 2 秒后客户端显式发 .hello 仍正常下发最新 snapshot。
        hub.handle(.hello(clientVersion: "2.0", deviceKind: .watch, capabilities: []), from: watchDevice, now: t0.addingTimeInterval(3.0))
        XCTAssertEqual(recorder.targeted.count, 2)
    }
}
