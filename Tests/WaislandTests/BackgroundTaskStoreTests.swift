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
        XCTAssertEqual(store.owner(of: BackgroundTaskStore.key("back", in: chat))?.processID, "1")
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
        XCTAssertEqual(store.records.map { String($0.id.split(separator: ":").last!) }, ["new-running", "old-running", "a", "b"])
    }

    func testReportDecidesOutcome() {
        let store = BackgroundTaskStore()
        store.observe(step("w", .background), in: chat, backgrounded: true)
        store.observe(step("w", .failed, exit: 124), in: chat)
        var report = ExecReport(callID: "w", exitCode: 124, duration: "10m0s", command: "x")
        report.status = "timeout"
        store.apply(report, in: chat)
        XCTAssertEqual(store.records.first?.status, .timeout)
        XCTAssertEqual(store.records.first?.duration, 600)
    }

    func testReportBeforeStepsStaysTerminalAcrossRestart() throws {
        let file = scratch.appendingPathComponent("records.json")
        let store = BackgroundTaskStore()
        store.attach(file: file)
        let key = BackgroundTaskStore.key("early", in: chat)
        let report = ExecReport(callID: "early", exitCode: 0, duration: "4.2s", command: "make", outputTail: "ok")
        XCTAssertTrue(store.apply(report, in: chat))
        XCTAssertFalse(store.apply(report, in: chat))
        store.observe(step("early", .running), in: chat)
        store.observe(step("early", .background), in: chat, backgrounded: true)
        store.observe(step("early", .failed, exit: 1), in: chat)
        XCTAssertNil(store.owner(of: key))
        XCTAssertFalse(store.requestStop(key))
        XCTAssertEqual(store.records.map(\.id), [key])
        let record = try XCTUnwrap(store.records.first)
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(record.duration, 4.2)
        XCTAssertEqual(record.exitCode, 0)
        XCTAssertEqual(record.tail, "ok")
        store.flush()
        let restored = BackgroundTaskStore()
        restored.attach(file: file)
        XCTAssertFalse(restored.apply(report, in: chat))
        XCTAssertEqual(restored.records, [record])
    }

    func testReportOverridesLocalDurationAndPreservesStepDurationWhenMissing() {
        let store = BackgroundTaskStore()
        store.observe(step("known", .running, ago: 200), in: chat)
        let report = ExecReport(callID: "known", exitCode: 0, duration: "4.2s", command: "make")
        XCTAssertTrue(store.apply(report, in: chat))
        XCTAssertEqual(store.records.first?.duration, 4.2)
        store.observe(step("other", .background), in: chat, backgrounded: true)
        var end = step("other", .done, exit: 0)
        end.duration = 9
        store.observe(end, in: chat)
        let missing = ExecReport(callID: "other", exitCode: 0, duration: "", command: "make")
        XCTAssertTrue(store.apply(missing, in: chat))
        XCTAssertEqual(store.records.first?.duration, 9)
    }

    func testRunningTasksCannotEvictRecentReportDeduplication() {
        let store = BackgroundTaskStore()
        for i in 0..<BackgroundTaskStore.limit {
            store.observe(step("live-\(i)", .background, pid: String(i)), in: chat, backgrounded: true)
        }
        let report = ExecReport(callID: "early", exitCode: 0, duration: "1s", command: "make")
        XCTAssertTrue(store.apply(report, in: chat))
        XCTAssertFalse(store.apply(report, in: chat))
        store.observe(step("early", .background), in: chat, backgrounded: true)
        XCTAssertEqual(store.records.count, BackgroundTaskStore.limit)
        XCTAssertNil(store.owner(of: BackgroundTaskStore.key("early", in: chat)))
    }

    func testEarlyIncognitoReportStaysInMemory() {
        let file = scratch.appendingPathComponent("records.json")
        let store = BackgroundTaskStore()
        store.attach(file: file)
        chat.memoryEnabled = false
        let report = ExecReport(callID: "private", exitCode: 0, duration: "1s", command: "make")
        XCTAssertTrue(store.apply(report, in: chat))
        XCTAssertFalse(store.apply(report, in: chat))
        XCTAssertEqual(store.records.count, 1)
        store.flush()
        let restored = BackgroundTaskStore()
        restored.attach(file: file)
        XCTAssertTrue(restored.records.isEmpty)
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
        XCTAssertEqual(next.records.map(\.id), [BackgroundTaskStore.key("kept", in: chat)])
        XCTAssertEqual(next.records.first?.status, .interrupted)
    }

    func testSameCallInTwoThreadsAndStopFailure() {
        let store = BackgroundTaskStore()
        let other = ChatSession(role: .side, agent: EchoAgentBridge(), permissionMode: .auto)
        for session in [chat!, other] { store.observe(step("same", .background), in: session, backgrounded: true) }
        let key = BackgroundTaskStore.key("same", in: chat)
        XCTAssertTrue(store.requestStop(key))
        XCTAssertFalse(store.requestStop(key))
        XCTAssertTrue(store.stopFailed(key))
        let report = ExecReport(callID: "same", exitCode: 0, duration: "1s", command: "x")
        XCTAssertTrue(store.apply(report, in: chat))
        XCTAssertFalse(store.apply(report, in: chat))
        store.observe(step("same", .failed, exit: 1), in: chat)
        XCTAssertEqual(store.records.filter(\.isRunning).count, 1)
        XCTAssertFalse(store.records.contains(where: \.stoppedByUser))
        XCTAssertTrue(store.owner(of: BackgroundTaskStore.key("same", in: other))?.chat === other)
    }

    func testCleanKeepsLastProgressAndDropsEscapes() {
        XCTAssertEqual(BackgroundTaskLog.clean("\u{1B}[32mok\u{1B}[0m\r\n10%\r50%\r\n\n"), "ok\n50%")
    }
}
