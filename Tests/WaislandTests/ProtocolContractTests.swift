import AppKit
import XCTest
@testable import Waisland

final class ProtocolContractTests: XCTestCase {
    private let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: tests.appendingPathComponent("Contracts/\(name).json"))
    }

    func testMethodsMatchKernel() throws {
        let path = tests.deletingLastPathComponent().appendingPathComponent("wai/app-server-protocol/src/protocol/common.rs")
        let source = try String(contentsOf: path, encoding: .utf8)
        for method in RPCMethod.allCases {
            let token = "\"\(method.rawValue)\""
            XCTAssertTrue(source.contains("=> " + token) || source.contains("\"method\": " + token), token)
        }
    }

    func testSharedRoleDecisions() throws {
        let policy = try XCTUnwrap(IslandToolPolicy.shared)
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("roles")) as? [[Any]])
        for row in cases {
            XCTAssertEqual(row.count, 5)
            let role = try XCTUnwrap(SessionRole(rawValue: try XCTUnwrap(row[0] as? String)))
            let name = try XCTUnwrap(row[1] as? String)
            let child = try XCTUnwrap(row[2] as? Bool)
            let signal = try XCTUnwrap(row[3] as? Bool)
            XCTAssertEqual(policy.permits(name, role: role, child: child, signal: signal), row[4] as? Bool, name)
        }
    }

    @MainActor
    func testToolSurfaces() throws {
        let policy = try XCTUnwrap(IslandToolPolicy.shared)
        let all = EventKitHTTPServer.mcpTools().compactMap { $0["name"] as? String }
        XCTAssertEqual(all.count, Set(all).count)
        XCTAssertEqual(EventKitHTTPServer.wikiToolNames, ["wiki_read", "wiki_submit", "wiki_search"])
        XCTAssertTrue(all.allSatisfy { EventKitHTTPServer.isCallableOverHTTP($0) })
        XCTAssertEqual(Set(policy.tools["island_tickets"] ?? []), TicketTools.mainNames)
        XCTAssertEqual(Set(policy.tools["island_bot"] ?? []), TicketTools.botNames)
        XCTAssertEqual(Set(policy.tools["island_credentials"] ?? []), CredentialTools.names)
        XCTAssertEqual(policy.internalTools, [CredentialTools.useConfirmName: "credential_request",
                                              "internal_file_check": "internal_context"])
        XCTAssertFalse(EventKitHTTPServer.isCallableOverHTTP("internal_file_check"))
        XCTAssertFalse(EventKitHTTPServer.isCallableOverHTTP(CredentialTools.useConfirmName))
        XCTAssertTrue(Set(all).isDisjoint(with: policy.tools.values.joined()))
        let model = tests.deletingLastPathComponent().appendingPathComponent("app-desktop/Waisland/Model")
        for (group, file) in [("browser", "BrowserTools"), ("terminal", "TerminalTools"), ("sidechats", "DesktopToolDispatcher")] {
            let path = model.appendingPathComponent(file + ".swift")
            let source = try String(contentsOf: path, encoding: .utf8)
            for tool in try XCTUnwrap(policy.tools["island_" + group]) {
                XCTAssertTrue(source.contains("case \"\(tool)\""), tool)
            }
        }
    }

    func testReportBodyAndStoredHistory() throws {
        let json = String(decoding: try fixture("exec-report"), as: UTF8.self)
        let head = "<exec_report call=\"exec-7\" status=\"failed\" exit_code=\"9\" duration=\"1m2s\" format=\"json\">"
        let report = try XCTUnwrap(ExecReport(text: head + "\n" + json + "\n</exec_report>"))
        XCTAssertEqual(report.callID, "exec-7")
        XCTAssertEqual(report.status, "failed")
        XCTAssertEqual(report.exitCode, 9)
        XCTAssertEqual(report.command, "echo first\necho second")
        XCTAssertEqual(report.outputTail, "α\n</exec_report>\n命令：literal")
        XCTAssertEqual(report.logPath, "/tmp/run.log")
        XCTAssertNil(ExecReport(text: head + "{}\n</exec_report>"))
        let history = "<exec_report call=\"a\" exit_code=\"0\" duration=\"1s\">\n命令：pwd\n输出末尾：（无输出）\n</exec_report>"
        XCTAssertEqual(ExecReport(text: history)?.command, "pwd")
    }

    func testOverlayHistoryMatchesLiveSteps() throws {
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("overlay")) as? [[String: Any]])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("rollout.jsonl")
        let dir = ComputerStepHistory.directory(for: url)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let actions = rows.filter { $0["kind"] as? String == "step" }
        let lines = try actions.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try lines.joined(separator: "\n").write(to: dir.appendingPathComponent("turn.steps"), atomically: true, encoding: .utf8)
        let stored = try XCTUnwrap(ComputerStepHistory.read(thread: "t", turn: "turn", rollout: url)["a"])
        let live = actions.compactMap { row -> AgentStep? in
            guard case .step(let event) = OverlayEvent(row) else { return nil }
            var step = AppServerBridge.computerStep(event, parent: "a")
            step.imagePath = nil
            return step
        }
        XCTAssertEqual(stored, live)
        let parent = AppServerBridge.execParentStep(
            callID: "a", source: "await tools.computer({}); await tools.read({}); await tools.computer({})", state: .done)
        let mixed = SessionStore.execChildSteps(parent: parent, actions: stored)
        XCTAssertEqual(mixed.map(\.id), ["cu-1", "a#1", "cu-2"])
        XCTAssertTrue(ComputerStepHistory.read(thread: "t", turn: "../turn", rollout: url).isEmpty)
    }

    @MainActor
    func testOverlayContract() throws {
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("overlay")) as? [[String: Any]])
        let events = rows.compactMap(OverlayEvent.init)
        guard events.count == rows.count, events.count >= 4,
              case .step(let click) = events[2], case .step(let read) = events[3] else {
            return XCTFail("Missing computer steps")
        }
        let failed = AppServerBridge.computerStep(click, parent: "a")
        XCTAssertEqual(click.cell, "c")
        XCTAssertEqual(failed.id, "cu-1")
        XCTAssertEqual(click.ownerID, "a")
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.raw, #"{"action":"click","element_index":"17"}"#)
        XCTAssertEqual(failed.duration, 0.443)
        XCTAssertEqual(failed.output, "missing element")
        let step = AppServerBridge.computerStep(read, parent: "a").timed(after: nil)
        XCTAssertEqual(step.title, "读取状态 RoxyChrome")
        XCTAssertEqual(step.parentID, "a")
        XCTAssertEqual(step.duration, 0.842)
        let formatted = try XCTUnwrap(AppServerBridge.prettyJSON(["action": "get_app_state", "app": "RoxyChrome", "disable_diff": true] as [String: Any]))
        XCTAssertEqual(StepViewerView.inputText(for: step), formatted)
        XCTAssertEqual(step.output, "App: RoxyChrome\n[1] Window")
        XCTAssertEqual(step.imagePath, "/tmp/state.jpg")
        var withoutImage = rows[3]
        withoutImage.removeValue(forKey: "imagePath")
        guard case .step(let textOnly) = OverlayEvent(withoutImage) else { return XCTFail("Missing state") }
        let viewer = StepViewerNSView(step: AppServerBridge.computerStep(textOnly, parent: nil))
        func strings(_ view: NSView) -> [String] {
            if let text = view as? NSTextView { return [text.string] }
            if let label = view as? NSTextField { return [label.stringValue] }
            return view.subviews.flatMap { strings($0) }
        }
        let visible = strings(viewer)
        XCTAssertTrue(visible.contains("耗时 842 毫秒"))
        XCTAssertTrue(visible.contains(formatted))
        XCTAssertTrue(visible.contains(read.output))
        for completed in [false, true] {
            XCTAssertNil(AppServerBridge.stepSnapshot(forItem: ["type": "imageView", "id": "a-screenshot"], completed: completed))
            XCTAssertNotNil(AppServerBridge.stepSnapshot(forItem: ["type": "imageView", "id": "a"], completed: completed))
        }
        XCTAssertEqual(events, [
            .cell("c", "a", nil, "run()"), .nested("c", "b"), .step(click), .step(read),
            .progress("working"), .progress("ready"), .cellEnd("c", true, "done")
        ])
        var nested = rows[1]
        nested["tool"] = "computer"
        XCTAssertNil(OverlayEvent(nested))
        XCTAssertNil(OverlayEvent(["kind": "step", "thread": "t"]))
    }

    func testReplyShapesAndInvalidCalls() throws {
        func result(_ method: RPCMethod) -> [String: Any]? {
            ServerCall.cancel(3, method.rawValue)["result"] as? [String: Any]
        }
        XCTAssertEqual(result(.itemCommandExecutionRequestApproval)?["decision"] as? String, "cancel")
        XCTAssertEqual(result(.itemFileChangeRequestApproval)?["decision"] as? String, "cancel")
        XCTAssertEqual(result(.itemPermissionsRequestApproval)?["scope"] as? String, "turn")
        XCTAssertNotNil(result(.itemToolRequestUserInput)?["answers"])
        XCTAssertEqual(result(.islandToolCall)?["success"] as? Bool, false)
        XCTAssertEqual(result(.mcpServerElicitationRequest)?["action"] as? String, "cancel")
        let unknown = ServerCall.cancel(3, "item/unknown/requestApproval")
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)
        XCTAssertNil(IslandInvocation(["tool": "browser_fill", "arguments": [:]]))
        XCTAssertNil(IslandInvocation(["tool": "browser_fill", "callId": "c", "arguments": ["credential_hosts": 1]]))
    }

    func testClosedBackgroundStreamRejectsEvents() {
        let root = FileManager.default.temporaryDirectory
        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: root, root: root))
        XCTAssertFalse(bridge.emitBackground(.processEnded))
        let stream = AsyncStream<AppServerBridge.BackgroundEvent>.makeStream()
        bridge.backgroundListeners[UUID()] = stream.continuation
        XCTAssertTrue(bridge.emitBackground(.processEnded))
        stream.continuation.finish()
        XCTAssertFalse(bridge.emitBackground(.processEnded))
    }

    func testTurnPayloads() {
        XCTAssertNotEqual(TurnTermination(["turn": ["status": "inProgress"]]), .completed)
        XCTAssertEqual(TurnTermination(["turn": ["status": "interrupted"]]), .interrupted)
        XCTAssertEqual(TurnTermination(["turn": ["status": "completed"]]), .completed)
        let error = ["message": "failed", "additionalDetails": "detail"]
        XCTAssertEqual(TurnTermination(["turn": ["status": "failed", "error": error]]), .failed("failed\ndetail"))
        XCTAssertNil(AgentDelta(["delta": "x"]))
        XCTAssertNil(ContextUsage(["threadId": "t", "tokenUsage": ["last": [:]]]))
    }

    func testManualCompactionSettlesOnTurnStatus() async {
        let root = FileManager.default.temporaryDirectory
        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: root, root: root))
        let pair = AsyncStream<CompactionEvent>.makeStream()
        bridge.manualCompaction = (UUID(), pair.continuation)
        bridge.handleNotification("turn/started", params: ["turn": ["id": "tid"]])
        let item = ["item": ["type": "contextCompaction"], "turnId": "tid"] as [String: Any]
        bridge.handleNotification("item/started", params: item)
        bridge.handleNotification("error", params: ["willRetry": true, "turnId": "tid"])
        bridge.handleNotification("item/completed", params: item)
        XCTAssertNotNil(bridge.manualCompaction)
        bridge.handleNotification("turn/completed", params: [
            "turn": ["id": "tid", "status": "failed", "error": ["message": "失败"]]
        ])
        XCTAssertNil(bridge.manualCompaction)
        pair.continuation.finish()
        var events: [CompactionEvent] = []
        for await event in pair.stream { events.append(event) }
        XCTAssertEqual(events, [.started, .failed("失败")])
        XCTAssertTrue(bridge.endedTurnIDs.contains("tid"))
    }
}
