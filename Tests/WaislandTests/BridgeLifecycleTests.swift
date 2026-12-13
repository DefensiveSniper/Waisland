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
}
