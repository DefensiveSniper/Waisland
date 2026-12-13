import CryptoKit
import Foundation
import Testing
@testable import WaiMobileCore

@Suite("WaiMobileCore")
struct WaiMobileCoreTests {

    @Test("配对码格式化、归一化与二维码 URI 往返")
    func pairingCodeAndURI() throws {
        let code = MobileBridgeCrypto.newPairingCode()
        #expect(code.count == MobileBridgeCrypto.pairingCodeLength)
        let formatted = MobileBridgeCrypto.formatPairingCode(code)
        #expect(formatted.split(separator: "-").count == 4)
        #expect(MobileBridgeCrypto.normalizePairingCode(formatted.lowercased()) == code)

        let uri = try #require(MobileBridgeCrypto.pairingURIString(
            relayURL: "wss://relay.example.com/ws?token=abc",
            code: formatted,
            fingerprint: "1A2B 3C4D 5E6F 7890"
        ))
        let parsed = try #require(MobileBridgeCrypto.parsePairingURI(uri))
        #expect(parsed.relayURL == "wss://relay.example.com/ws?token=abc")
        #expect(parsed.code == code)
        #expect(parsed.fingerprint == "1A2B 3C4D 5E6F 7890")
    }

    @Test("v2 密钥协商绑定 deviceId 与 code，且严格拦截首包与乱序重放")
    func cryptoAndStrictReplayGuard() throws {
        let islandPriv = Curve25519.KeyAgreement.PrivateKey()
        let phonePriv = Curve25519.KeyAgreement.PrivateKey()
        let code = MobileBridgeCrypto.newPairingCode()

        let kIsland = try MobileBridgeCrypto.staticSessionKey(
            privateKey: islandPriv, peerPublicKey: phonePriv.publicKey, deviceID: "iphone-1", code: code
        )
        let kPhone = try MobileBridgeCrypto.staticSessionKey(
            privateKey: phonePriv, peerPublicKey: islandPriv.publicKey, deviceID: "iphone-1", code: code
        )
        let kOtherDevice = try MobileBridgeCrypto.staticSessionKey(
            privateKey: phonePriv, peerPublicKey: islandPriv.publicKey, deviceID: "watch-1", code: code
        )
        #expect(kIsland.rawBytes == kPhone.rawBytes)
        #expect(kIsland.rawBytes != kOtherDevice.rawBytes)

        let ephA = MobileBridgeCrypto.ephemeralKeyPair()
        let ephB = MobileBridgeCrypto.ephemeralKeyPair()
        let liveA = try MobileBridgeCrypto.liveSessionKey(
            staticKey: kIsland, ephemeralPrivate: ephA, peerEphemeralPublic: ephB.publicKey, deviceID: "iphone-1"
        )
        let liveB = try MobileBridgeCrypto.liveSessionKey(
            staticKey: kPhone, ephemeralPrivate: ephB, peerEphemeralPublic: ephA.publicKey, deviceID: "iphone-1"
        )
        #expect(liveA.rawBytes == liveB.rawBytes)

        let pkt0 = try MobileBridgeCrypto.seal(Data("hello-0".utf8), using: liveA, direction: .client, counter: 0)
        let pkt1 = try MobileBridgeCrypto.seal(Data("hello-1".utf8), using: liveA, direction: .client, counter: 1)

        var guardState = MobileBridgeCrypto.ReplayGuard()
        let open0 = try MobileBridgeCrypto.openCounted(pkt0, using: liveB)
        let accepted0 = guardState.accept(direction: open0.direction, expected: .client, counter: open0.counter)
        #expect(accepted0)
        // 首包 counter == 0 重放必须被拒绝
        let replayed0 = guardState.accept(direction: open0.direction, expected: .client, counter: open0.counter)
        #expect(!replayed0)
        // 错误方向必须被拒绝
        let wrongDir = guardState.accept(
            direction: MobileBridgeCrypto.Direction.island.rawValue, expected: .client, counter: 1
        )
        #expect(!wrongDir)

        let open1 = try MobileBridgeCrypto.openCounted(pkt1, using: liveB)
        let accepted1 = guardState.accept(direction: open1.direction, expected: .client, counter: open1.counter)
        #expect(accepted1)
        let replayed1 = guardState.accept(direction: open1.direction, expected: .client, counter: open1.counter)
        #expect(!replayed1)
    }

    @Test("作用域 targetId 与扁平线协议 JSON 往返编解码")
    func protocolFlatJSONRoundTrip() throws {
        let chatID = UUID()
        let targetChat = BridgeTargetID.chat(chatID)
        let targetTicket = BridgeTargetID.ticket("t-3f9a2c")
        let targetJob = BridgeTargetID.job("job:daily@1765240000")
        #expect(BridgeTargetID(rawValue: targetChat.rawValue) == targetChat)
        #expect(BridgeTargetID(rawValue: targetTicket.rawValue) == targetTicket)
        #expect(BridgeTargetID(rawValue: targetJob.rawValue) == targetJob)
        #expect(BridgeTargetID(rawValue: "unknown:123") == nil)

        let approval = BridgeApprovalDTO(
            id: UUID(),
            kind: "mcp",
            command: "send_mail",
            cwd: nil,
            reason: "发送周报",
            subject: "gmail_send",
            emailPreview: BridgeEmailPreview(
                to: ["boss@example.com"],
                ccCount: 2,
                bccCount: 1,
                subject: "本周进展",
                bodyExcerpt: "已完成 P0",
                attachmentCount: 1,
                isDraft: false
            ),
            targetId: targetTicket.rawValue,
            sourceName: "工单「整理周报」",
            createdAtMs: 1_765_240_000_000
        )

        let events: [IslandEvent] = [
            .approvalRequested(approval),
            .approvalSettled(id: approval.id, approved: true, settledBy: "iPhone"),
            .userInputRequested(BridgeUserInputDTO(
                id: UUID(),
                targetId: targetChat.rawValue,
                sourceName: "主会话",
                restrictedOnMobile: true,
                restrictedReason: "凭证需在 Mac 上安全填写",
                questions: [BridgeUserInputQuestion(id: "cred", header: "WAI 想用一条凭证", question: "登录 GitHub", secret: true)],
                createdAtMs: 1_765_240_001_000
            )),
            .watchBootstrapIssued(BridgeWatchBootstrapDTO(
                code: "ABCDE23456FGHIJ78923",
                relayURL: "wss://relay.example.com",
                islandFingerprint: "AA11 BB22 CC33 DD44",
                issuedAtMs: 1_765_240_002_000,
                expiresAtMs: 1_765_240_722_000
            )),
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for event in events {
            let data = try encoder.encode(event)
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(obj["type"] is String)
            let decoded = try decoder.decode(IslandEvent.self, from: data)
            #expect(decoded == event)
        }

        let commands: [ClientCommand] = [
            .hello(clientVersion: "2.0", deviceKind: .iphone, capabilities: ["needsYou"]),
            .approvalDecision(id: approval.id, approve: true, attemptId: "att-1"),
            .userInputAnswer(id: UUID(), answers: ["q1": ["是"]], decline: nil),
            .voiceMessage(targetId: targetChat.rawValue, audioBase64: "AAAA", format: "m4a", durationMs: 2400),
            .ticketEnd(ticketId: "t-3f9a2c"),
            .requestWatchBootstrap,
        ]
        for command in commands {
            let data = try encoder.encode(command)
            let decoded = try decoder.decode(ClientCommand.self, from: data)
            #expect(decoded == command)
        }
    }

    @Test("InboxStore 墓碑防复活、按钮冻结锁与凭证卡本地静默")
    func inboxStoreTombstoneAndDefer() {
        var store = BridgeInboxState()
        let now: Int64 = 1_765_240_000_000
        let approvalID = UUID()
        let approval = BridgeApprovalDTO(
            id: approvalID, kind: "command", command: "ls -la", sourceName: "主会话", createdAtMs: now
        )
        store.apply(.approvalRequested(approval), nowMs: now)
        #expect(store.approvals.count == 1)
        let locked1 = store.markApprovalResolving(id: approvalID, attemptId: "a1")
        let locked2 = store.markApprovalResolving(id: approvalID, attemptId: "a2")
        #expect(locked1)
        #expect(!locked2)

        // 消解后写入墓碑，陈旧的 approvalRequested 或 snapshot 都不能让卡片复活
        store.apply(.approvalSettled(id: approvalID, approved: true, settledBy: "Mac"), nowMs: now + 500)
        #expect(store.approvals.isEmpty)
        #expect(!store.isResolvingApproval(approvalID))

        store.apply(.approvalRequested(approval), nowMs: now + 1000)
        #expect(store.approvals.isEmpty)
        store.apply(.snapshot(BridgeSnapshot(
            sessions: [],
            needsYou: BridgeNeedsYouSnapshot(approvals: [approval]),
            liveRuns: [],
            serverTimeMs: now + 1500
        )), nowMs: now + 1500)
        #expect(store.approvals.isEmpty)

        // 凭证卡点「回 Mac 处理」仅本地静默，不写墓碑
        let qID = UUID()
        let credQuestion = BridgeUserInputDTO(
            id: qID, sourceName: "主会话", restrictedOnMobile: true, questions: [], createdAtMs: now
        )
        store.apply(.userInputRequested(credQuestion), nowMs: now + 2000)
        #expect(store.visibleQuestions.count == 1)
        store.deferQuestionLocally(qID)
        #expect(store.visibleQuestions.isEmpty)
        #expect(store.questions.count == 1)

        // Wiki 投稿防连点锁在 wikiHeldUpdated 移除条目后自动清理
        let held = BridgeWikiHeldDTO(
            id: "held-1", target: "notes/cache.md", title: "缓存笔记", agent: "WAI", summaryExcerpt: "摘要", changedLater: false
        )
        store.apply(.wikiHeldUpdated([held]), nowMs: now + 2100)
        let wikiLock1 = store.markWikiHeldResolving(id: "held-1")
        let wikiLock2 = store.markWikiHeldResolving(id: "held-1")
        #expect(wikiLock1)
        #expect(!wikiLock2)
        #expect(store.isResolvingWikiHeld("held-1"))
        store.apply(.wikiHeldUpdated([]), nowMs: now + 2200)
        #expect(!store.isResolvingWikiHeld("held-1"))
    }

    @Test("Watch 引导载荷防过期、时钟偏移与重放校验")
    func watchBootstrapValidation() {
        var validator = WatchBootstrapValidator()
        let now: Int64 = 1_765_240_000_000
        let code = MobileBridgeCrypto.newPairingCode()

        let valid = BridgeWatchBootstrapDTO(
            code: code, relayURL: "wss://relay.example.com", islandFingerprint: "1122 3344 5566 7788",
            issuedAtMs: now - 10_000, expiresAtMs: now + 600_000
        )
        let validRes = validator.validate(valid, nowMs: now)
        let replayRes = validator.validate(valid, nowMs: now + 1_000)
        #expect(validRes == .accepted)
        #expect(replayRes == .replayed)

        let expired = BridgeWatchBootstrapDTO(
            code: code, relayURL: "wss://relay.example.com", islandFingerprint: "1122 3344 5566 7788",
            issuedAtMs: now - 13 * 60 * 1000, expiresAtMs: now + 60_000
        )
        let expiredRes = validator.validate(expired, nowMs: now)
        #expect(expiredRes == .expired)

        let future = BridgeWatchBootstrapDTO(
            code: code, relayURL: "wss://relay.example.com", islandFingerprint: "1122 3344 5566 7788",
            issuedAtMs: now + 3 * 60 * 1000, expiresAtMs: now + 15 * 60 * 1000
        )
        let futureRes = validator.validate(future, nowMs: now)
        #expect(futureRes == .futureClockSkew)
    }

    @Test("TranscriptReducer 乐观用户气泡去重与步骤更新")
    func transcriptReducer() {
        var reducer = BridgeTranscriptReducer()
        let target = "ticket:t-abc123"
        reducer.appendOptimisticUserMessage(targetId: target, text: "先跑测试", nowMs: 1000)
        reducer.apply(.userText(targetId: target, text: "先跑测试", createdAtMs: 1001))
        #expect(reducer.transcript(for: target).messages.count == 1)

        reducer.apply(.step(targetId: target, step: BridgeStepDTO(id: "s1", title: "运行测试", state: "running")))
        reducer.apply(.step(targetId: target, step: BridgeStepDTO(id: "s1", title: "运行测试", state: "done")))
        #expect(reducer.transcript(for: target).steps.count == 1)
        #expect(reducer.transcript(for: target).steps.first?.state == "done")

        reducer.apply(.assistantText(targetId: target, text: "测试全过", truncated: false, createdAtMs: 2000))
        reducer.apply(.turnEnded(targetId: target, error: nil))
        #expect(reducer.transcript(for: target).messages.count == 2)
        #expect(reducer.transcript(for: target).steps.isEmpty)

        // L1 多段流式追流与封板：同 segmentId 原地刷新，新 segmentId 独立成泡，重复封板幂等
        reducer.apply(.assistantText(targetId: target, text: "收到，准备", truncated: false, createdAtMs: 2001, segmentId: "r1#0", sealed: false))
        #expect(reducer.transcript(for: target).messages.count == 3)
        #expect(reducer.transcript(for: target).messages.last?.isStreaming == true)

        reducer.apply(.assistantText(targetId: target, text: "收到，准备发卡。", truncated: false, createdAtMs: 2002, segmentId: "r1#0", sealed: true))
        reducer.apply(.assistantText(targetId: target, text: "收到，准备发卡。", truncated: false, createdAtMs: 2003, segmentId: "r1#0", sealed: true))
        #expect(reducer.transcript(for: target).messages.count == 3)
        #expect(reducer.transcript(for: target).messages.last?.isStreaming == false)

        reducer.apply(.assistantText(targetId: target, text: "全部测完了。", truncated: false, createdAtMs: 2004, segmentId: "r1#1", sealed: true))
        #expect(reducer.transcript(for: target).messages.count == 4)
        #expect(reducer.transcript(for: target).messages[2].text == "收到，准备发卡。")
        #expect(reducer.transcript(for: target).messages[3].text == "全部测完了。")

        // 途中拉 history 带 segmentId 时，后续增量原地接续不重复建泡
        reducer.apply(.history(targetId: target, messages: [
            BridgeHistoryMessage(role: "user", text: "hi", createdAtMs: 1),
            BridgeHistoryMessage(role: "assistant", text: "半截", createdAtMs: 2, segmentId: "r2#0"),
        ]))
        reducer.apply(.assistantText(targetId: target, text: "半截补全", truncated: false, createdAtMs: 3, segmentId: "r2#0", sealed: true))
        #expect(reducer.transcript(for: target).messages.count == 2)
        #expect(reducer.transcript(for: target).messages.last?.text == "半截补全")
    }

    @Test("MarkdownBubbleChunker 按 AST 语义切分并保护代码块与标题绑定")
    func markdownBubbleChunker() {
        let reply = """
        三类交互卡片的测试结果都已收到，链路全部跑通：

        **测试结果**
        - **回答卡**（`request_user_input`）：两道题均正常回传。
        - **权限审批卡**（`request_permissions`）：已正常弹卡并收到拒绝回执。
        - **凭证授权卡**（`credential_request`）：已正常弹卡并收到拒绝回执。

        如果还需要测保存凭证卡或回答卡的自定义输入项，随时告诉我，我再给你发一轮。
        """
        let segments = MarkdownBubbleChunker.split(reply)
        #expect(segments.count == 3)
        #expect(segments[0].blocks.count == 1)
        #expect(segments[1].blocks.count == 2)
        #expect(segments[2].blocks.count == 1)

        // 短回复不硬拆
        let shortSegs = MarkdownBubbleChunker.split("好的。\n\n马上帮你看。")
        #expect(shortSegs.count == 1)

        // 冒号短引导句与代码块绑定在同一气泡，后续说明单独成泡
        let codeReply = """
        先跑这条命令：

        ```bash
        git status
        ```

        跑完把输出发我。
        """
        let codeSegs = MarkdownBubbleChunker.split(codeReply)
        #expect(codeSegs.count == 2)
        #expect(codeSegs[0].blocks.count == 2)

        // 多章节长文封顶不超过 maxBubbles，且引用来源只挂在最后一个气泡
        let longReport = (1...8).map { i in
            "## 章节 \(i)\n\n这是第 \(i) 节的详细分析内容，包含一些背景说明和结论参考 [example\(i).com](https://example\(i).com/p\(i))。"
        }.joined(separator: "\n\n")
        let longSegs = MarkdownBubbleChunker.split(longReport)
        #expect(longSegs.count <= MarkdownBubbleChunker.maxBubbles)
        #expect(longSegs.dropLast().allSatisfy { $0.references.isEmpty })
        #expect(longSegs.last?.references.count == 8)
    }

    @Test("WatchSyncPayload 与表盘摘要编码往返及跨通道墓碑合并")
    func watchSyncProtocolAndComplication() {
        let approvalID = UUID()
        let settledID = UUID()
        let now: Int64 = 1_765_240_500_000
        let approval = BridgeApprovalDTO(
            id: approvalID, kind: "command", command: "npm test", sourceName: "主会话", createdAtMs: now
        )
        let bootstrap = BridgeWatchBootstrapDTO(
            code: MobileBridgeCrypto.newPairingCode(),
            relayURL: "wss://relay.example.com",
            islandFingerprint: "AA11 BB22 CC33 DD44",
            issuedAtMs: now,
            expiresAtMs: now + 12 * 60 * 1000
        )

        let payload = WatchSyncPayload(
            sentAtMs: now,
            islandOnline: true,
            islandFingerprint: "AA11 BB22 CC33 DD44",
            needsYou: BridgeNeedsYouSnapshot(approvals: [approval]),
            liveRuns: [],
            sessions: [BridgeSessionInfo(
                targetId: "chat:\(UUID().uuidString)", role: .main, title: "主会话",
                busy: false, phase: "idle", updatedAtMs: now
            )],
            tombstonedApprovalIDs: [settledID],
            bootstrap: bootstrap
        )
        let dict = payload.encodedDictionary()
        #expect(dict != nil)
        let decoded = dict.flatMap(WatchSyncPayload.decode(from:))
        #expect(decoded == payload)

        let action = WatchActionEnvelope(
            watchDeviceId: "watch-1",
            sentAtMs: now + 100,
            command: .approvalDecision(id: approvalID, approve: true, attemptId: "att-w1"),
            requestBootstrap: false
        )
        let actionDecoded = action.encodedDictionary().flatMap(WatchActionEnvelope.decode(from:))
        #expect(actionDecoded == action)

        var watchInbox = BridgeInboxState()
        watchInbox.mergeApprovalTombstones(payload.tombstonedApprovalIDs, nowMs: now)
        watchInbox.apply(.snapshot(BridgeSnapshot(
            sessions: payload.sessions,
            needsYou: payload.needsYou,
            liveRuns: payload.liveRuns,
            serverTimeMs: payload.sentAtMs
        )), nowMs: now)
        // 已在手机消解的审批不得复活
        let staleSettled = BridgeApprovalDTO(
            id: settledID, kind: "command", command: "rm -rf /tmp/x", sourceName: "工单", createdAtMs: now - 500
        )
        watchInbox.apply(.approvalRequested(staleSettled), nowMs: now + 50)
        #expect(watchInbox.approvals.map(\.id) == [approvalID])

        let summary = WatchComplicationSummary.derive(inbox: watchInbox, isOnline: true, nowMs: now)
        #expect(summary.status == .waiting)
        #expect(summary.pendingCount == 1)
    }

    @Test("BridgeWSClient HTTPS 长轮询 URL 派生保留 token 并归一化路径")
    func bridgeClientHTTPURLDerivation() throws {
        let poll = try #require(BridgeWSClient.clientHTTPURL(
            base: "wss://relay.example.com/wai-bridge?token=secret123",
            endpoint: .poll,
            deviceId: "watch-1",
            connId: "h-abc",
            waitMs: 20_000
        ))
        let pollComp = try #require(URLComponents(url: poll, resolvingAgainstBaseURL: false))
        #expect(pollComp.scheme == "https")
        #expect(pollComp.host == "relay.example.com")
        #expect(pollComp.path == "/wai-bridge/http/poll")
        let pollMap = Dictionary(uniqueKeysWithValues: (pollComp.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(pollMap["token"] == "secret123")
        #expect(pollMap["deviceId"] == "watch-1")
        #expect(pollMap["connId"] == "h-abc")
        #expect(pollMap["waitMs"] == "20000")

        let send = try #require(BridgeWSClient.clientHTTPURL(
            base: "ws://127.0.0.1:8787/?token=local",
            endpoint: .send,
            deviceId: "watch-2",
            connId: "h-def"
        ))
        let sendComp = try #require(URLComponents(url: send, resolvingAgainstBaseURL: false))
        #expect(sendComp.scheme == "http")
        #expect(sendComp.path == "/http/send")

        #expect(BridgeWSClient.clientHTTPURL(
            base: "ftp://invalid.example.com",
            endpoint: .close,
            deviceId: "watch-1",
            connId: "h-1"
        ) == nil)
    }

    @Test("WaiLiveActivitySnapshot 优先级仲裁、锁屏隐私脱敏与二选一快捷提取")
    func liveActivitySnapshotPrivacyAndPriority() {
        var inbox = BridgeInboxState()
        var transcripts = BridgeTranscriptReducer()
        let now: Int64 = 1_765_241_000_000
        let chatTarget = "chat:\(UUID().uuidString)"

        // 运行中带路径的步骤标题必须脱敏，不得泄露本机路径或命令行参数
        inbox.apply(.snapshot(BridgeSnapshot(
            sessions: [BridgeSessionInfo(
                targetId: chatTarget, role: .main, title: "主会话", busy: true, phase: "running", updatedAtMs: now
            )],
            needsYou: BridgeNeedsYouSnapshot(),
            liveRuns: [],
            serverTimeMs: now
        )), nowMs: now)
        transcripts.apply(.step(targetId: chatTarget, step: BridgeStepDTO(
            id: "s1", title: "cat /Users/alice/.ssh/id_rsa", state: "running"
        )))
        let runningSnap = WaiLiveActivitySnapshot.derive(inbox: inbox, transcripts: transcripts)
        #expect(runningSnap?.phase == .running)
        #expect(runningSnap?.lockLine == "第 1 步：执行工具中")
        #expect(runningSnap?.lockLine.contains("/Users/") == false)

        // 凭证受限提问不得下发锁屏快捷按钮
        let credID = UUID()
        inbox.apply(.userInputRequested(BridgeUserInputDTO(
            id: credID, targetId: chatTarget, sourceName: "主会话", restrictedOnMobile: true,
            questions: [BridgeUserInputQuestion(id: "cred", header: "GitHub Token", question: "输入密码", secret: true)],
            createdAtMs: now + 10
        )), nowMs: now + 10)
        let credSnap = WaiLiveActivitySnapshot.derive(inbox: inbox, transcripts: transcripts)
        #expect(credSnap?.phase == .waitingInput)
        #expect(credSnap?.quickAction == WaiLiveActivityQuickAction.none)

        // 普通二选一提问提取快捷双按钮
        inbox.apply(.userInputSettled(id: credID), nowMs: now + 20)
        let choiceID = UUID()
        inbox.apply(.userInputRequested(BridgeUserInputDTO(
            id: choiceID, targetId: chatTarget, sourceName: "主会话", restrictedOnMobile: false,
            questions: [BridgeUserInputQuestion(
                id: "q1", header: "部署方式", question: "选择部署方式",
                options: [
                    BridgeUserInputOption(label: "直连域名", description: ""),
                    BridgeUserInputOption(label: "继续 ESA", description: ""),
                ]
            )],
            createdAtMs: now + 30
        )), nowMs: now + 30)
        let choiceSnap = WaiLiveActivitySnapshot.derive(inbox: inbox, transcripts: transcripts)
        #expect(choiceSnap?.quickAction == .twoChoice(
            requestId: choiceID, questionId: "q1", optionA: "直连域名", optionB: "继续 ESA"
        ))

        // 命令审批优先级高于提问，且锁屏文案绝不泄露原始命令
        let approvalID = UUID()
        inbox.apply(.approvalRequested(BridgeApprovalDTO(
            id: approvalID, kind: "command", command: "rm -rf /tmp/secret-key",
            targetId: chatTarget, sourceName: "工单 · 清理", createdAtMs: now + 40
        )), nowMs: now + 40)
        let approvalSnap = WaiLiveActivitySnapshot.derive(inbox: inbox, transcripts: transcripts)
        #expect(approvalSnap?.phase == .waitingApproval)
        #expect(approvalSnap?.lockLine == "等待命令执行审批")
        #expect(approvalSnap?.lockLine.contains("rm -rf") == false)
        #expect(approvalSnap?.quickAction == .approval(id: approvalID, isResolving: false))

        let doneSnap = WaiLiveActivitySnapshot.terminal(caption: "主会话", failed: false, startedAt: Date())
        #expect(doneSnap.phase == .done)
        #expect(WaiLiveActivitySnapshot.terminalLingerSeconds == 120)
    }

    @Test("WaiNotificationPlanner 基线去重、后台唤醒补推、脱敏与自动撤回")
    func notificationPlannerPrivacyDiffAndDedup() {
        let now: Int64 = 1_765_241_000_000
        let chatTarget = "chat:\(UUID().uuidString)"
        let prefs = WaiNotificationPreferences()

        var inbox = BridgeInboxState()
        var transcripts = BridgeTranscriptReducer()
        var planner = WaiNotificationPlanner()

        // 前台首次快照只建基线，不对积压审批重复弹窗
        let existingApprovalID = UUID()
        let initialSnapshot = BridgeSnapshot(
            sessions: [BridgeSessionInfo(
                targetId: chatTarget, role: .main, title: "WAI 主会话",
                busy: false, phase: "idle", updatedAtMs: now
            )],
            needsYou: BridgeNeedsYouSnapshot(
                approvals: [BridgeApprovalDTO(
                    id: existingApprovalID, kind: "command", command: "ls /Users/me",
                    sourceName: "主会话", createdAtMs: now - 10_000
                )],
                wikiHeld: [BridgeWikiHeldDTO(
                    id: "held-old", target: "notes/a.md", title: "已有投稿",
                    agent: "主会话", summaryExcerpt: "", changedLater: false
                )]
            ),
            liveRuns: [],
            serverTimeMs: now
        )
        inbox.apply(.snapshot(initialSnapshot), nowMs: now)
        let seedPlan = planner.plan(
            event: .snapshot(initialSnapshot),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now
        )
        #expect(seedPlan.post.isEmpty)

        // 新命令审批脱敏推送，并在结算后立即撤回
        let newApprovalID = UUID()
        let newApproval = BridgeApprovalDTO(
            id: newApprovalID,
            kind: "command",
            command: "curl https://api.example.com?token=secret",
            reason: "sudo rm -rf /Users/secret/file",
            targetId: chatTarget,
            sourceName: "主会话",
            createdAtMs: now + 10
        )
        inbox.apply(.approvalRequested(newApproval), nowMs: now + 10)
        let approvalPlan = planner.plan(
            event: .approvalRequested(newApproval),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 10
        )
        #expect(approvalPlan.post.count == 1)
        #expect(approvalPlan.post.first?.category == .approval)
        #expect(approvalPlan.post.first?.body == "等待命令执行审批")
        #expect(approvalPlan.post.first?.body.contains("secret") == false)

        inbox.apply(.approvalSettled(id: newApprovalID, approved: true, settledBy: "mac"), nowMs: now + 20)
        let settlePlan = planner.plan(
            event: .approvalSettled(id: newApprovalID, approved: true, settledBy: "mac"),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 20
        )
        #expect(settlePlan.removeIdentifiers == [WaiNotificationPlanner.approvalIdentifier(newApprovalID)])

        // 凭证提问绝不泄露原始提示内容
        let credID = UUID()
        let cred = BridgeUserInputDTO(
            id: credID, targetId: chatTarget, sourceName: "主会话", restrictedOnMobile: true,
            questions: [BridgeUserInputQuestion(id: "s1", header: "SSH 密码", question: "输入 /root 密码", secret: true)],
            createdAtMs: now + 30
        )
        inbox.apply(.userInputRequested(cred), nowMs: now + 30)
        let credPlan = planner.plan(
            event: .userInputRequested(cred),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 30
        )
        #expect(credPlan.post.first?.category == .restrictedCredential)
        #expect(credPlan.post.first?.body.contains("/root") == false)

        // Wiki 投稿增量新增触发通知、移除触发撤回
        let newHeld = BridgeWikiHeldDTO(
            id: "held-new", target: "notes/b.md", title: "新增架构说明",
            agent: "架构师", summaryExcerpt: "", changedLater: false
        )
        inbox.apply(.wikiHeldUpdated([newHeld]), nowMs: now + 40)
        let wikiPlan = planner.plan(
            event: .wikiHeldUpdated([newHeld]),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 40
        )
        #expect(wikiPlan.removeIdentifiers == [WaiNotificationPlanner.wikiHeldIdentifier("held-old")])
        #expect(wikiPlan.post.map(\.identifier) == [WaiNotificationPlanner.wikiHeldIdentifier("held-new")])

        // 轮次结束清洗 Markdown 摘要并去重
        let replyEvent = IslandEvent.assistantText(
            targetId: chatTarget,
            text: "## 已完成\n\n帮你跑完测试，**全部通过**。\n\n```bash\nsudo test\n```",
            truncated: false,
            createdAtMs: now + 50,
            segmentId: "seg-1",
            sealed: true
        )
        transcripts.apply(replyEvent)
        transcripts.apply(.turnEnded(targetId: chatTarget, error: nil))
        let turnPlan = planner.plan(
            event: .turnEnded(targetId: chatTarget, error: nil),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 60
        )
        #expect(turnPlan.post.count == 1)
        #expect(turnPlan.post.first?.category == .reply)
        #expect(turnPlan.post.first?.body.contains("全部通过") == true)
        #expect(turnPlan.post.first?.body.contains("[代码片段]") == true)
        #expect(turnPlan.post.first?.body.contains("**") == false)

        // 重复 turnEnded 不二次打扰
        let dupTurnPlan = planner.plan(
            event: .turnEnded(targetId: chatTarget, error: nil),
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: false,
            nowMs: now + 70
        )
        #expect(dupTurnPlan.post.isEmpty)

        // 冷启动后台唤醒时，复用持久化 notifiedIDs 仅补推未通知的新条目
        var bgPlanner = WaiNotificationPlanner(persistedNotifiedIDs: planner.notifiedIDs)
        let unseenID = UUID()
        let bgSnap = BridgeSnapshot(
            sessions: initialSnapshot.sessions,
            needsYou: BridgeNeedsYouSnapshot(
                approvals: [
                    BridgeApprovalDTO(id: existingApprovalID, kind: "command", command: "old", sourceName: "主会话", createdAtMs: now),
                    BridgeApprovalDTO(id: unseenID, kind: "permission", command: "write", sourceName: "后台任务", createdAtMs: now + 100),
                ]
            ),
            liveRuns: [],
            serverTimeMs: now + 100
        )
        var bgInbox = BridgeInboxState()
        bgInbox.apply(.snapshot(bgSnap), nowMs: now + 100)
        let bgPlan = bgPlanner.plan(
            event: .snapshot(bgSnap),
            inbox: bgInbox,
            transcripts: BridgeTranscriptReducer(),
            preferences: prefs,
            isBackgroundWake: true,
            nowMs: now + 100
        )
        #expect(bgPlan.post.map(\.identifier) == [WaiNotificationPlanner.approvalIdentifier(unseenID)])
    }

    @Test("历史首页中转缓存加密往返、密钥隔离与游标翻页编解码")
    func historyCacheAndCursor() throws {
        let staticKey = SymmetricKey(size: .bits256)
        let cacheKey = MobileBridgeCrypto.historyCacheKey(staticKey: staticKey)
        #expect(cacheKey.rawBytes != staticKey.rawBytes)

        let a = BridgeArchiveEntry(threadId: "b", title: "汇丰", updatedAtMs: 2_000, live: false)
        let b = BridgeArchiveEntry(threadId: "a", title: "阿里云", updatedAtMs: 2_000, live: false)
        let c = BridgeArchiveEntry(threadId: "z", title: "更早", updatedAtMs: 1_000, live: false)
        let cache = BridgeHistoryCache(generatedAtMs: 42, entries: [a, b], hasMore: true)
        let sealed = try MobileBridgeCrypto.seal(try JSONEncoder().encode(cache), using: cacheKey)
        let opened = try MobileBridgeCrypto.open(sealed, using: cacheKey)
        #expect(try JSONDecoder().decode(BridgeHistoryCache.self, from: opened) == cache)
        #expect(throws: (any Error).self) { try MobileBridgeCrypto.open(sealed, using: staticKey) }

        // 同一毫秒按 threadId 降序续翻，不漏不重
        let cursor = BridgeArchiveCursor(after: a)
        #expect(cursor.precedes(b))
        #expect(cursor.precedes(c))
        #expect(!cursor.precedes(a))

        let cmd = ClientCommand.archiveRequest(before: cursor, limit: 10)
        #expect(try JSONDecoder().decode(ClientCommand.self, from: JSONEncoder().encode(cmd)) == cmd)
        let page = IslandEvent.archiveList([c], firstPage: false, hasMore: false)
        #expect(try JSONDecoder().decode(IslandEvent.self, from: JSONEncoder().encode(page)) == page)
        let env = RelayEnvelope.historyCache(targetDeviceId: "iphone-1", payload: sealed.base64EncodedString())
        #expect(try JSONDecoder().decode(RelayEnvelope.self, from: JSONEncoder().encode(env)) == env)
    }
}
