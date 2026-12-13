import XCTest
@testable import Waisland

/// 真实的 `wai-hook` 进程 → 临时 socket 上的 `HookServer` → `LiveAgentRegistry`。
@MainActor
final class HookEndToEndTests: XCTestCase {
    private var dir: URL!
    private var socketPath: String!
    private var server: HookServer?
    private var registry: LiveAgentRegistry!

    /// 测试进程可能跑在某个智能体里,这些标记必须由用例显式给出。
    private static let markerKeys = ["CLAUDE_CODE_ENTRYPOINT", "TERM_PROGRAM",
                                     "__CFBundleIdentifier", "WAI_HOOK_SOCKET"]

    override func setUp() async throws {
        try await super.setUp()
        // sun_path 只有 104 字节,用系统临时目录而不是更深的路径
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        socketPath = dir.appendingPathComponent("run/h.sock").path
        registry = LiveAgentRegistry()
    }

    override func tearDown() async throws {
        server?.stop()
        server = nil
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    private func startServer() throws {
        let registry = self.registry!
        let server = HookServer(socketPath: socketPath) { registry.apply($0) }
        try server.start()
        self.server = server
    }

    private func hookBinary() throws -> URL {
        let sibling = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("wai-hook")
        if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        probe.arguments = ["swift", "build", "--show-bin-path"]
        let out = Pipe()
        probe.standardOutput = out
        try probe.run()
        probe.waitUntilExit()
        let binPath = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let built = URL(fileURLWithPath: binPath).appendingPathComponent("wai-hook")
        guard FileManager.default.isExecutableFile(atPath: built.path) else {
            throw XCTSkip("未找到 wai-hook,先运行 swift build")
        }
        return built
    }

    private struct Run {
        let status: Int32
        let stdout: Data
        let elapsed: TimeInterval
    }

    private func runHook(source: String, stdin: Data, env extra: [String: String] = [:],
                         socket: String? = nil, keepStdinOpen: Bool = false) throws -> Run {
        let process = Process()
        process.executableURL = try hookBinary()
        process.arguments = ["--source", source]
        var env = ProcessInfo.processInfo.environment
        for key in Self.markerKeys { env[key] = nil }
        env["WAI_HOOK_SOCKET"] = socket ?? socketPath
        env.merge(extra) { $1 }
        process.environment = env
        let input = dir.appendingPathComponent("stdin-\(UUID().uuidString)")
        var heldPipe: Pipe?
        if keepStdinOpen {
            let pipe = Pipe()
            pipe.fileHandleForWriting.write(stdin)
            process.standardInput = pipe
            heldPipe = pipe
        } else {
            try stdin.write(to: input)
            process.standardInput = try FileHandle(forReadingFrom: input)
        }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let start = Date()
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(start)
        withExtendedLifetime(heldPipe) {}
        return Run(status: process.terminationStatus, stdout: stdout, elapsed: elapsed)
    }

    private func send(_ source: String, _ payload: [String: Any], env: [String: String] = [:]) throws {
        let data = try JSONSerialization.data(withJSONObject: payload)
        let run = try runHook(source: source, stdin: data, env: env)
        XCTAssertEqual(run.status, 0)
        XCTAssertTrue(run.stdout.isEmpty, "wai-hook 不得向 stdout 输出")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3,
                           _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("超时:\(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func session(_ source: HookSource, _ id: String) -> LiveAgentRegistry.Session? {
        registry.sessions[.init(source: source, sessionId: id)]
    }

    // MARK: - Claude

    private func claudeBase(_ event: String, _ id: String = "c-1") -> [String: Any] {
        ["session_id": id, "transcript_path": "/tmp/none/\(id).jsonl", "cwd": "/Users/u/proj",
         "permission_mode": "default", "hook_event_name": event]
    }

    func testClaudeSessionLifecycle() async throws {
        try startServer()
        let env = ["CLAUDE_CODE_ENTRYPOINT": "cli", "TERM_PROGRAM": "iTerm.app"]

        try send("claude", claudeBase("SessionStart").merging(["source": "startup", "model": "x"]) { $1 }, env: env)
        try await waitUntil("SessionStart") { session(.claude, "c-1") != nil }
        XCTAssertEqual(session(.claude, "c-1")?.state, .idle)
        XCTAssertEqual(session(.claude, "c-1")?.entry, .cli)
        XCTAssertEqual(session(.claude, "c-1")?.cwd, "/Users/u/proj")

        try send("claude", claudeBase("UserPromptSubmit").merging(["prompt": "修一下\n登录页的 bug"]) { $1 }, env: env)
        try await waitUntil("prompt") { session(.claude, "c-1")?.state == .running }
        XCTAssertEqual(session(.claude, "c-1")?.title, "修一下 登录页的 bug")

        var pre = claudeBase("PreToolUse")
        pre["tool_name"] = "Bash"
        pre["tool_input"] = ["command": "npm test -- --watch=false", "description": "run tests"]
        pre["tool_use_id"] = "toolu_1"
        try send("claude", pre, env: env)
        try await waitUntil("PreToolUse") { session(.claude, "c-1")?.lastStep == "Bash · npm test -- --watch=false" }

        var permission = claudeBase("PermissionRequest")
        permission["tool_name"] = "Write"
        permission["tool_input"] = ["file_path": "/Users/u/proj/a.swift", "content": "x"]
        try send("claude", permission, env: env)
        try await waitUntil("PermissionRequest") { session(.claude, "c-1")?.state == .waiting }
        XCTAssertEqual(session(.claude, "c-1")?.waitingFor, "Write · /Users/u/proj/a.swift")

        var post = claudeBase("PostToolUse")
        post["tool_name"] = "Write"
        post["tool_input"] = ["file_path": "/Users/u/proj/a.swift"]
        post["tool_response"] = ["success": true]
        try send("claude", post, env: env)
        try await waitUntil("PostToolUse") { session(.claude, "c-1")?.state == .running }

        try send("claude", claudeBase("Notification").merging([
            "message": "Claude needs your permission to use Bash", "notification_type": "permission_prompt",
        ]) { $1 }, env: env)
        try await waitUntil("Notification") { session(.claude, "c-1")?.state == .waiting }

        try send("claude", claudeBase("SubagentStart").merging(["agent_id": "a1", "agent_type": "Explore"]) { $1 }, env: env)
        try await waitUntil("SubagentStart") { session(.claude, "c-1")?.subagentCount == 1 }
        try send("claude", claudeBase("SubagentStop").merging(["agent_id": "a1", "agent_type": "Explore"]) { $1 }, env: env)
        try await waitUntil("SubagentStop") { session(.claude, "c-1")?.subagentCount == 0 }

        try send("claude", claudeBase("Stop").merging(["stop_hook_active": false]) { $1 }, env: env)
        try await waitUntil("Stop") { session(.claude, "c-1")?.state == .idle }

        try send("claude", claudeBase("SessionEnd").merging(["reason": "prompt_input_exit"]) { $1 }, env: env)
        try await waitUntil("SessionEnd") { session(.claude, "c-1")?.state == .ended }
        registry.sweep(now: Date().addingTimeInterval(60))
        XCTAssertNil(session(.claude, "c-1"))
        XCTAssertEqual(server?.droppedLineCount, 0)
    }

    func testEntryMarkersFromEnvironment() async throws {
        try startServer()
        try send("claude", claudeBase("SessionStart", "desk"),
                 env: ["CLAUDE_CODE_ENTRYPOINT": "claude-desktop",
                       "__CFBundleIdentifier": "com.anthropic.claudefordesktop"])
        try send("claude", claudeBase("SessionStart", "term"),
                 env: ["CLAUDE_CODE_ENTRYPOINT": "cli"])
        try send("claude", claudeBase("SessionStart", "ide"),
                 env: ["CLAUDE_CODE_ENTRYPOINT": "cli", "TERM_PROGRAM": "vscode"])
        try await waitUntil("three sessions") { registry.sessions.count == 3 }
        XCTAssertEqual(session(.claude, "desk")?.entry, .claudeDesktop)
        XCTAssertEqual(session(.claude, "term")?.entry, .cli)
        XCTAssertEqual(session(.claude, "ide")?.entry, .ide)
    }

    // MARK: - Codex

    func testCodexSessionWithOriginatorAndPermission() async throws {
        try startServer()
        let transcript = dir.appendingPathComponent("rollout-x.jsonl")
        try (#"{"timestamp":"2026-11-04T10:00:00Z","type":"session_meta","payload":{"id":"x-1","originator":"Codex Desktop","source":"vscode","cwd":"/Users/u/proj"}}"#
             + "\n" + #"{"type":"turn_context","payload":{}}"# + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        func codex(_ event: String) -> [String: Any] {
            ["session_id": "x-1", "turn_id": "t1", "transcript_path": transcript.path,
             "cwd": "/Users/u/proj", "hook_event_name": event, "model": "gpt-6", "permission_mode": "default"]
        }
        let env = ["__CFBundleIdentifier": "com.openai.codex"]
        try send("codex", codex("SessionStart").merging(["source": "startup"]) { $1 }, env: env)
        try await waitUntil("Codex SessionStart") { session(.codex, "x-1") != nil }
        XCTAssertEqual(session(.codex, "x-1")?.entry, .codexApp)

        var pre = codex("PreToolUse")
        pre["tool_name"] = "Bash"
        pre["tool_use_id"] = "call_1"
        pre["tool_input"] = ["command": ["bash", "-lc", "cargo test -p core"]]
        try send("codex", pre, env: env)
        try await waitUntil("Codex PreToolUse") { session(.codex, "x-1")?.state == .running }
        XCTAssertEqual(session(.codex, "x-1")?.lastStep, "Bash · bash -lc cargo test -p core")

        var permission = codex("PermissionRequest")
        permission["tool_name"] = "Bash"
        permission["tool_input"] = ["command": "rm -rf build"]
        try send("codex", permission, env: env)
        try await waitUntil("Codex PermissionRequest") { session(.codex, "x-1")?.state == .waiting }

        try send("codex", codex("Stop").merging(["stop_hook_active": false, "last_assistant_message": NSNull()]) { $1 }, env: env)
        try await waitUntil("Codex Stop") { session(.codex, "x-1")?.state == .idle }
    }

    // MARK: - DeepSeek

    func testDeepSeekSessionIgnoresChildSubagentIds() async throws {
        try startServer()
        func dsh(_ event: String, _ id: String = "d-1") -> [String: Any] {
            ["session_id": id, "transcript_path": "", "cwd": "/Users/u/proj", "hook_event_name": event]
        }
        try send("deepseek", dsh("SessionStart").merging(["source": "startup"]) { $1 })
        try send("deepseek", dsh("UserPromptSubmit").merging(["prompt": "整理依赖"]) { $1 })
        var pre = dsh("PreToolUse")
        pre["tool_name"] = "read_file"
        pre["tool_input"] = ["path": "package.json"]
        try send("deepseek", pre)
        try send("deepseek", dsh("SubagentStart", "child-9").merging(["agent_id": "child-9", "agent_type": "general-purpose"]) { $1 })
        try await waitUntil("dsh PreToolUse") { session(.deepseek, "d-1")?.lastStep == "read_file · package.json" }
        XCTAssertEqual(session(.deepseek, "d-1")?.entry, .deepseekHarness)
        XCTAssertEqual(session(.deepseek, "d-1")?.title, "整理依赖")
        XCTAssertNil(session(.deepseek, "child-9"), "dsh 的子智能体事件带子会话 id,不能变成一个新会话")
        try send("deepseek", dsh("Stop"))
        try await waitUntil("dsh Stop") { session(.deepseek, "d-1")?.state == .idle }
    }

    // MARK: - 永不阻塞

    func testNoServerExitsZeroQuicklyAndSilently() throws {
        let payload = try JSONSerialization.data(withJSONObject: claudeBase("PreToolUse"))
        let run = try runHook(source: "claude", stdin: payload,
                              socket: dir.appendingPathComponent("absent/h.sock").path)
        XCTAssertEqual(run.status, 0)
        XCTAssertTrue(run.stdout.isEmpty)
        XCTAssertLessThan(run.elapsed, 1.0)
    }

    func testMalformedInputExitsZero() async throws {
        try startServer()
        for garbage in ["{{not json", "", "[1,2,3]", "{\"hook_event_name\":\"Stop\"}", String(repeating: "\u{1}", count: 5000)] {
            let run = try runHook(source: "codex", stdin: Data(garbage.utf8))
            XCTAssertEqual(run.status, 0, garbage)
            XCTAssertTrue(run.stdout.isEmpty)
        }
        let unknownSource = try runHook(source: "cursor", stdin: try JSONSerialization.data(withJSONObject: claudeBase("Stop")))
        XCTAssertEqual(unknownSource.status, 0)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(registry.sessions.isEmpty)
    }

    func testStdinNeverClosedStillExitsWithinDeadline() throws {
        let run = try runHook(source: "claude", stdin: Data("{\"hook_event_name\":".utf8), keepStdinOpen: true)
        XCTAssertEqual(run.status, 0)
        XCTAssertTrue(run.stdout.isEmpty)
        XCTAssertLessThan(run.elapsed, 1.5)
    }

    /// 超过 1 MB 的载荷被截断后,靠排在前面的元数据字段照样上报。
    func testOversizedPayloadStillReported() async throws {
        try startServer()
        var post = claudeBase("PostToolUse", "big")
        post["tool_name"] = "Read"
        post["tool_input"] = ["file_path": "/Users/u/proj/huge.log"]
        post["tool_response"] = ["content": String(repeating: "x", count: 1_500_000)]
        let data = try JSONSerialization.data(withJSONObject: post)
        // 字典序列化顺序不定;按宿主的真实顺序把元数据放在前面
        let head = #"{"session_id":"big","cwd":"/Users/u/proj","hook_event_name":"PostToolUse","tool_name":"Read","#
        let body = Data(head.utf8) + data.dropFirst()
        let run = try runHook(source: "claude", stdin: body)
        XCTAssertEqual(run.status, 0)
        try await waitUntil("oversized") { session(.claude, "big")?.state == .running }
        XCTAssertEqual(session(.claude, "big")?.lastStep, "Read")
    }

    // MARK: - 服务端分帧

    func testServerDropsBadAndOversizedLinesButKeepsGoodOnes() async throws {
        try startServer()
        let good = #"{"v":1,"source":"claude","event":"SessionStart","session_id":"raw-1"}"#
        let oversized = String(repeating: "a", count: HookServer.maxLineBytes + 10)
        let payload = "not json\n" + oversized + "\n" + #"{"source":"nope","event":"x","session_id":"y"}"#
            + "\n" + good + "\n" + #"{"source":"claude","event":"Stop","session_id":"raw-1"}"#
        try writeRaw(Data(payload.utf8))
        try await waitUntil("raw lines") { session(.claude, "raw-1")?.state == .idle && server!.droppedLineCount == 3 }
        XCTAssertEqual(registry.sessions.count, 1)
    }

    func testSocketPermissionsAndStaleSocketReplaced() throws {
        try startServer()
        var st = stat()
        XCTAssertEqual(stat(socketPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(stat((socketPath as NSString).deletingLastPathComponent, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)

        // 第二个实例在第一个活着时不抢
        let second = HookServer(socketPath: socketPath) { _ in }
        XCTAssertThrowsError(try second.start()) { XCTAssertEqual($0 as? HookServer.StartError, .alreadyRunning) }

        // 留下一个没人监听的残留 socket 文件,重启时被替换
        server?.stop()
        server = nil
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(fd)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertNoThrow(try startServer())
    }

    private func writeRaw(_ data: Data) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(rc, 0)
        var offset = 0
        let bytes = Array(data)
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, $0.count - offset) }
            guard n > 0 else { break }
            offset += n
        }
    }
}
