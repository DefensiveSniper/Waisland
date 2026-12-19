import XCTest
@testable import Waisland

/// 双 bridge 并发读取回归（多会话并行 = 每会话一个 app-server 子进程）。
///
/// 病根（2026-07-24 双会话实锤）：`FileHandle.bytes` 的所有实例共享 Foundation 的
/// **全局串行 IOActor**（AsyncBytesIOActorQueue），且对管道做阻塞 read()——第一个会话
/// 完成后其 stdout 静默，reader 的阻塞读把队列永久占死，第二个会话已到达的
/// turn/completed 永远读不到，UI 恒卡「思考中…」。修复 = readabilityHandler
/// （每个 FileHandle 独立回调队列）。本测试在修复前超时失败，修复后秒过。
/// 最小假 app-server（多个测试文件共用）：带 id 的请求按原 id 回应；turn/start 额外补发
/// turn/completed 通知（模拟真实内核「响应立即返回、完成靠通知」的协定），之后保持挂着（空闲管道）。
enum TestAppServer {
    static func config(binaryURL: URL, root: URL) -> AppServerBridge.Config {
        AppServerBridge.Config(
            binaryURL: binaryURL,
            workingDirectory: root,
            model: "test-model",
            baseURL: "http://provider.test/v1",
            apiKey: nil,
            wireApi: "responses",
            anthropicBeta: nil,
            instructionsFile: nil,
            permission: .auto
        )
    }

    static func write(at scriptURL: URL) throws {
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          # 注意:JSONSerialization 把 / 转义成 \\/ ,行内实为 "turn\\/start"——按前缀 "turn 匹配。
          case "$line" in
            *'"turn'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              printf '{"method":"turn/completed","params":{"turn":{"id":"T-%s"}}}\\n' "$id"
              ;;
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptURL.path)
    }

    /// 「带处理步骤」假内核:turn/start 后依次发 命令 item started→completed、
    /// webSearch item completed、正文 delta、turn/completed —— 端到端验证
    /// item 生命周期 → AgentStep 的完整解析链(running 行被终态行覆盖、文本水位)。
    static func writeStepTurn(at scriptURL: URL) throws {
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          case "$line" in
            *'"turn'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              printf '{"method":"item/started","params":{"turnId":"T-%s","item":{"type":"commandExecution","id":"cmd-1","command":"pytest -q","status":"inProgress","commandActions":[]}}}\\n' "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"commandExecution","id":"cmd-1","command":"pytest -q","status":"completed","exitCode":0,"aggregatedOutput":"45 passed","commandActions":[]}}}\\n' "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"webSearch","id":"ws-1","query":"swift nstextview"}}}\\n' "$id"
              printf '{"method":"item/agentMessage/delta","params":{"turnId":"T-%s","itemId":"m1","delta":"结论如下"}}\\n' "$id"
              printf '{"method":"turn/completed","params":{"turn":{"id":"T-%s"}}}\\n' "$id"
              ;;
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptURL.path)
    }

    /// 「多 circle」假内核:工具A → 正文段1(delta+completed 封板) → 工具B → 正文段2 →
    /// turn/completed。端到端验证封板序列、步骤的 circle 归属与流式尾巴清空。
    static func writeMultiCircleTurn(at scriptURL: URL) throws {
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          case "$line" in
            *'"turn'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"commandExecution","id":"cmd-1","command":"rg taint","status":"completed","exitCode":0,"commandActions":[]}}}\\n' "$id"
              printf '{"method":"item/agentMessage/delta","params":{"turnId":"T-%s","itemId":"m1","delta":"先看结论"}}\\n' "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"agentMessage","id":"m1","text":"先看结论"}}}\\n' "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"webSearch","id":"ws-1","query":"lookaround cjk"}}}\\n' "$id"
              printf '{"method":"item/agentMessage/delta","params":{"turnId":"T-%s","itemId":"m2","delta":"补充说明"}}\\n' "$id"
              printf '{"method":"item/completed","params":{"turnId":"T-%s","item":{"type":"agentMessage","id":"m2","text":"补充说明"}}}\\n' "$id"
              printf '{"method":"turn/completed","params":{"turn":{"id":"T-%s"}}}\\n' "$id"
              ;;
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptURL.path)
    }

    /// 「turn 中途报错」假内核:turn/start 先流两段 agentMessage delta,再按真实协议收尾——
    /// viaTurnFailed=true 走 `turn.status=failed`(error 在 params.turn.error.message);
    /// false 走不重试的 `error` 通知 + `turn/completed`(内核对非致命错误的实际序列)。
    /// 用于端到端复现「报错覆盖已流出正文」:事件走真实 AppServerBridge 解析链,非 mock 桥。
    static func writeMidTurnFailure(at scriptURL: URL, viaTurnFailed: Bool) throws {
        let tail = viaTurnFailed
            ? #"printf '{"method":"turn/completed","params":{"turn":{"status":"failed","id":"T-%s","error":{"message":"上游断流(模拟)"}}}}\n' "$id""#
            : #"printf '{"method":"error","params":{"turnId":"T-%s","willRetry":false,"error":{"message":"上游断流(模拟)"}}}\n' "$id""# + "\n      " +
              #"printf '{"method":"turn/completed","params":{"turn":{"id":"T-%s"}}}\n' "$id""#
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          case "$line" in
            *'"turn'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              printf '{"method":"item/agentMessage/delta","params":{"turnId":"T-%s","itemId":"m1","delta":"写了"}}\\n' "$id"
              printf '{"method":"item/agentMessage/delta","params":{"turnId":"T-%s","itemId":"m1","delta":"一半的回答"}}\\n' "$id"
              \(tail)
              ;;
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptURL.path)
    }
}

final class BridgeReaderConcurrencyTests: XCTestCase {

    /// 消费一轮 reply 直到 .done，带超时保护（挂死时 fail 而非拖死整个测试进程）。
    private func runTurnExpectingDone(_ bridge: AppServerBridge, label: String) async {
        let exp = expectation(description: label)
        let task = Task {
            for await event in bridge.reply(to: "ping") {
                if case .done = event { exp.fulfill(); break }
                if case .error(let m) = event { XCTFail("\(label) errored: \(m)") }
            }
        }
        await fulfillment(of: [exp], timeout: 10)
        task.cancel()
    }

    /// 核心不变式：第一个 bridge 跑完一轮进入空闲（其管道静默）后，
    /// 第二个 bridge 的完成事件必须照常送达——两个 reader 互不排队。
    func testSecondBridgeReceivesDoneWhileFirstBridgeIdles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-reader-concurrency-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let s1 = root.appendingPathComponent("server-1.sh")
        let s2 = root.appendingPathComponent("server-2.sh")
        try TestAppServer.write(at: s1)
        try TestAppServer.write(at: s2)

        let b1 = AppServerBridge(config: TestAppServer.config(binaryURL: s1, root: root))
        let b2 = AppServerBridge(config: TestAppServer.config(binaryURL: s2, root: root))
        defer { b1.shutdown(); b2.shutdown() }

        // 第一轮：bridge1 完成后其 reader 进入长期空闲（旧实现在此占死全局 IOActor）。
        await runTurnExpectingDone(b1, label: "bridge1 first turn done")
        // 第二轮：bridge2 的 turn/completed 必须在超时内到达。
        await runTurnExpectingDone(b2, label: "bridge2 turn done while bridge1 idles")
        // 加一轮回访：bridge1 仍然活着且可继续对话（reader 未被误伤）。
        await runTurnExpectingDone(b1, label: "bridge1 second turn done")
    }
}
