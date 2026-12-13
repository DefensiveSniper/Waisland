import XCTest
@testable import Waisland

/// 退出岛时子进程回收的回归。
///
/// 病根（2026-09-01 实测）：`stopServer()` 只发 SIGTERM。内核派生的命令进程 `setsid`
/// 过、不在内核的进程组里，而默认处置的信号不跑析构函数——命令会脱离成孤儿继续执行，
/// 工作区被改完但没人记录结果，模型下次 resume 只看到内核合成的 "aborted"，很可能重跑。
/// 正解 = 先关 stdin 写端，让内核走「无连接即退出」的正常路径。
final class SessionShutdownTests: XCTestCase {

    /// 读到 stdin EOF 才落标记再退出的假内核：只有真收到 EOF 会写出标记，被信号打死则什么都不留。
    private func writeEofAwareServer(at url: URL, marker: URL) throws {
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        printf 'saw-eof' > "\(marker.path)"
        exit 0
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// 既不理会 EOF 也吞掉 SIGTERM 的假内核，用来验证升级到 SIGKILL 的兜底。
    private func writeUnresponsiveServer(at url: URL) throws {
        let script = """
        #!/bin/sh
        trap '' TERM INT
        while IFS= read -r line; do
          case "$line" in
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{"thread":{"id":"thread-test"}}}\\n' "$id"
              ;;
          esac
        done
        while :; do sleep 1; done
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func makeRoot(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// 起 bridge 并等到线程建好(子进程在跑、握手完成)再开始收尾;启动途中叫停会取消这次启动。
    private func startAndBeginShutdown(_ bridge: AppServerBridge) async -> AppServerBridge.ShutdownToken? {
        let turn = Task { for await _ in bridge.reply(to: "ping") {} }
        defer { turn.cancel() }
        for _ in 0..<200 where bridge.currentThreadID == nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return bridge.beginShutdown()
    }

    /// 核心不变式：收尾走的是关写端，不是先开枪。内核因此能跑完自己的析构逻辑。
    func testShutdownClosesStdinSoServerExitsOnEof() async throws {
        let root = try makeRoot("shutdown-eof")
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("server.sh")
        let marker = root.appendingPathComponent("eof.marker")
        try writeEofAwareServer(at: script, marker: marker)

        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let started = await startAndBeginShutdown(bridge)
        let victim = try XCTUnwrap(started, "启动后应拿得到待回收的子进程")
        AppServerBridge.awaitShutdown(victim, grace: 5)

        XCTAssertFalse(victim.process.isRunning, "子进程应已退出")
        XCTAssertEqual(victim.process.terminationStatus, 0, "应是自行退出而非被信号打死")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "内核必须是读到 stdin EOF 才退的——没有标记说明它是被信号杀的")
    }

    /// 兜底不变式：内核卡住不退时，收尾仍在有限时间内结束（SIGTERM → SIGKILL）。
    func testShutdownEscalatesWhenServerIgnoresEofAndSigterm() async throws {
        let root = try makeRoot("shutdown-escalate")
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("server.sh")
        try writeUnresponsiveServer(at: script)

        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let token = await startAndBeginShutdown(bridge)
        let victim = try XCTUnwrap(token, "启动后应拿得到待回收的子进程")

        let started = Date()
        AppServerBridge.awaitShutdown(victim, grace: 0.3)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(victim.process.isRunning, "吞掉 EOF 与 SIGTERM 的进程必须被 SIGKILL 收掉")
        XCTAssertLessThan(elapsed, 5, "收尾必须在有限时间内结束，不能挂住退出流程")
    }
}
