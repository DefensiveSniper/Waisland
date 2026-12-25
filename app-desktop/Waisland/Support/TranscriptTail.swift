import Foundation

/// 大会话先读最近一段:会话记录几十 MB 时整份解析要两秒多,而会话区一开始只显示最近 20 条。
/// 取文件尾部从某一轮开头起的那一截,连同首行(会话元信息)拼成临时文件交给同一个解析器,
/// 解析出的就是最近几轮完整的消息;完整记录随后在后台解析,把更早的补到前面。
enum TranscriptTail {
    /// 超过这么大才分两段(整份 3 MB 约 250 ms,尾段 1 MB 约 80 ms)
    static let threshold = 3 << 20

    /// 文件不大时返回 nil(直接整份解析);否则返回尾部那几轮的消息。
    /// 先读 1 MB(本机实测 80 ms、约 20 条),不够填满一屏(10 条)再放大;一页里缺的几条随完整记录补上。
    static func recentTurns(of url: URL, minimum: Int = 10,
                            tailSizes: [Int] = [1 << 20, 2 << 20, 4 << 20]) -> [SessionMessage]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > UInt64(threshold) else { return nil }
        // 首行:会话元信息(线程 id 等),可能有几十 KB
        try? handle.seek(toOffset: 0)
        var head = Data()
        while head.count < 1 << 20, let chunk = try? handle.read(upToCount: 64 << 10), !chunk.isEmpty {
            head.append(chunk)
            if head.contains(UInt8(ascii: "\n")) { break }
        }
        guard let firstBreak = head.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        let firstLine = head[..<firstBreak]
        var best: [SessionMessage]?
        for tailBytes in tailSizes where UInt64(tailBytes) < size {
            guard let messages = parseTail(handle, size: size, tailBytes: tailBytes, firstLine: firstLine, sourceRollout: url) else { continue }
            best = messages
            if messages.count >= minimum { break }
        }
        return best
    }

    /// 从一轮开始的那一行起(task_started 先于这一轮的用户消息落盘)截到文件尾,接在首行后面解析
    private static func parseTail(_ handle: FileHandle, size: UInt64, tailBytes: Int,
                                  firstLine: Data, sourceRollout: URL) -> [SessionMessage]? {
        try? handle.seek(toOffset: size - UInt64(tailBytes))
        // 截下来的第一行多半是半行,从第一个换行之后找
        guard let tail = try? handle.readToEnd(),
              let firstBreak = tail.firstIndex(of: UInt8(ascii: "\n")),
              let marker = "\"type\":\"task_started\"".data(using: .utf8),
              let hit = tail.range(of: marker, in: firstBreak..<tail.endIndex),
              let lineBreak = tail[firstBreak..<hit.lowerBound].lastIndex(of: UInt8(ascii: "\n"))
        else { return nil }
        let lineStart = lineBreak + 1
        var piece = Data(firstLine)
        piece.append(UInt8(ascii: "\n"))
        piece.append(tail[lineStart...])
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-transcript-tail-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (try? piece.write(to: temp)) != nil else { return nil }
        let messages = SessionStore.transcript(of: temp, sourceRollout: sourceRollout)
        return messages.isEmpty ? nil : messages
    }

    /// 完整记录里,与已显示的第一条对得上的位置:之前的就是要补到前面的
    static func splitIndex(full: [ChatMessage], firstShown: ChatMessage) -> Int? {
        full.firstIndex {
            $0.role == firstShown.role && $0.turnID == firstShown.turnID
                && $0.text == firstShown.text && $0.createdAt == firstShown.createdAt
        }
    }
}
