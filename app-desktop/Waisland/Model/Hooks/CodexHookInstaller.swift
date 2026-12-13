import CryptoKit
import Foundation

/// Codex:在 hooks 配置末尾追加 WAI 的条目;新条目要用户在 Codex 里确认信任,WAI 不代写信任记录。
/// Codex 没有 Notification 事件,「等你确认」只来自 PermissionRequest;输出为空、退出码 0 即不做决定。
struct CodexHookInstaller: HookInstaller {
    /// SessionEnd / Interrupt 的超时会被 Codex 夹到 1…3 秒,这里直接写在区间内,信任哈希与文件一致。
    static let specs: [HookSpec] = [
        HookSpec("SessionStart"),
        HookSpec("SessionEnd", timeout: 2),
        HookSpec("UserPromptSubmit"),
        HookSpec("PreToolUse"),
        HookSpec("PermissionRequest"),
        HookSpec("PostToolUse"),
        HookSpec("PreCompact"),
        HookSpec("PostCompact"),
        HookSpec("SubagentStart"),
        HookSpec("SubagentStop"),
        HookSpec("Stop"),
        HookSpec("Interrupt", timeout: 2),
    ]

    static var defaultHome: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    let hooksURL: URL
    let configURL: URL
    let helperPath: String
    var source: HookSource { .codex }
    var command: String { HookHelper.command(helper: helperPath, source: .codex) }

    init(hooksURL: URL = CodexHookInstaller.defaultHome.appendingPathComponent("hooks.json"),
         configURL: URL = CodexHookInstaller.defaultHome.appendingPathComponent("config.toml"),
         helperPath: String) {
        self.hooksURL = hooksURL
        self.configURL = configURL
        self.helperPath = helperPath
    }

    func status() -> HookInstallStatus {
        do {
            let file = try HookJSONFile(url: hooksURL)
            let hooks = try file.hooks()
            let base = HookConfigMerge.status(current: hooks, specs: Self.specs,
                                              command: command, preserveIndices: true)
            guard base == .installed else { return base }
            let pending = untrustedCount(hooks: hooks)
            return pending > 0 ? .needsTrust(pending: pending) : .installed
        } catch {
            return .unreadable("\(error)")
        }
    }

    func plan() throws -> HookInstallPlan {
        var plan = try makePlan(specs: Self.specs)
        if !plan.isNoop {
            plan.notes.append("Codex 会在下次启动时请你确认信任这些新 hook,确认前它们不会运行。")
        }
        return plan
    }

    func uninstallPlan() throws -> HookInstallPlan {
        try makePlan(specs: [])
    }

    private func makePlan(specs: [HookSpec]) throws -> HookInstallPlan {
        let file = try HookJSONFile(url: hooksURL)
        let hooks = HookConfigMerge.reconcile(try file.hooks(), specs: specs, command: command,
                                              preserveIndices: true)
        return HookInstallPlan(files: [file.change(hooks: hooks, deleteWhenEmpty: true)])
    }

    /// WAI 条目里信任记录缺失、哈希不符或被停用的条数;Codex 不认识的事件不计。
    func untrustedCount(hooks: HookJSON) -> Int {
        let states = CodexHookTrust.states(configText: HookFileIO.read(configURL)
            .map { String(decoding: $0, as: UTF8.self) } ?? "")
        return HookConfigMerge.waiHandlers(in: hooks).filter { located in
            guard let key = CodexHookTrust.key(source: hooksURL.path, event: located.event,
                                               groupIndex: located.groupIndex,
                                               handlerIndex: located.handlerIndex),
                  let hash = CodexHookTrust.hash(event: located.event, group: located.group,
                                                 handler: located.handler) else { return false }
            let state = states[key]
            return state?.enabled == false || state?.trustedHash != hash
        }.count
    }
}

/// Codex 的 hook 信任记录按「来源文件:事件:分组下标:条目下标」记 trusted_hash;
/// 哈希是规范化后的 `{event_name, matcher, hooks:[条目]}` 按键排序紧凑 JSON 的 SHA-256,与排版无关。
enum CodexHookTrust {
    struct State: Equatable {
        var trustedHash: String?
        var enabled: Bool?
    }

    static let eventLabels: [String: String] = [
        "PreToolUse": "pre_tool_use", "PermissionRequest": "permission_request",
        "PostToolUse": "post_tool_use", "PreCompact": "pre_compact", "PostCompact": "post_compact",
        "SessionStart": "session_start", "SessionEnd": "session_end",
        "UserPromptSubmit": "user_prompt_submit", "SubagentStart": "subagent_start",
        "SubagentStop": "subagent_stop", "Stop": "stop", "Interrupt": "interrupt",
    ]
    /// 这些事件的 matcher 不参与匹配,也不进哈希。
    static let matcherlessEvents: Set<String> = ["UserPromptSubmit", "Stop", "Interrupt"]

    static func key(source: String, event: String, groupIndex: Int, handlerIndex: Int) -> String? {
        guard let label = eventLabels[event] else { return nil }
        return "\(source):\(label):\(groupIndex):\(handlerIndex)"
    }

    static func normalizedTimeout(event: String, _ timeout: Int?) -> Int {
        if event == "SessionEnd" || event == "Interrupt" { return min(max(timeout ?? 1, 1), 3) }
        return max(timeout ?? 600, 1)
    }

    static func hash(event: String, group: HookJSON, handler: HookJSON) -> String? {
        guard let label = eventLabels[event],
              handler["type"]?.stringValue == "command",
              let command = handler["command"]?.stringValue else { return nil }
        var timeout: Int?
        if case .number(let raw)? = handler["timeout"] { timeout = Int(raw) }
        var asyncFlag = false
        if case .bool(let b)? = handler["async"] { asyncFlag = b }
        var normalized: [HookJSON.Member] = [
            .init(key: "type", value: .string("command")),
            .init(key: "command", value: .string(command)),
            .init(key: "timeout", value: .number(String(normalizedTimeout(event: event, timeout)))),
            .init(key: "async", value: .bool(asyncFlag)),
        ]
        if let status = handler["statusMessage"]?.stringValue {
            normalized.append(.init(key: "statusMessage", value: .string(status)))
        }
        var identity: [HookJSON.Member] = [
            .init(key: "event_name", value: .string(label)),
            .init(key: "hooks", value: .array([.object(normalized)])),
        ]
        if !matcherlessEvents.contains(event), let matcher = group["matcher"]?.stringValue {
            identity.append(.init(key: "matcher", value: .string(matcher)))
        }
        let canonical = HookJSON.object(identity).compact(sortKeys: true)
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 只认 Codex 自己写出的两种形态:`[hooks.state."key"]` 表头,或 `[hooks.state]` 下的内联表。
    static func states(configText: String) -> [String: State] {
        var result: [String: State] = [:]
        var currentKey: String?
        var inStateTable = false
        for raw in configText.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                currentKey = nil
                inStateTable = false
                let header = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                if header == "hooks.state" {
                    inStateTable = true
                } else if header.hasPrefix("hooks.state.") {
                    var rest = Substring(header.dropFirst("hooks.state.".count))
                    currentKey = parseQuoted(&rest)
                }
                continue
            }
            if let key = currentKey {
                var state = result[key] ?? State()
                apply(assignment: line, to: &state)
                result[key] = state
            } else if inStateTable {
                var rest = Substring(line)
                guard let key = parseQuoted(&rest) else { continue }
                rest = rest.drop { $0 == " " || $0 == "=" }
                guard rest.hasPrefix("{") else { continue }
                var state = State()
                for part in rest.dropFirst().dropLast().split(separator: ",") {
                    apply(assignment: part.trimmingCharacters(in: .whitespaces), to: &state)
                }
                result[key] = state
            }
        }
        return result
    }

    private static func apply(assignment: String, to state: inout State) {
        let parts = assignment.split(separator: "=", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "trusted_hash":
            var value = Substring(parts[1])
            state.trustedHash = parseQuoted(&value)
        case "enabled":
            state.enabled = parts[1].hasPrefix("true") ? true : parts[1].hasPrefix("false") ? false : nil
        default:
            break
        }
    }

    /// TOML 基本字符串(处理 `\"` `\\`)或字面字符串;解析后把 `text` 推进到引号之后。
    private static func parseQuoted(_ text: inout Substring) -> String? {
        guard let quote = text.first, quote == "\"" || quote == "'" else { return nil }
        var out = ""
        var i = text.index(after: text.startIndex)
        while i < text.endIndex {
            let ch = text[i]
            if ch == quote {
                text = text[text.index(after: i)...]
                return out
            }
            if quote == "\"", ch == "\\" {
                i = text.index(after: i)
                guard i < text.endIndex else { return nil }
                switch text[i] {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(text[i])
                }
            } else {
                out.append(ch)
            }
            i = text.index(after: i)
        }
        return nil
    }
}
