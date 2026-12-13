import XCTest
@testable import Waisland

@MainActor
final class BackgroundTaskStoreTests: XCTestCase {
    private var scratch: URL!
    private var chat: ChatSession!
    private var threadID = ""

    override func setUp() async throws {
        threadID = "test-\(UUID().uuidString)"
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("wai-bg-\(UUID().uuidString)")
        chat = ChatSession(role: .main, agent: EchoAgentBridge(), permissionMode: .auto)
        chat.dormantThreadID = threadID
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
        if let log = BackgroundTaskLog.url(threadID: threadID, processID: "1") {
            try? FileManager.default.removeItem(at: log.deletingLastPathComponent())
        }
    }

    private func step(_ id: String, _ state: AgentStep.State, pid: String = "1", exit: Int? = nil,
                      ago: TimeInterval = 5) -> AgentStep {
        var step = AgentStep(id: id, title: id, detail: "make", state: state)
        step.kind = .command
        step.processID = pid
        step.exitCode = exit
        step.startedAt = Date().addingTimeInterval(-ago)
        return step
    }

    private func writeLog(_ text: String, pid: String = "1") throws {
        let url = try XCTUnwrap(BackgroundTaskLog.url(threadID: threadID, processID: pid))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testForegroundCommandIsNotRecordedButLoggedOneIs() throws {
        let store = BackgroundTaskStore()
        store.observe(step("front", .running), in: chat)
        store.observe(step("front", .done, exit: 0), in: chat)
        XCTAssertTrue(store.records.isEmpty)

        store.observe(step("back", .running), in: chat)
        try writeLog("one\ntwo\n")
        store.promoteBackgrounded()
        XCTAssertEqual(store.records.map(\.status), [.running])
        XCTAssertEqual(store.owner(of: "back")?.processID, "1")
        store.observe(step("back", .failed, exit: 2), in: chat)
        XCTAssertEqual(store.records.first?.status, .failed)
        XCTAssertEqual(store.records.first?.exitCode, 2)
        XCTAssertEqual(store.records.first?.tail, "one\ntwo")
    }

    func testRunningFirstThenNewestEnded() {
        let store = BackgroundTaskStore()
        for (id, ago) in [("old-running", 900.0), ("a", 60), ("b", 30), ("new-running", 10)] {
            store.observe(step(id, .background, pid: id, ago: ago), in: chat, backgrounded: true)
        }
        store.observe(step("b", .done, exit: 0), in: chat)
        store.observe(step("a", .done, exit: 0), in: chat)
        XCTAssertEqual(store.records.map(\.id), ["new-running", "old-running", "a", "b"])
    }

    func testReportDecidesOutcome() {
        let store = BackgroundTaskStore()
        store.observe(step("w", .background), in: chat, backgrounded: true)
        store.observe(step("w", .failed, exit: 124), in: chat)
        var report = ExecReport(callID: "w", exitCode: 124, duration: "10m0s", command: "x")
        report.status = "timeout"
        store.apply(report)
        XCTAssertEqual(store.records.first?.status, .timeout)
    }

    func testRestartMarksRunningAsInterruptedAndSkipsIncognito() throws {
        let file = scratch.appendingPathComponent("records.json")
        let store = BackgroundTaskStore()
        store.attach(file: file)
        store.observe(step("kept", .background), in: chat, backgrounded: true)
        chat.memoryEnabled = false
        store.observe(step("private", .background, pid: "2"), in: chat, backgrounded: true)
        XCTAssertEqual(store.records.count, 2)
        store.flush()

        let next = BackgroundTaskStore()
        next.attach(file: file)
        XCTAssertEqual(next.records.map(\.id), ["kept"])
        XCTAssertEqual(next.records.first?.status, .interrupted)
    }

    func testCleanKeepsLastProgressAndDropsEscapes() {
        XCTAssertEqual(BackgroundTaskLog.clean("\u{1B}[32mok\u{1B}[0m\r\n10%\r50%\r\n\n"), "ok\n50%")
    }
}
