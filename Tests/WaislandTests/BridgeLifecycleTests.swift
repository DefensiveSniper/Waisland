import XCTest
@testable import Waisland

/// 桥接层生命周期:起轮中被停、重置时在飞的恢复、中断后的压缩状态。假内核把收到的每一行记进日志。
final class BridgeLifecycleTests: XCTestCase {

    /// 带 id 的请求按原 id 回应;压缩请求额外补发 turn/started,模拟压缩轮开跑。
    private func writeLoggingServer(at url: URL, log: URL) throws {
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "\(log.path)"
          case "$line" in
            *'compact'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{}}\\n' "$id"
              printf '{"method":"turn/started","params":{"turn":{"id":"C-%s"}}}\\n' "$id"
              ;;
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"},"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              ;;
          esac
        done
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func makeBridge(_ name: String) throws -> (AppServerBridge, log: URL, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wai-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("server.sh")
        let log = root.appendingPathComponent("received.log")
        try writeLoggingServer(at: script, log: log)
        return (AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root)), log, root)
    }

    private func received(_ log: URL) -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

    private func waitUntil(_ cond: @escaping () -> Bool) async {
        for _ in 0..<200 where !cond() { try? await Task.sleep(nanoseconds: 25_000_000) }
    }

    /// 起进程、建线程期间就被停:这一轮不发给内核,回复流正常结束。
    func testStopBeforeTurnStartNeverReachesTheKernel() async throws {
        let (bridge, log, root) = try makeBridge("stop-starting")
        defer { bridge.shutdown(); try? FileManager.default.removeItem(at: root) }

        let stream = bridge.reply(to: "ping")
        bridge.interrupt()
        for await _ in stream {}

        await waitUntil { bridge.currentThreadID != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(received(log).contains("turn\\/start"), "被停掉的轮不应发出 turn/start")

        // 停过之后照常能起下一轮。
        let next = Task { for await _ in bridge.reply(to: "again") {} }
        await waitUntil { self.received(log).contains("turn\\/start") }
        next.cancel()
        XCTAssertTrue(received(log).contains("turn\\/start"))
    }

    /// 重置时还在飞的后台恢复,回来后不把旧线程绑回去。
    func testResetDuringResumeDoesNotRebindTheOldThread() async throws {
        let (bridge, log, root) = try makeBridge("reset-warmup")
        defer { bridge.shutdown(); try? FileManager.default.removeItem(at: root) }

        bridge.beginResume(id: "thread-old")
        bridge.reset()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(bridge.currentThreadID)
        XCTAssertFalse(received(log).contains("thread-old"), "已作废的恢复不该再发给内核")
    }

    /// 压缩轮开跑后被中断:压缩订阅当场结束,之后可以再次压缩。
    func testInterruptEndsManualCompactionSoItCanRunAgain() async throws {
        let (bridge, log, root) = try makeBridge("compact-stop")
        defer { bridge.shutdown(); try? FileManager.default.removeItem(at: root) }

        try await bridge.resumeThread(id: "thread-test")
        let first = try await bridge.compactThread()
        await waitUntil { self.received(log).contains("compact") }
        try await Task.sleep(nanoseconds: 200_000_000)   // 等 turn/started 被读到,压缩轮 id 就位
        bridge.interrupt()
        for await _ in first {}

        await waitUntil { self.received(log).contains("turn\\/interrupt") }
        XCTAssertTrue(received(log).contains("turn\\/interrupt"))
        _ = try await bridge.compactThread()
    }

    func testYieldedCellCompletesInNextTurnAndKeepsLateChild() async throws {
        let (bridge, _, root) = try makeBridge("cell-turn")
        defer { bridge.shutdown(); try? FileManager.default.removeItem(at: root) }
        try await bridge.resumeThread(id: "thread-test")
        var events = bridge.backgroundEvents().makeAsyncIterator()
        bridge.handleNotification("turn/started", params: ["turnId": "first"])
        guard bridge.ownsTurn("first") else { return XCTFail("未接管首轮") }
        bridge.registerCodeModeCell(cellID: "1", callID: "outer", description: "脚本", source: "text(42)")
        bridge.registerCodeModeNested(callID: "exec-child", cellID: "1")
        bridge.handleNotification("turn/completed", params: ["turnId": "first"])
        bridge.handleNotification("turn/started", params: ["turnId": "next"])
        guard bridge.ownsTurn("next") else { return XCTFail("未接管下一轮") }
        bridge.finishCodeModeCell(cellID: "1", ok: true, output: "42")
        bridge.finishCodeModeCell(cellID: "1", ok: false)
        bridge.handleNotification("item/completed", params: [
            "turnId": "next", "item": ["id": "exec-child", "type": "commandExecution",
                                       "command": "pwd", "status": "completed"]
        ])
        bridge.handleNotification("turn/completed", params: ["turnId": "next"])
        guard case .kernelTurnStarted? = await events.next(),
              case .kernelTurnStarted(let stream)? = await events.next() else {
            return XCTFail("回合事件不完整")
        }
        var steps: [AgentStep] = []
        for await event in stream {
            if case .step(let step) = event { steps.append(step) }
        }
        XCTAssertEqual(steps.map { $0.id }, ["outer", "exec-child"])
        XCTAssertEqual(steps.first?.raw, "text(42)")
        XCTAssertEqual(steps.first?.output, "42")
        XCTAssertEqual(steps.last?.parentID, "outer")
        XCTAssertNil(bridge.parentCallID(forNested: "exec-child"))
    }

    func testCellLifetimeAndLateNestedCompletion() {
        var index = AppServerBridge.CodeModeIndex()
        let cell = AppServerBridge.CodeModeCell(callID: "outer", description: "运行", source: "text(1)")
        index.start("1", cell: cell)
        XCTAssertNil(index.bind("exec-child", to: "1"))
        index.endTurn()
        XCTAssertEqual(index.cells["1"]?.source, "text(1)")
        XCTAssertEqual(index.parent(of: "exec-child", completed: false), "outer")
        XCTAssertEqual(index.finish("1", streaming: true)?.source, "text(1)")
        XCTAssertNil(index.finish("1", streaming: true))
        XCTAssertTrue(index.cells.isEmpty)
        XCTAssertEqual(index.parent(of: "exec-child", completed: true), "outer")
        XCTAssertTrue(index.nested.isEmpty)
    }

    func testCellAndNestedEventsCanArriveDuringOrAfterCompletion() {
        var index = AppServerBridge.CodeModeIndex()
        XCTAssertNil(index.bind("a", to: "cell"))
        XCTAssertNil(index.reconcile("a"))
        let cell = AppServerBridge.CodeModeCell(callID: "parent", description: nil, source: "text(1)")
        XCTAssertEqual(index.start("cell", cell: cell), ["a"])
        XCTAssertNil(index.parent(of: "b", completed: true))
        XCTAssertNil(index.bind("b", to: "cell"))
        XCTAssertEqual(index.reconcile("b"), "parent")
        XCTAssertNil(index.bind("c", to: "cell"))
        XCTAssertNotNil(index.finish("cell", streaming: false))
        XCTAssertTrue(index.nested.isEmpty)
    }

    func testCompletedCellsReleaseSourcesAndExpireUnmatchedChildren() {
        var index = AppServerBridge.CodeModeIndex()
        for i in 0..<10_000 {
            let id = String(i)
            index.start(id, cell: .init(callID: id, description: id, source: "text(\(id))"))
            XCTAssertNil(index.reconcile("exec-" + id))
            XCTAssertEqual(index.bind("exec-" + id, to: id), id)
            XCTAssertNil(index.bind("other-" + id, to: id))
            XCTAssertNotNil(index.finish(id, streaming: true))
            if i % 100 == 99 { index.endTurn() }
        }
        XCTAssertTrue(index.cells.isEmpty)
        XCTAssertTrue(index.nested.isEmpty)
    }

    func testResetDiscardsYieldedCellBindings() async throws {
        let (bridge, _, root) = try makeBridge("cell-reset")
        defer { bridge.shutdown(); try? FileManager.default.removeItem(at: root) }
        try await bridge.resumeThread(id: "thread-test")
        bridge.registerCodeModeCell(cellID: "1", callID: "outer", description: nil, source: "yield_control()")
        bridge.registerCodeModeNested(callID: "child", cellID: "1")
        XCTAssertEqual(bridge.parentCallID(forNested: "child"), "outer")
        bridge.reset()
        XCTAssertNil(bridge.parentCallID(forNested: "child"))
    }
}
