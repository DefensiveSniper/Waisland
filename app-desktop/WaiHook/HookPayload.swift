import Foundation

/// 把宿主 hook 的 stdin 载荷压成 WAI 的一行上报;字段名与 app 侧 `HookEvent` 的 CodingKeys 一一对应。
enum HookPayload {
    static let textLimit = 160
    /// 工具入参里按优先级取一个最能代表这一步的字段。
    static let summaryKeys = ["command", "file_path", "notebook_path", "path",
                              "pattern", "url", "query", "description"]
    static let markerEnv: [(env: String, key: String)] = [
        ("CLAUDE_CODE_ENTRYPOINT", "entrypoint"),
        ("TERM_PROGRAM", "term_program"),
        ("__CFBundleIdentifier", "bundle_id"),
    ]

    static func line(source: String, input: [UInt8], truncated: Bool,
                     env: [String: String]) -> [UInt8]? {
        guard let fields = extract(input: input, truncated: truncated) else { return nil }
        var out = fields
        out["v"] = 1
        out["source"] = source
        for marker in markerEnv {
            if let value = env[marker.env], !value.isEmpty {
                out[marker.key] = String(value.prefix(256))
            }
        }
        out["pid"] = Int(getpid())
        out["ppid"] = Int(getppid())
        out["ts"] = Int64(Date().timeIntervalSince1970 * 1000)
        guard JSONSerialization.isValidJSONObject(out),
              let data = try? JSONSerialization.data(withJSONObject: out, options: .withoutEscapingSlashes) else { return nil }
        return Array(data) + [0x0A]
    }

    /// 解析失败(含超长被截断)时退回逐字段扫描:元数据字段在宿主载荷里排在大块入参之前。
    static func extract(input: [UInt8], truncated: Bool) -> [String: Any]? {
        if !truncated,
           let obj = (try? JSONSerialization.jsonObject(with: Data(input))) as? [String: Any] {
            return fields(from: obj)
        }
        return scanFields(input)
    }

    static func fields(from obj: [String: Any]) -> [String: Any]? {
        guard let event = obj["hook_event_name"] as? String, !event.isEmpty,
              let session = obj["session_id"] as? String, !session.isEmpty else { return nil }
        var out: [String: Any] = ["event": event, "session_id": session]
        func copy(_ key: String, as outKey: String? = nil, limit: Int = 1024) {
            if let value = obj[key] as? String, !value.isEmpty {
                out[outKey ?? key] = String(value.prefix(limit))
            }
        }
        copy("cwd")
        copy("transcript_path")
        copy("tool_name", limit: 256)
        copy("notification_type", limit: 64)
        copy("reason", limit: 64)
        copy("agent_id", limit: 128)
        copy("agent_type", limit: 128)
        if event == "SessionStart" { copy("source", as: "session_source", limit: 64) }
        if let message = obj["message"] as? String, !message.isEmpty {
            out["message"] = collapse(message)
        }
        if let prompt = obj["prompt"] as? String, !prompt.isEmpty {
            out["prompt"] = collapse(prompt)
        }
        if let summary = summary(toolInput: obj["tool_input"]) {
            out["tool_summary"] = summary
        }
        return out
    }

    static func summary(toolInput: Any?) -> String? {
        if let text = toolInput as? String { return text.isEmpty ? nil : collapse(text) }
        guard let input = toolInput as? [String: Any] else { return nil }
        for key in summaryKeys {
            if let text = input[key] as? String, !text.isEmpty {
                if key == "command", let file = patchTarget(text) { return collapse(file) }
                return collapse(text)
            }
            // Codex 的 shell 工具把命令放成 argv 数组
            if let argv = input[key] as? [String], !argv.isEmpty {
                return collapse(argv.joined(separator: " "))
            }
        }
        return nil
    }

    /// apply_patch 的命令是整段补丁,取第一处改动的文件名更像「这一步」。
    static func patchTarget(_ command: String) -> String? {
        guard command.hasPrefix("*** Begin Patch") else { return nil }
        for line in command.split(separator: "\n", maxSplits: 8) {
            for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
            where line.hasPrefix(prefix) {
                return String(line)
            }
        }
        return nil
    }

    /// 换行与连续空白折成单个空格,超出上限截断并以省略号收尾(总长不超过上限)。
    static func collapse(_ text: String) -> String {
        var out = ""
        var count = 0
        var pendingSpace = false
        for ch in text {
            if ch.isWhitespace {
                pendingSpace = count > 0
                continue
            }
            if pendingSpace { out.append(" "); count += 1; pendingSpace = false }
            out.append(ch)
            count += 1
            if count > textLimit { break }
        }
        if count > textLimit { return String(out.prefix(textLimit - 1)) + "…" }
        return out
    }

    // MARK: - 截断载荷的兜底扫描

    static let scannedKeys = ["hook_event_name", "session_id", "cwd", "transcript_path",
                              "tool_name", "notification_type", "agent_id", "agent_type"]

    static func scanFields(_ bytes: [UInt8]) -> [String: Any]? {
        var obj: [String: Any] = [:]
        for key in scannedKeys {
            if let value = firstStringValue(for: key, in: bytes) { obj[key] = value }
        }
        return fields(from: obj)
    }

    /// 找第一处 `"key"` 后紧跟冒号的字符串值并按 JSON 规则解码;找不到或不是字符串返回 nil。
    static func firstStringValue(for key: String, in bytes: [UInt8]) -> String? {
        let needle = Array("\"\(key)\"".utf8)
        guard needle.count < bytes.count else { return nil }
        var i = 0
        while i + needle.count <= bytes.count {
            if bytes[i] == needle[0], bytes[i..<(i + needle.count)].elementsEqual(needle) {
                var j = i + needle.count
                while j < bytes.count, isSpace(bytes[j]) { j += 1 }
                if j < bytes.count, bytes[j] == UInt8(ascii: ":") {
                    j += 1
                    while j < bytes.count, isSpace(bytes[j]) { j += 1 }
                    guard j < bytes.count, bytes[j] == UInt8(ascii: "\"") else { return nil }
                    return decodeString(bytes, from: j)
                }
            }
            i += 1
        }
        return nil
    }

    static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }

    static func decodeString(_ bytes: [UInt8], from quote: Int) -> String? {
        var j = quote + 1
        while j < bytes.count {
            if bytes[j] == UInt8(ascii: "\\") { j += 2; continue }
            if bytes[j] == UInt8(ascii: "\"") {
                let literal = Data(bytes[quote...j])
                return (try? JSONSerialization.jsonObject(with: literal, options: .fragmentsAllowed)) as? String
            }
            j += 1
        }
        return nil
    }
}
