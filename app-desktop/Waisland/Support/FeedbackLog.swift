import Foundation

/// 把一次 👍/👎 反馈作为**本地学习标签**追加到 `~/.wai/evolve/feedback.jsonl`。
///
/// 这是自进化的信号通路——刻意保持**本地**,且与 Sentry 背后的 `wai-feedback`
/// crate(那是云端 bug 上报)完全分开。这里写的任何东西都不离开本机。
///
/// 离线固结优先按 turn_id 归属,旧记录按 ts/intent 匹配回 episode。
enum FeedbackLog {
    /// `thumb`: +1 有用 / -1 没用 / 0 撤回。`intent` 为这条回复对应的用户原话。
    static func record(thumb: Int, intent: String, reply: String,
                       threadId: String? = nil, turnId: String? = nil) {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/evolve", isDirectory: true)
        let url = root.appendingPathComponent("feedback.jsonl")

        var obj: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "thumb": thumb,
            "intent": String(intent.prefix(300)),
            "reply_excerpt": String(reply.prefix(300)),
            "source": "island",
        ]
        if let threadId { obj["thread_id"] = threadId }
        if let turnId { obj["turn_id"] = turnId }

        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            // throwing API + try?:磁盘满 / 句柄失效时返回错误而非抛 NSException 崩溃。
            _ = try? handle.seekToEnd()
            _ = try? handle.write(contentsOf: line)
            _ = try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }
}
