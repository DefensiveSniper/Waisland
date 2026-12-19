import XCTest
@testable import Waisland

/// 轮中报错的渲染回归:报错前已流出的正文必须保留,报错挂成回复末尾的报错卡(`turnError`),不进正文——
/// 更早的行为是 setReply 直接把整个气泡换成报错文案,半截输出全部丢失。
@MainActor
final class TurnErrorRenderingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // 静音测试环境:不播音效、不发系统通知;bypass 钥匙串避免授权框卡死(已知坑)。
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    /// 固定事件序列桥:按序吐完给定事件即收流。
    private struct ScriptedBridge: AgentBridge {
        let events: [AgentEvent]
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    /// 跑一轮固定事件序列,返回助手气泡最终文本与报错卡上的原文。
    private func runTurn(_ events: [AgentEvent]) async throws -> (text: String, error: String?) {
        let vm = IslandViewModel()
        vm.agent = ScriptedBridge(events: events)
        let chat = vm.activeChat
        vm.input = "问个问题"
        vm.submit()
        for _ in 0..<300 where chat.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.isBusy, "turn 应正常收尾")
        return (chat.messages.last?.text ?? "", chat.messages.last?.turnError?.raw)
    }

    func testInterruptedKeepsStreamedTextWithoutRetryCard() async throws {
        let result = try await runTurn([.token("部分正文"), .interrupted])
        XCTAssertEqual(result.text, "部分正文")
        XCTAssertNil(result.error)
    }

    /// 核心回归:token 流到一半报错 → 半截正文保留,报错进报错卡。
    func testErrorKeepsStreamedTextAndShowsCard() async throws {
        let result = try await runTurn([.token("写了"), .token("一半的回答"), .error("网关断流"), .done])
        XCTAssertEqual(result.text, "写了一半的回答")
        XCTAssertEqual(result.error, "网关断流")
    }

    /// 一个字都没出就报错 → 空回复也留着,只有报错卡。
    func testErrorOnEmptyBubbleKeepsCard() async throws {
        let result = try await runTurn([.error("启动失败"), .done])
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.error, "启动失败")
    }

    /// error 通知与 turn.status=failed 带同一文案连发两次 → 卡上只记一条。
    func testDuplicateErrorIsDeduplicated() async throws {
        let result = try await runTurn([.token("正文"), .error("同一个错"), .error("同一个错"), .done])
        XCTAssertEqual(result.error, "同一个错")
    }

    /// 报错后 item/completed 的权威正文整段替换 → 正文换成权威的,报错卡还在。
    func testAuthoritativeReplaceKeepsErrorCard() async throws {
        let result = try await runTurn([.token("流式"), .error("工具失败"), .replaceText("权威正文"), .done])
        XCTAssertEqual(result.text, "权威正文")
        XCTAssertEqual(result.error, "工具失败")
    }

    // MARK: - 端到端复现(真实 AppServerBridge + 假内核子进程,非 mock 桥)

    /// 起真实 bridge 连「turn 中途报错」假内核跑一轮,返回助手气泡最终文本与报错卡上的原文。
    /// 事件走完整解析链:JSON-RPC 行协议 → handleNotification → 文本装配器 → VM 渲染。
    private func runRealBridgeTurn(viaTurnFailed: Bool) async throws -> (text: String, error: String?) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-midturn-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("server.sh")
        try TestAppServer.writeMidTurnFailure(at: server, viaTurnFailed: viaTurnFailed)

        let vm = IslandViewModel()
        vm.agent = AppServerBridge(config: TestAppServer.config(binaryURL: server, root: root))
        defer { vm.center.shutdownAllSessions() }
        let chat = vm.activeChat
        vm.input = "问个问题"
        vm.submit()
        for _ in 0..<500 where chat.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.isBusy, "turn 应正常收尾")
        return (chat.messages.last?.text ?? "", chat.messages.last?.turnError?.raw)
    }

    /// 失败终态保留流式正文，报错进报错卡。
    func testRealBridgeTurnFailedKeepsStreamedText() async throws {
        let result = try await runRealBridgeTurn(viaTurnFailed: true)
        XCTAssertEqual(result.text, "写了一半的回答")
        XCTAssertEqual(result.error, "上游断流(模拟)")
    }

    /// 另一条报错路径:不重试的 `error` 通知 + `turn/completed` → 同样保留正文。
    func testRealBridgeErrorNotificationKeepsStreamedText() async throws {
        let result = try await runRealBridgeTurn(viaTurnFailed: false)
        XCTAssertEqual(result.text, "写了一半的回答")
        XCTAssertEqual(result.error, "上游断流(模拟)")
    }
}
