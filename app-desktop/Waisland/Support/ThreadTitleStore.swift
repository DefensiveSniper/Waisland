import Foundation
import SQLite3

/// 从 wai 的 canonical thread store 读取用户可见的会话名称。
/// 用户起的名字(`thread/name/set`)另记在同目录的 `session_index.jsonl`:内核续接线程时会按首条消息
/// 重写数据库里的 title,所以有名字的以名字为准(同内核 `list_threads` 合并 `find_thread_names_by_ids` 的做法)。
enum ThreadTitleStore {
    /// wai state 数据库固定由内核写入 `~/.wai/state_5.sqlite`。
    static var databaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/state_5.sqlite")
    }

    /// 读取全部非空 thread title，以线程 ID 为键；起过名字的用名字。数据库不可读时只剩名字。
    static func titles(from databaseURL: URL = databaseURL) -> [String: String] {
        storedTitles(from: databaseURL).merging(names(besides: databaseURL)) { _, name in name }
    }

    private static func storedTitles(from databaseURL: URL) -> [String: String] {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return [:]
        }
        defer { sqlite3_close(database) }

        let sql = "SELECT id, title FROM threads WHERE trim(title) <> ''"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return [:]
        }
        defer { sqlite3_finalize(statement) }

        var result: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(statement, 0),
                  let titleText = sqlite3_column_text(statement, 1) else { continue }
            result[String(cString: idText)] = String(cString: titleText)
        }
        return result
    }

    /// 只读这些线程的标题(按主键批量查);侧边栏只要几百条侧聊的名称,不扫全表。起过名字的用名字。
    static func titles(of threadIDs: [String], from databaseURL: URL = databaseURL) -> [String: String] {
        guard !threadIDs.isEmpty else { return [:] }
        let wanted = Set(threadIDs)
        let named = names(besides: databaseURL).filter { wanted.contains($0.key) }
        return storedTitles(of: threadIDs, from: databaseURL).merging(named) { _, name in name }
    }

    private static func storedTitles(of threadIDs: [String], from databaseURL: URL) -> [String: String] {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return [:]
        }
        defer { sqlite3_close(database) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var result: [String: String] = [:]
        var start = 0
        while start < threadIDs.count {
            let chunk = threadIDs[start..<min(start + 500, threadIDs.count)]
            start += chunk.count
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT id, title FROM threads WHERE id IN (\(marks)) AND trim(title) <> ''",
                                     -1, &statement, nil) == SQLITE_OK, let statement else {
                if statement != nil { sqlite3_finalize(statement) }
                return result
            }
            for (i, id) in chunk.enumerated() { sqlite3_bind_text(statement, Int32(i + 1), id, -1, transient) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let idText = sqlite3_column_text(statement, 0),
                      let titleText = sqlite3_column_text(statement, 1) else { continue }
                result[String(cString: idText)] = String(cString: titleText)
            }
            sqlite3_finalize(statement)
        }
        return result
    }

    /// 只读一条线程的标题(按主键查,毫秒级);全表读上万条要一秒多,按线程找会话时别用 `titles()`。起过名字的用名字。
    static func title(of threadID: String, from databaseURL: URL = databaseURL) -> String? {
        names(besides: databaseURL)[threadID] ?? storedTitle(of: threadID, from: databaseURL)
    }

    /// 用户起的名字:`session_index.jsonl` 一行一条,同一线程后写的算数,空名字跳过。文件只有几 KB,每次现读。
    static func names(besides databaseURL: URL = databaseURL) -> [String: String] {
        let url = databaseURL.deletingLastPathComponent().appendingPathComponent("session_index.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = entry["id"] as? String,
                  let name = (entry["thread_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            result[id] = name
        }
        return result
    }

    private static func storedTitle(of threadID: String, from databaseURL: URL) -> String? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT title FROM threads WHERE id = ?1 AND trim(title) <> ''",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, threadID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// 读取单条线程是否允许参与记忆生成（`threads.memory_mode != 'disabled'`）；库不可读或未入表默认 true。
    static func memoryEnabled(of threadID: String, from databaseURL: URL = databaseURL) -> Bool {
        memoryAccess(of: threadID, from: databaseURL) ?? true
    }

    /// 跨会话读取必须确认授权，无法查询时由调用方拒绝。
    static func memoryAccess(of threadID: String, from databaseURL: URL = databaseURL) -> Bool? {
        guard !threadID.isEmpty else { return nil }
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT memory_mode FROM threads WHERE id = ?1",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, threadID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text) != "disabled"
    }

    /// 批量读取 `threads.memory_mode = 'disabled'` 的线程 ID 集合（供侧边栏已关闭侧聊标示无痕）。
    static func disabledMemoryThreadIDs(from databaseURL: URL = databaseURL) -> Set<String> {
        memoryThreadIDs(enabled: false, from: databaseURL)
    }

    static func memoryThreadIDs(enabled: Bool, from databaseURL: URL = databaseURL) -> Set<String> {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return []
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        let sql = enabled ? "SELECT id FROM threads WHERE memory_mode = 'enabled'"
                          : "SELECT id FROM threads WHERE memory_mode = 'disabled'"
        guard sqlite3_prepare_v2(database, sql,
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return []
        }
        defer { sqlite3_finalize(statement) }
        var out: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                out.insert(String(cString: text))
            }
        }
        return out
    }
}
