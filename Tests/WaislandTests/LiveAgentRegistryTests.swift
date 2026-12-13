import XCTest
@testable import Waisland

/// 事件 → 会话状态的映射规则,时间全部注入,不依赖真实时钟。
@MainActor
final class LiveAgentRegistryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ name: String, _ source: HookSource = .claude, id: String = "s",
                       _ configure: (inout HookEvent) -> Void = { _ in }) -> HookEvent {
        var e = HookEvent(source: source, event: name, sessionId: id, cwd: "/p")
        configure(&e)
        return e
    }

    private func state(_ r: LiveAgentRegistry, _ source: HookSource = .claude, id: String = "s")
    -> LiveAgentRegistry.Session? {
        r.sessions[.init(source: source, sessionId: id)]
    }

    func testTransitionTable() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("SessionStart") { $0.sessionSource = "startup" }, now: t0)
        XCTAssertEqual(state(r)?.state, .idle)
        XCTAssertEqual(state(r)?.startedAt, t0)

        r.apply(event("UserPromptSubmit") { $0.prompt = String(repeating: "长", count: 100) }, now: t0 + 1)
        XCTAssertEqual(state(r)?.state, .running)
        XCTAssertEqual(state(r)?.title?.count, LiveAgentRegistry.titleLimit)
        r.apply(event("UserPromptSubmit") { $0.prompt = "第二句" }, now: t0 + 2)
        XCTAssertTrue(state(r)?.title?.hasPrefix("长") == true, "标题只取第一条提示词")

        r.apply(event("PreToolUse") { $0.toolName = "Grep"; $0.toolSummary = "TODO" }, now: t0 + 3)
        XCTAssertEqual(state(r)?.lastStep, "Grep · TODO")
        r.apply(event("PermissionRequest") { $0.toolName = "Bash"; $0.toolSummary = "rm x" }, now: t0 + 4)
        XCTAssertEqual(state(r)?.state, .waiting)
        XCTAssertEqual(r.waiting.map(\.sessionId), ["s"])
        r.apply(event("PostToolUseFailure") { $0.toolName = "Bash"; $0.toolSummary = "rm x" }, now: t0 + 5)
        XCTAssertEqual(state(r)?.state, .running)
        XCTAssertNil(state(r)?.waitingFor)

        r.apply(event("PreCompact"), now: t0 + 6)
        XCTAssertEqual(state(r)?.state, .running)
        r.apply(event("SessionStart") { $0.sessionSource = "compact" }, now: t0 + 7)
        XCTAssertEqual(state(r)?.state, .running, "压缩后的 SessionStart 不结束这一轮")

        r.apply(event("StopFailure"), now: t0 + 8)
        XCTAssertEqual(state(r)?.state, .idle)
        XCTAssertEqual(state(r)?.lastEventAt, t0 + 8)

        r.apply(event("SessionEnd") { $0.reason = "logout" }, now: t0 + 9)
        XCTAssertEqual(state(r)?.state, .ended)
        r.sweep(now: t0 + 9 + r.endedLinger - 0.1)
        XCTAssertNotNil(state(r))
        r.sweep(now: t0 + 9 + r.endedLinger)
        XCTAssertNil(state(r))
    }

    func testNotificationTypes() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("Stop"), now: t0)
        r.apply(event("Notification") { $0.notificationType = "idle_prompt"; $0.message = "waiting for input" }, now: t0 + 1)
        XCTAssertEqual(state(r)?.state, .idle, "空闲提醒不是等你确认")
        r.apply(event("Notification") { $0.notificationType = "auth_success" }, now: t0 + 2)
        XCTAssertEqual(state(r)?.state, .idle)
        r.apply(event("Notification") { $0.notificationType = "elicitation_dialog"; $0.message = "MCP 要输入" }, now: t0 + 3)
        XCTAssertEqual(state(r)?.state, .waiting)
        XCTAssertEqual(state(r)?.waitingFor, "MCP 要输入")
        r.apply(event("UserPromptSubmit"), now: t0 + 4)
        r.apply(event("Notification") { $0.message = "旧版本没有类型字段" }, now: t0 + 5)
        XCTAssertEqual(state(r)?.state, .waiting)
    }

    func testQuestionToolsCountAsWaiting() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("PreToolUse") { $0.toolName = "AskUserQuestion" }, now: t0)
        XCTAssertEqual(state(r)?.state, .waiting)
        r.apply(event("PostToolUse") { $0.toolName = "AskUserQuestion" }, now: t0 + 1)
        XCTAssertEqual(state(r)?.state, .running)
    }

    func testSubagentEventsOnlyAdjustExistingSessions() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("SubagentStart") { $0.agentId = "a" }, now: t0)
        XCTAssertNil(state(r), "子智能体事件不新建会话")
        r.apply(event("PreToolUse") { $0.agentId = "a"; $0.toolName = "Read" }, now: t0)
        XCTAssertNil(state(r))

        r.apply(event("UserPromptSubmit") { $0.prompt = "主任务" }, now: t0)
        r.apply(event("SubagentStart") { $0.agentId = "a" }, now: t0 + 1)
        r.apply(event("SubagentStart") { $0.agentId = "b" }, now: t0 + 1)
        XCTAssertEqual(state(r)?.subagentCount, 2)
        r.apply(event("UserPromptSubmit") { $0.agentId = "a"; $0.prompt = "子任务" }, now: t0 + 2)
        XCTAssertEqual(state(r)?.title, "主任务")
        r.apply(event("Stop") { $0.agentId = "a" }, now: t0 + 3)
        XCTAssertEqual(state(r)?.state, .running, "子智能体的 Stop 不让主会话空闲")
        r.apply(event("SubagentStop") { $0.agentId = "a" }, now: t0 + 4)
        r.apply(event("SubagentStop") { $0.agentId = "b" }, now: t0 + 4)
        r.apply(event("SubagentStop") { $0.agentId = "c" }, now: t0 + 4)
        XCTAssertEqual(state(r)?.subagentCount, 0)
    }

    func testLateJoinAndSessionEndForUnknownSession() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("SessionEnd", id: "gone"), now: t0)
        XCTAssertTrue(r.sessions.isEmpty)
        r.apply(event("PostToolUse", id: "late") { $0.toolName = "Edit" }, now: t0)
        XCTAssertEqual(state(r, id: "late")?.state, .running, "WAI 晚于会话启动时,第一条事件就把会话补上")
    }

    func testStaleSessionsExpire() {
        let r = LiveAgentRegistry(staleAfter: 30 * 60, originatorReader: { _ in nil })
        r.apply(event("PermissionRequest", id: "old"), now: t0)
        r.apply(event("UserPromptSubmit", id: "fresh"), now: t0 + 29 * 60)
        r.sweep(now: t0 + 30 * 60)
        XCTAssertNil(state(r, id: "old"))
        XCTAssertNotNil(state(r, id: "fresh"))
        XCTAssertEqual(r.ordered.map(\.sessionId), ["fresh"])
    }

    func testEndedSessionRevivesOnNewActivity() {
        let r = LiveAgentRegistry(originatorReader: { _ in nil })
        r.apply(event("SessionEnd"), now: t0)
        r.apply(event("UserPromptSubmit"), now: t0)
        r.apply(event("SessionEnd"), now: t0 + 1)
        r.apply(event("SessionStart") { $0.sessionSource = "resume" }, now: t0 + 2)
        XCTAssertEqual(state(r)?.state, .idle)
        r.sweep(now: t0 + 60)
        XCTAssertNotNil(state(r))
    }

    func testClaudeEntryValues() {
        typealias R = LiveAgentRegistry
        XCTAssertEqual(R.claudeEntry(entrypoint: "claude-desktop", termProgram: nil, bundleId: nil), .claudeDesktop)
        XCTAssertEqual(R.claudeEntry(entrypoint: "claude-vscode", termProgram: nil, bundleId: nil), .ide)
        XCTAssertEqual(R.claudeEntry(entrypoint: "cli", termProgram: "Apple_Terminal", bundleId: "com.apple.Terminal"), .cli)
        XCTAssertEqual(R.claudeEntry(entrypoint: "cli", termProgram: nil, bundleId: "com.jetbrains.intellij"), .ide)
        XCTAssertEqual(R.claudeEntry(entrypoint: "sdk-cli", termProgram: "vscode", bundleId: nil), .ide)
        XCTAssertEqual(R.claudeEntry(entrypoint: nil, termProgram: nil, bundleId: nil), .cli)
        XCTAssertEqual(R.claudeEntry(entrypoint: "sdk-ts", termProgram: nil, bundleId: nil), .other)
    }

    func testCodexEntryFromOriginator() {
        typealias R = LiveAgentRegistry
        XCTAssertEqual(R.codexEntry(originator: "Codex Desktop", termProgram: nil, bundleId: nil), .codexApp)
        XCTAssertEqual(R.codexEntry(originator: "codex_work_desktop", termProgram: nil, bundleId: nil), .codexApp)
        XCTAssertEqual(R.codexEntry(originator: "codex_vscode", termProgram: nil, bundleId: nil), .ide)
        XCTAssertEqual(R.codexEntry(originator: "codex-tui", termProgram: "iTerm.app", bundleId: nil), .cli)
        XCTAssertEqual(R.codexEntry(originator: "codex_exec", termProgram: nil, bundleId: nil), .cli)
        XCTAssertEqual(R.codexEntry(originator: nil, termProgram: nil, bundleId: "com.openai.codex"), .codexApp)
        XCTAssertEqual(R.codexEntry(originator: "claudian", termProgram: nil, bundleId: nil), .other)
    }

    /// Codex 的会话文件首轮后才出现:先按环境标记临时判定,读到 originator 后更正,之后不再读文件。
    func testCodexEntryResolvedOnceTranscriptAppears() {
        var reads = 0
        var available = false
        let r = LiveAgentRegistry(originatorReader: { _ in
            reads += 1
            return available ? "codex_vscode" : nil
        })
        r.apply(event("SessionStart", .codex) { $0.transcriptPath = "/x.jsonl" }, now: t0)
        XCTAssertEqual(state(r, .codex)?.entry, .cli)
        XCTAssertEqual(reads, 1)
        available = true
        r.apply(event("UserPromptSubmit", .codex) { $0.transcriptPath = "/x.jsonl" }, now: t0 + 1)
        XCTAssertEqual(state(r, .codex)?.entry, .ide)
        r.apply(event("Stop", .codex) { $0.transcriptPath = "/x.jsonl" }, now: t0 + 2)
        XCTAssertEqual(reads, 2)
    }

    func testCodexOriginatorReaderReadsFirstLineOnly() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let meta = #"{"type":"session_meta","payload":{"id":"1","originator":"codex-tui","base_instructions":"\#(String(repeating: "x", count: 100_000))"}}"#
        try (meta + "\n" + #"{"type":"session_meta","payload":{"originator":"other"}}"# + "\n")
            .write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(LiveAgentRegistry.codexOriginator(transcriptPath: file.path), "codex-tui")
        XCTAssertNil(LiveAgentRegistry.codexOriginator(transcriptPath: "/nonexistent/rollout.jsonl"))
    }

    func testHookEventDecodesWireFormat() throws {
        let line = #"{"v":1,"source":"codex","event":"PreToolUse","session_id":"x","tool_name":"Bash","tool_summary":"ls","pid":12,"ppid":11,"ts":1793784670538,"entrypoint":"cli","term_program":"vscode","bundle_id":"b","unknown_future_key":true}"#
        let event = try XCTUnwrap(HookEvent.decode(line: Data(line.utf8)))
        XCTAssertEqual(event.source, .codex)
        XCTAssertEqual(event.toolSummary, "ls")
        XCTAssertEqual(event.ppid, 11)
        XCTAssertEqual(event.entrypoint, "cli")
        XCTAssertNil(HookEvent.decode(line: Data(#"{"source":"codex","event":"Stop","session_id":""}"#.utf8)))
        XCTAssertNil(HookEvent.decode(line: Data(#"{"source":"pi","event":"Stop","session_id":"x"}"#.utf8)))
    }
}
