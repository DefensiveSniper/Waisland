import XCTest
@testable import Waisland

@MainActor
final class TerminalLogStoreTests: XCTestCase {
    private func tempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-term-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testDirectoryAndFilePermissionsAndPagination() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let handle = TerminalLogStore.SessionHandle(root: root, sessionLabel: "s1")
        for n in 1...5 {
            handle.appendCommand(TerminalRecorder.CommandRecord(
                n: n, command: "cmd \(n)", cwd: "/tmp",
                startedAt: Date(), endedAt: Date(), exitCode: 0,
                by: .user, output: "line1\nline2\nline3", truncated: false
            ))
        }
        handle.writeScreenSync("prompt> ")
        handle.writeStateSync(TerminalLogStore.SessionState(
            session: "s1", tabId: UUID(), cwd: "/tmp", pid: 123,
            status: .running, exitCode: nil, isAlternateScreen: false,
            isBusy: false, isSelected: true, openedByWAI: false,
            startedAt: Date(), endedAt: nil, updatedAt: Date(), dirName: handle.dirName
        ))
        handle.flush()

        let fm = FileManager.default
        let dirPerm = (try fm.attributesOfItem(atPath: handle.dir.path)[.posixPermissions] as? NSNumber)?.intValue
        let filePerm = (try fm.attributesOfItem(atPath: handle.commandsFile.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerm, 0o700)
        XCTAssertEqual(filePerm, 0o600)

        let page1 = handle.listCommands(before: nil, limit: 2)
        XCTAssertEqual(page1.map(\.n), [5, 4])
        let page2 = handle.listCommands(before: 4, limit: 2)
        XCTAssertEqual(page2.map(\.n), [3, 2])

        let read = handle.readCommand(n: 3, offset: 1, limit: 1)
        XCTAssertEqual(read?.slice, ["line2"])
        XCTAssertEqual(read?.totalLines, 3)
    }

    func testCommandFileCapDropsOldestLines() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let handle = TerminalLogStore.SessionHandle(root: root, sessionLabel: "s1")
        let payload = String(repeating: "x", count: 400)
        for n in 1...12 {
            handle.appendCommand(TerminalRecorder.CommandRecord(
                n: n, command: "cmd-\(n)", cwd: "/tmp",
                startedAt: Date(), endedAt: Date(), exitCode: 0,
                by: .user, output: payload, truncated: false
            ), maxBytes: 1500)
        }
        handle.flush()

        let attrs = try FileManager.default.attributesOfItem(atPath: handle.commandsFile.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        XCTAssertLessThanOrEqual(size, 1500)
        let remaining = handle.allCommands()
        XCTAssertFalse(remaining.isEmpty)
        XCTAssertEqual(remaining.last?.n, 12)
        XCTAssertGreaterThan(remaining.first?.n ?? 0, 1, "最旧的记录应当被裁掉")
    }

    func testPruneClosedSessionsByAgeAndTotalBytes() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        func makeSession(label: String, status: TerminalLogStore.Status, ageDays: Double, bytes: Int) -> String {
            let h = TerminalLogStore.SessionHandle(root: root, sessionLabel: label)
            let ts = now.addingTimeInterval(-ageDays * 86400)
            h.writeStateSync(TerminalLogStore.SessionState(
                session: label, tabId: UUID(), cwd: "/tmp", pid: 0,
                status: status, exitCode: 0, isAlternateScreen: false,
                isBusy: false, isSelected: false, openedByWAI: false,
                startedAt: ts, endedAt: ts, updatedAt: ts, dirName: h.dirName
            ))
            let data = Data(repeating: 0x41, count: bytes)
            TerminalLogStore.writeSecure(data, to: h.commandsFile)
            h.flush()
            return h.dirName
        }

        let oldClosed = makeSession(label: "s1", status: .closed, ageDays: 8, bytes: 100)
        let midClosed = makeSession(label: "s2", status: .closed, ageDays: 3, bytes: 600)
        let newClosed = makeSession(label: "s3", status: .closed, ageDays: 1, bytes: 600)
        let activeDir = makeSession(label: "s4", status: .running, ageDays: 10, bytes: 600)

        TerminalLogStore.pruneClosedSessions(
            root: root,
            now: now,
            maxAge: 7 * 86400,
            maxTotalBytes: 1200,
            activeDirNames: [activeDir]
        )

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(oldClosed).path), "超过 7 天的已关闭目录删掉")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(midClosed).path), "总量超限时先删较旧的已关闭目录")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(newClosed).path), "较新的已关闭目录保留在限额内")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(activeDir).path), "活跃目录绝不删")
    }
}
