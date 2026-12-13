import XCTest
@testable import Waisland

final class SessionTitleGeneratorTests: XCTestCase {

    // MARK: - Input preparation

    func testPrepareSourceSimplifiesMentionsCodeBlocksAndLongText() throws {
        let raw = """
            帮我看下 @空间 news-board「科技新闻」 ~/.wai/spaces/news-board 的报错：
            ```swift
            \(String(repeating: "let line = 1\n", count: 40))
            ```
            还有 @浏览器标签 t1「Swift 文档」 https://docs.swift.org/very/long/url 里的说明。
            """
        let prepared = try XCTUnwrap(SessionTitleGenerator.prepareSource(userText: raw))
        XCTAssertTrue(prepared.contains("「科技新闻」"))
        XCTAssertTrue(prepared.contains("「Swift 文档」"))
        XCTAssertFalse(prepared.contains("~/.wai/spaces/news-board"))
        XCTAssertFalse(prepared.contains("https://docs.swift.org"))
        XCTAssertTrue(prepared.contains("[代码片段]"))

        let longPrefix = String(repeating: "日志输出内容", count: 90)
        let tailQuestion = "请问这个空指针异常怎么修？"
        let clipped = try XCTUnwrap(SessionTitleGenerator.prepareSource(userText: longPrefix + tailQuestion))
        XCTAssertTrue(clipped.contains("…"))
        XCTAssertTrue(clipped.hasSuffix(tailQuestion))
    }

    func testPrepareSourceHandlesAttachmentsOnlyAndEmptyInput() {
        XCTAssertNil(SessionTitleGenerator.prepareSource(userText: "   \n  "))
        let attOnly = SessionTitleGenerator.prepareSource(
            userText: "",
            imageCount: 2,
            filePaths: ["/tmp/report.pdf", "/tmp/data.csv", "/tmp/extra.txt"]
        )
        XCTAssertEqual(attOnly, "[附 2 张图片]\n[附文件：report.pdf、data.csv 等 3 个文件]")
    }

    // MARK: - Output cleaning

    func testCleanTitleStripsThinkBlocksJsonPrefixesQuotesAndPunctuation() {
        XCTAssertEqual(
            SessionTitleGenerator.cleanTitle("<think>先分析一下主题\n再压缩成短语</think>\n标题：「桌面端浮层主题适配」。"),
            "桌面端浮层主题适配"
        )
        XCTAssertEqual(
            SessionTitleGenerator.cleanTitle("{\"title\": \"**Fix Swift Concurrency Warning!**\"}"),
            "Fix Swift Concurrency Warning"
        )
        XCTAssertEqual(
            SessionTitleGenerator.cleanTitle("```\n# 《侧聊自动命名方案》\n第二行说明\n```"),
            "侧聊自动命名方案"
        )
        XCTAssertNil(SessionTitleGenerator.cleanTitle("<think>只有未闭合的思考没有正文"))
        XCTAssertNil(SessionTitleGenerator.cleanTitle("抱歉，我无法为此生成标题。"))
        XCTAssertNil(SessionTitleGenerator.cleanTitle("I'm sorry, I cannot help with that."))

        let longCJK = String(repeating: "测", count: 30)
        XCTAssertEqual(SessionTitleGenerator.cleanTitle(longCJK)?.count, 20)
    }

    // MARK: - Wire requests & reply extraction

    func testBuildRequestAndExtractReplyAcrossAllThreeWireAPIs() throws {
        // 1. Anthropic Messages
        let anthropicCfg = ToolModelConfiguration(
            model: "claude-haiku-4-5",
            baseURL: "https://api.anthropic.com/v1/",
            apiKey: "sk-ant-test",
            wireAPI: "anthropic",
            anthropicBeta: "context-1m-2025-08-07"
        )
        let antReq = try XCTUnwrap(SessionTitleGenerator.buildRequest(preparedSource: "优化构建速度", config: anthropicCfg))
        XCTAssertEqual(antReq.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(antReq.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertEqual(antReq.value(forHTTPHeaderField: "anthropic-beta"), "context-1m-2025-08-07")
        XCTAssertNil(antReq.value(forHTTPHeaderField: "Authorization"))

        let antResp = Data(#"{"content":[{"type":"thinking","thinking":"..."},{"type":"text","text":"优化构建速度"}]}"#.utf8)
        XCTAssertEqual(SessionTitleGenerator.extractReply(from: antResp, wireAPI: "anthropic"), "优化构建速度")

        // 2. Chat Completions + SSE fallback
        let chatCfg = ToolModelConfiguration(
            model: "gemini-2.5-flash",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            apiKey: "sk-chat-test",
            wireAPI: "chat",
            anthropicBeta: nil
        )
        let chatReq = try XCTUnwrap(SessionTitleGenerator.buildRequest(preparedSource: "排查代理超时", config: chatCfg))
        XCTAssertEqual(chatReq.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
        XCTAssertEqual(chatReq.value(forHTTPHeaderField: "Authorization"), "Bearer sk-chat-test")
        let chatBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(chatReq.httpBody)) as? [String: Any])
        XCTAssertNil(chatBody["max_tokens"])

        let chatSSE = Data("data: {\"choices\":[{\"delta\":{\"content\":\"排查\"}}]}\ndata: {\"choices\":[{\"delta\":{\"content\":\"代理超时\"}}]}\ndata: [DONE]\n".utf8)
        XCTAssertEqual(SessionTitleGenerator.extractReply(from: chatSSE, wireAPI: "chat"), "排查代理超时")

        // 3. Responses API + strict gateway fields + SSE fallback
        let respCfg = ToolModelConfiguration(
            model: "gpt-5-mini",
            baseURL: "https://api.openai.com/v1",
            apiKey: "sk-resp-test",
            wireAPI: "responses",
            anthropicBeta: nil
        )
        let respReq = try XCTUnwrap(SessionTitleGenerator.buildRequest(preparedSource: "Swift 并发测试", config: respCfg))
        XCTAssertEqual(respReq.url?.absoluteString, "https://api.openai.com/v1/responses")
        let respBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(respReq.httpBody)) as? [String: Any])
        XCTAssertEqual(respBody["include"] as? [String], ["reasoning.encrypted_content"])
        XCTAssertNotNil(respBody["prompt_cache_key"] as? String)
        XCTAssertNotNil(respBody["input"] as? [[String: Any]])

        let respJSON = Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"Swift 并发测试"}]}]}"#.utf8)
        XCTAssertEqual(SessionTitleGenerator.extractReply(from: respJSON, wireAPI: "responses"), "Swift 并发测试")

        let respSSE = Data("""
            event: response.output_text.delta
            data: {"type":"response.output_text.delta","delta":"Swift "}

            event: response.output_text.delta
            data: {"type":"response.output_text.delta","delta":"并发测试"}
            """.utf8)
        XCTAssertEqual(SessionTitleGenerator.extractReply(from: respSSE, wireAPI: "responses"), "Swift 并发测试")

        // 4. Rejects insecure remote HTTP with API key
        let insecureCfg = ToolModelConfiguration(
            model: "gpt-4o-mini",
            baseURL: "http://remote.example.com/v1",
            apiKey: "sk-secret",
            wireAPI: "chat",
            anthropicBeta: nil
        )
        XCTAssertNil(SessionTitleGenerator.buildRequest(preparedSource: "hi", config: insecureCfg))
    }

    func testBackgroundSummaryConfigPrefersDedicatedSummaryProviderAndFallsBackToChat() {
        let suite = "SessionTitleConfigTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("https://chat.example.com/v1", forKey: SettingsKeys.baseURL)
        defaults.set("gpt-5", forKey: SettingsKeys.model)
        defaults.set("responses", forKey: SettingsKeys.wireApi)

        let fallback = ToolModelEnvironment.backgroundSummaryConfig(defaults: defaults)
        XCTAssertEqual(fallback.baseURL, "https://chat.example.com/v1")
        XCTAssertEqual(fallback.model, "gpt-5")
        XCTAssertEqual(fallback.wireAPI, "responses")

        defaults.set("https://summary.example.com/v1", forKey: SettingsKeys.skysightBaseURL)
        defaults.set("gemini-2.5-flash", forKey: SettingsKeys.skysightModel)
        defaults.set("chat", forKey: SettingsKeys.skysightWireApi)

        let dedicated = ToolModelEnvironment.backgroundSummaryConfig(defaults: defaults)
        XCTAssertEqual(dedicated.baseURL, "https://summary.example.com/v1")
        XCTAssertEqual(dedicated.model, "gemini-2.5-flash")
        XCTAssertEqual(dedicated.wireAPI, "chat")
    }

    // MARK: - Parallel first-turn orchestration

    /// 模拟可控时序的内核桥：允许测试控制 `.turnStarted` 与结束时机并记录 `renameThread`。
    private final class MockTurnBridge: AgentBridge, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<AgentEvent>.Continuation?
        private var buffered: [AgentEvent] = []
        private var renamedList: [String] = []

        var renamed: [String] {
            lock.withLock { renamedList }
        }

        func reply(to message: String) -> AsyncStream<AgentEvent> {
            reply(inputItems: [.text(message)])
        }

        func reply(inputItems: [AgentInputItem]) -> AsyncStream<AgentEvent> {
            AsyncStream { cont in
                let queued: [AgentEvent] = self.lock.withLock {
                    self.continuation = cont
                    let pending = self.buffered
                    self.buffered = []
                    return pending
                }
                for ev in queued { cont.yield(ev) }
            }
        }

        func emit(_ event: AgentEvent) {
            let target: AsyncStream<AgentEvent>.Continuation? = lock.withLock {
                if let c = continuation { return c }
                buffered.append(event)
                return nil
            }
            target?.yield(event)
        }

        func finish() {
            let target: AsyncStream<AgentEvent>.Continuation? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            target?.yield(.done)
            target?.finish()
        }

        func cancel() { finish() }
        func resetSession() {}
        func renameThread(_ name: String) async throws {
            recordRename(name)
        }

        private func recordRename(_ name: String) {
            lock.withLock { renamedList.append(name) }
        }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() { lock.withLock { value += 1 } }
        var current: Int { lock.withLock { value } }
    }

    private final class Gate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var pending: T?

        func wait() async -> T {
            await withCheckedContinuation { cont in
                lock.lock()
                if let value = pending {
                    pending = nil
                    lock.unlock()
                    cont.resume(returning: value)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }

        func resolve(_ value: T) {
            lock.lock()
            if let cont = continuation {
                continuation = nil
                lock.unlock()
                cont.resume(returning: value)
            } else {
                pending = value
                lock.unlock()
            }
        }
    }

    @MainActor
    func testParallelTitleArrivingAfterTurnStartedUpdatesUIAndPersists() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-title-after-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let gate = Gate<String?>()
        let callCount = AtomicCounter()
        center.titleGenerator = { _ in
            callCount.increment()
            return await gate.wait()
        }

        let bridge = MockTurnBridge()
        let chat = ChatSession(role: .side, agent: bridge, permissionMode: .auto)
        center.chatSessions.append(chat)

        center.runAgentTurn(on: chat, userBubble: "帮我排查一下 macOS 上 Swift 并发死锁的问题",
                            agentInput: [.text("帮我排查一下 macOS 上 Swift 并发死锁的问题")])
        // 标题未返回前立刻显示首条消息截断占位
        XCTAssertTrue(chat.displayTitle.hasPrefix("帮我排查一下"))

        bridge.emit(.turnStarted(threadID: "thr-after", turnID: "turn-1"))
        try? await Task.sleep(nanoseconds: 30_000_000)

        // 主回复尚未结束时，并行标题返回即刻刷新并落盘
        gate.resolve("「排查 Swift 并发死锁」。")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(chat.customTitle, "排查 Swift 并发死锁")
        XCTAssertEqual(chat.displayTitle, "排查 Swift 并发死锁")
        XCTAssertEqual(bridge.renamed, ["排查 Swift 并发死锁"])
        XCTAssertEqual(callCount.current, 1)

        bridge.finish()
        try? await Task.sleep(nanoseconds: 30_000_000)

        // 第二轮不再重复触发标题生成
        center.runAgentTurn(on: chat, userBubble: "顺便帮我写个单测", agentInput: [.text("顺便帮我写个单测")])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(callCount.current, 1)
        bridge.finish()
    }

    @MainActor
    func testParallelTitleArrivingBeforeTurnStartedFlushesWhenThreadStarts() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-title-before-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        center.titleGenerator = { _ in "整理季度 OKR 指标" }

        let bridge = MockTurnBridge()
        let chat = ChatSession(role: .side, agent: bridge, permissionMode: .auto)
        center.chatSessions.append(chat)

        center.runAgentTurn(on: chat, userBubble: "帮我梳理 Q4 的 OKR 指标",
                            agentInput: [.text("帮我梳理 Q4 的 OKR 指标")])
        try? await Task.sleep(nanoseconds: 50_000_000)

        // 标题先于 .turnStarted 返回：UI 已更新，等待 threadID 落盘
        XCTAssertEqual(chat.customTitle, "整理季度 OKR 指标")
        XCTAssertEqual(chat.pendingThreadTitleSync, "整理季度 OKR 指标")
        XCTAssertTrue(bridge.renamed.isEmpty)

        // .turnStarted 到达后自动把暂存标题同步写入线程名
        bridge.emit(.turnStarted(threadID: "thr-before", turnID: "turn-1"))
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(chat.pendingThreadTitleSync)
        XCTAssertEqual(bridge.renamed, ["整理季度 OKR 指标"])
        bridge.finish()
    }

    @MainActor
    func testManualRenameCancelsAndBlocksInFlightAutoTitle() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-title-manual-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let gate = Gate<String?>()
        center.titleGenerator = { _ in await gate.wait() }

        let bridge = MockTurnBridge()
        let chat = ChatSession(role: .side, agent: bridge, permissionMode: .auto)
        center.chatSessions.append(chat)

        center.runAgentTurn(on: chat, userBubble: "帮我优化启动性能", agentInput: [.text("帮我优化启动性能")])
        bridge.emit(.turnStarted(threadID: "thr-manual", turnID: "turn-1"))
        try? await Task.sleep(nanoseconds: 30_000_000)

        // 用户在自动标题返回前手动改名
        center.renameSideChat(threadID: "thr-manual", open: chat, to: "启动加速专项")
        gate.resolve("自动生成的旧标题")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(chat.customTitle, "启动加速专项")
        XCTAssertTrue(bridge.renamed.isEmpty, "自动标题不得在手动改名后写回线程")
        bridge.finish()
    }

    @MainActor
    func testMainSessionAndExplicitTopicSkipAutoTitleAndFailureFallsBack() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-title-skip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let calls = AtomicCounter()
        center.titleGenerator = { _ in
            calls.increment()
            return nil
        }

        // 1. 主会话不触发自动标题
        center.runAgentTurn(on: center.mainChat, userBubble: "主会话消息", agentInput: [.text("主会话消息")])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(calls.current, 0)

        // 2. 显式 /side 话题跳过自动生成并在 .turnStarted 时落盘
        let explicitBridge = MockTurnBridge()
        let explicitChat = ChatSession(role: .side, agent: explicitBridge, permissionMode: .auto)
        explicitChat.setManualTitle("周报草稿", needsThreadSync: true)
        center.chatSessions.append(explicitChat)
        center.runAgentTurn(on: explicitChat, userBubble: "先列一下本周产出", agentInput: [.text("先列一下本周产出")])
        explicitBridge.emit(.turnStarted(threadID: "thr-explicit", turnID: "turn-1"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.current, 0)
        XCTAssertEqual(explicitBridge.renamed, ["周报草稿"])
        explicitBridge.finish()

        // 3. 摘要模型失败时静默保留首条消息占位
        let failBridge = MockTurnBridge()
        let failChat = ChatSession(role: .side, agent: failBridge, permissionMode: .auto)
        center.chatSessions.append(failChat)
        center.runAgentTurn(on: failChat, userBubble: "帮我检查证书过期时间", agentInput: [.text("帮我检查证书过期时间")])
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.current, 1)
        XCTAssertNil(failChat.customTitle)
        XCTAssertEqual(failChat.displayTitle, "帮我检查证书过期时间")
        failBridge.finish()
    }
}
