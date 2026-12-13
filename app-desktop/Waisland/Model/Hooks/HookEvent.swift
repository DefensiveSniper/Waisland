import Foundation

/// 上报来源,与 `wai-hook --source` 同名。
enum HookSource: String, Codable, Sendable, CaseIterable {
    case claude, codex, deepseek
}

/// `wai-hook` 经 socket 送来的一行。线上格式由 `wai-hook` 决定,这里的 CodingKeys 必须与它一致。
struct HookEvent: Codable, Equatable, Sendable {
    var source: HookSource
    /// 宿主原样的 hook_event_name(PreToolUse、Stop…)。
    var event: String
    var sessionId: String
    var cwd: String?
    var transcriptPath: String?
    var toolName: String?
    /// 工具入参摘要(命令 / 文件 / 模式 / 网址),≤160 字。
    var toolSummary: String?
    var prompt: String?
    var message: String?
    var notificationType: String?
    /// SessionStart 的 source:startup / resume / clear / compact / fork。
    var sessionSource: String?
    var reason: String?
    /// 子智能体发出的事件带它;session_id 仍是主会话(dsh 例外,见登记表)。
    var agentId: String?
    var agentType: String?
    var entrypoint: String?
    var termProgram: String?
    var bundleId: String?
    var pid: Int32?
    var ppid: Int32?
    /// 毫秒级 Unix 时间戳。
    var ts: Int64?

    enum CodingKeys: String, CodingKey {
        case source, event, cwd, prompt, message, reason, pid, ppid, ts
        case sessionId = "session_id"
        case transcriptPath = "transcript_path"
        case toolName = "tool_name"
        case toolSummary = "tool_summary"
        case notificationType = "notification_type"
        case sessionSource = "session_source"
        case agentId = "agent_id"
        case agentType = "agent_type"
        case entrypoint
        case termProgram = "term_program"
        case bundleId = "bundle_id"
    }

    init(source: HookSource, event: String, sessionId: String, cwd: String? = nil,
         transcriptPath: String? = nil, toolName: String? = nil, toolSummary: String? = nil,
         prompt: String? = nil, message: String? = nil, notificationType: String? = nil,
         sessionSource: String? = nil, reason: String? = nil, agentId: String? = nil,
         agentType: String? = nil, entrypoint: String? = nil,
         termProgram: String? = nil, bundleId: String? = nil, pid: Int32? = nil,
         ppid: Int32? = nil, ts: Int64? = nil) {
        self.source = source
        self.event = event
        self.sessionId = sessionId
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.toolName = toolName
        self.toolSummary = toolSummary
        self.prompt = prompt
        self.message = message
        self.notificationType = notificationType
        self.sessionSource = sessionSource
        self.reason = reason
        self.agentId = agentId
        self.agentType = agentType
        self.entrypoint = entrypoint
        self.termProgram = termProgram
        self.bundleId = bundleId
        self.pid = pid
        self.ppid = ppid
        self.ts = ts
    }

    /// 一行 JSON → 事件;缺会话 id 或事件名视为坏行。
    static func decode(line: Data) -> HookEvent? {
        guard let event = try? JSONDecoder().decode(HookEvent.self, from: line),
              !event.sessionId.isEmpty, !event.event.isEmpty else { return nil }
        return event
    }
}
