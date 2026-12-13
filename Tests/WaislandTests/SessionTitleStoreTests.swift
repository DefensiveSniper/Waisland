import SQLite3
import XCTest
@testable import Waisland

final class SessionTitleStoreTests: XCTestCase {
    /// thread store 必须能按线程 ID 读回 `/rename` 写入的正式名称。
    func testReadsCanonicalThreadTitles() throws {
        let databaseURL = temporaryURL(extension: "sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        try createThreadDatabase(at: databaseURL,
                                 rows: [("thread-1", "修复grok注册机"),
                                        ("thread-2", "")])

        XCTAssertEqual(ThreadTitleStore.titles(from: databaseURL),
                       ["thread-1": "修复grok注册机"])
    }

    /// 会话列表必须优先展示 thread store 名称，而不是 JSONL 中的首条用户消息。
    func testSessionListUsesRenamedThreadTitle() throws {
        let root = temporaryURL(extension: nil)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollout = root.appendingPathComponent("rollout.jsonl")
        let jsonl = """
        {"type":"session_meta","payload":{"id":"thread-1","timestamp":"2026-07-17T01:00:22.000Z","originator":"wai-island"}}
        {"type":"turn_context","payload":{"model":"gpt-5.6"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"修一下本机的 grok-reg，第一步好像出错了"}}
        """
        try jsonl.write(to: rollout, atomically: true, encoding: .utf8)

        let sessions = SessionStore.list(
            roots: [root],
            threadTitles: ["thread-1": "修复grok注册机"]
        )

        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.title, "修复grok注册机")
    }

    /// 未设置正式名称的会话仍使用首条用户消息作为可发现的列表预览。
    func testSessionListUsesFirstMessageWhenThreadTitleIsMissing() throws {
        let root = temporaryURL(extension: nil)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollout = root.appendingPathComponent("rollout.jsonl")
        let jsonl = """
        {"type":"session_meta","payload":{"id":"thread-2","timestamp":"2026-07-17T01:00:22.000Z","originator":"wai-island"}}
        {"type":"turn_context","payload":{"model":"gpt-5.6"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"普通会话的第一条消息"}}
        """
        try jsonl.write(to: rollout, atomically: true, encoding: .utf8)

        let sessions = SessionStore.list(roots: [root], threadTitles: [:])

        XCTAssertEqual(sessions.first?.title, "普通会话的第一条消息")
    }

    /// 会话列表应按 rollout 最近一次写入时间排序，而不是按 session_meta 创建时间排序。
    func testSessionListSortsByLastActivityTime() throws {
        let root = temporaryURL(extension: nil)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let olderCreated = root.appendingPathComponent("older-created.jsonl")
        let newerCreated = root.appendingPathComponent("newer-created.jsonl")
        try writeSummaryRollout(to: olderCreated,
                                id: "thread-old",
                                startedAt: "2026-07-01T01:00:00.000Z")
        try writeSummaryRollout(to: newerCreated,
                                id: "thread-new",
                                startedAt: "2026-07-22T01:00:00.000Z")

        let olderCreatedLastActivity = Date(timeIntervalSince1970: 1_784_854_800) // 2026-07-24
        let newerCreatedLastActivity = Date(timeIntervalSince1970: 1_784_768_400) // 2026-07-23
        try setModificationDate(olderCreatedLastActivity, for: olderCreated)
        try setModificationDate(newerCreatedLastActivity, for: newerCreated)

        let sessions = SessionStore.list(roots: [root], threadTitles: [:])

        XCTAssertEqual(sessions.map(\.id), ["thread-old", "thread-new"])
        XCTAssertEqual(sessions.first?.lastActivityAt, olderCreatedLastActivity)
    }

    /// 创建独立临时路径，测试结束后由调用方删除，避免污染仓库或用户数据。
    private func temporaryURL(extension pathExtension: String?) -> URL {
        var url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-session-title-\(UUID().uuidString)")
        if let pathExtension { url.appendPathExtension(pathExtension) }
        return url
    }

    /// 写入只包含列表摘要所需字段的最小 rollout 文件。
    private func writeSummaryRollout(to url: URL, id: String, startedAt: String) throws {
        let jsonl = """
        {"type":"session_meta","payload":{"id":"\(id)","timestamp":"\(startedAt)","originator":"wai-island"}}
        {"type":"turn_context","payload":{"model":"gpt-5.6"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"测试会话"}}
        """
        try jsonl.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 为排序测试设置 rollout 的最后写入时间。
    private func setModificationDate(_ date: Date, for url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// 创建最小 threads 表并写入测试标题，结构只覆盖本模块实际读取的字段。
    private func createThreadDatabase(at url: URL,
                                      rows: [(id: String, title: String)]) throws {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            throw NSError(domain: "SessionTitleStoreTests", code: 1)
        }
        defer { sqlite3_close(database) }

        XCTAssertEqual(sqlite3_exec(database,
                                    "CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT NOT NULL)",
                                    nil, nil, nil), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database,
                                          "INSERT INTO threads (id, title) VALUES (?, ?)",
                                          -1, &statement, nil), SQLITE_OK)
        guard let statement else { throw NSError(domain: "SessionTitleStoreTests", code: 2) }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_text(statement, 1, row.id, -1, transient)
            sqlite3_bind_text(statement, 2, row.title, -1, transient)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        }
    }
}
