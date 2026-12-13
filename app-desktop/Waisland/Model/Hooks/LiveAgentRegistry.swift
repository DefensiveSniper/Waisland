import Foundation

/// 本机正在进行的外部智能体会话(Claude Code / Codex / DeepSeek),由 hook 事件实时驱动。
/// 不读会话文件;唯一例外是 Codex 的入口判定,读一次会话文件首行的 originator。
@MainActor
final class LiveAgentRegistry: ObservableObject {
    struct Key: Hashable, Sendable {
        let source: HookSource
        let sessionId: String
    }

    enum State: String, Sendable {
        case running, waiting, idle, ended
    }

    /// 会话跑在哪里,决定画布上的标注与「跳过去」的目标。
    enum Entry: String, Sendable {
        case claudeDesktop, cli, ide, codexApp, deepseekHarness, other
    }

    struct Session: Identifiable, Equatable, Sendable {
        var id: Key
        var state: State
        var cwd: String?
        var entry: Entry
        /// 首条提示词(截断)。
        var title: String?
        /// 最近一步,如 `Bash · npm test`。
        var lastStep: String?
        /// 等你确认时在等什么(工具摘要或通知原文)。
        var waitingFor: String?
        var subagentCount: Int
        var startedAt: Date
        var lastEventAt: Date
        var endedAt: Date?
        var transcriptPath: String?
        /// 宿主进程所在 App 的 bundle id(终端、IDE),「跳过去」用
        var bundleId: String?

        var source: HookSource { id.source }
        var sessionId: String { id.sessionId }
    }

    static let titleLimit = 60
    /// 这些工具一调用就是在等用户作答。
    static let waitingTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    /// Claude Notification 中表示「等你操作」的类型;其余类型(idle_prompt、auth_success…)不改状态。
    static let waitingNotificationTypes: Set<String> = [
        "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input",
    ]

    @Published private(set) var sessions: [Key: Session] = [:]

    let staleAfter: TimeInterval
    let endedLinger: TimeInterval
    /// Codex 入口判定用:transcript 路径 → originator。可注入以便测试。
    private let originatorReader: (String) -> String?
    /// Codex 的会话文件首轮后才落盘;入口在读到 originator 前是临时判定。
    private var provisionalEntries: Set<Key> = []
    private var sweepTimer: Timer?

    init(staleAfter: TimeInterval = 30 * 60,
         endedLinger: TimeInterval = 5,
         originatorReader: @escaping (String) -> String? = LiveAgentRegistry.codexOriginator(transcriptPath:)) {
        self.staleAfter = staleAfter
        self.endedLinger = endedLinger
        self.originatorReader = originatorReader
    }

    /// 最近有动静的在前。
    var ordered: [Session] {
        sessions.values.sorted { $0.lastEventAt > $1.lastEventAt }
    }

    var waiting: [Session] { ordered.filter { $0.state == .waiting } }

    // MARK: - Events

    func apply(_ event: HookEvent, now: Date = Date()) {
        let key = Key(source: event.source, sessionId: event.sessionId)
        let fromSubagent = event.agentId?.isEmpty == false
        let existing = sessions[key]
        guard var session = existing ?? makeSession(for: event, key: key, now: now) else { return }
        session.lastEventAt = now
        if session.cwd == nil, let cwd = event.cwd, !cwd.isEmpty { session.cwd = cwd }
        if session.transcriptPath == nil, let path = event.transcriptPath, !path.isEmpty {
            session.transcriptPath = path
        }
        if session.bundleId == nil, let bundle = event.bundleId, !bundle.isEmpty { session.bundleId = bundle }
        if existing != nil, provisionalEntries.contains(key), let resolved = resolvedCodexEntry(event) {
            session.entry = resolved
            provisionalEntries.remove(key)
        }
        if session.state == .ended, event.event != "SessionEnd" {
            session.state = .idle
            session.endedAt = nil
        }

        switch event.event {
        case "SessionStart":
            // compact 是会话内部的重启,不代表一轮结束
            if event.sessionSource != "compact" { session.state = .idle }
        case "UserPromptSubmit":
            session.state = .running
            session.waitingFor = nil
            if !fromSubagent, session.title == nil, let prompt = event.prompt, !prompt.isEmpty {
                session.title = Self.truncate(prompt, Self.titleLimit)
            }
        case "PreToolUse":
            session.lastStep = Self.step(event)
            if let tool = event.toolName, Self.waitingTools.contains(tool) {
                session.state = .waiting
                session.waitingFor = session.lastStep
            } else {
                session.state = .running
                session.waitingFor = nil
            }
        case "PostToolUse", "PostToolUseFailure":
            session.state = .running
            session.waitingFor = nil
            if let step = Self.step(event) { session.lastStep = step }
        case "PermissionRequest":
            session.state = .waiting
            session.waitingFor = Self.step(event) ?? event.message
        case "Notification":
            if let type = event.notificationType, !Self.waitingNotificationTypes.contains(type) { break }
            session.state = .waiting
            if session.waitingFor == nil { session.waitingFor = event.message }
        case "Stop", "StopFailure", "Interrupt":
            if !fromSubagent {
                session.state = .idle
                session.waitingFor = nil
            }
        case "SessionEnd":
            session.state = .ended
            session.endedAt = now
            session.waitingFor = nil
            scheduleSweep(after: endedLinger)
        case "SubagentStart":
            session.subagentCount += 1
        case "SubagentStop":
            session.subagentCount = max(0, session.subagentCount - 1)
        default:
            break
        }
        sessions[key] = session
    }

    /// 首次见到的会话:SessionEnd 与子智能体事件不建新行(dsh 的子智能体事件带的是子会话 id)。
    private func makeSession(for event: HookEvent, key: Key, now: Date) -> Session? {
        if event.event == "SessionEnd" { return nil }
        if event.agentId?.isEmpty == false { return nil }
        if event.event == "SubagentStart" || event.event == "SubagentStop" { return nil }
        let (entry, provisional) = entry(for: event)
        if provisional { provisionalEntries.insert(key) }
        return Session(id: key, state: .idle, cwd: nil, entry: entry,
                       title: nil, lastStep: nil, waitingFor: nil, subagentCount: 0,
                       startedAt: now, lastEventAt: now, endedAt: nil, transcriptPath: nil)
    }

    // MARK: - Expiry

    /// 结束的会话停留 `endedLinger` 后移除;任何状态超过 `staleAfter` 没有事件视为已失联。
    func sweep(now: Date = Date()) {
        let expired = sessions.filter { _, s in
            if let ended = s.endedAt, now.timeIntervalSince(ended) >= endedLinger { return true }
            return now.timeIntervalSince(s.lastEventAt) >= staleAfter
        }
        guard !expired.isEmpty else { return }
        for key in expired.keys {
            sessions[key] = nil
            provisionalEntries.remove(key)
        }
    }

    func startSweeping(interval: TimeInterval = 30) {
        sweepTimer?.invalidate()
        sweepTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep() }
        }
    }

    func stopSweeping() {
        sweepTimer?.invalidate()
        sweepTimer = nil
    }

    private func scheduleSweep(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.sweep() }
        }
    }

    // MARK: - Entry

    /// provisional:Codex 还没读到 originator,先按环境标记判定,之后的事件再补。
    private func entry(for event: HookEvent) -> (Entry, provisional: Bool) {
        switch event.source {
        case .deepseek:
            return (.deepseekHarness, false)
        case .claude:
            return (Self.claudeEntry(entrypoint: event.entrypoint, termProgram: event.termProgram,
                                     bundleId: event.bundleId), false)
        case .codex:
            if let resolved = resolvedCodexEntry(event) { return (resolved, false) }
            return (Self.codexEntry(originator: nil, termProgram: event.termProgram,
                                    bundleId: event.bundleId), true)
        }
    }

    private func resolvedCodexEntry(_ event: HookEvent) -> Entry? {
        guard let path = event.transcriptPath, !path.isEmpty,
              let originator = originatorReader(path), !originator.isEmpty else { return nil }
        return Self.codexEntry(originator: originator, termProgram: event.termProgram,
                               bundleId: event.bundleId)
    }

    /// `CLAUDE_CODE_ENTRYPOINT`:桌面 App 为 claude-desktop,终端为 cli,`-p` 为 sdk-cli,VS Code 扩展为 claude-vscode。
    static func claudeEntry(entrypoint: String?, termProgram: String?, bundleId: String?) -> Entry {
        switch entrypoint ?? "" {
        case "claude-desktop", "claude-desktop-3p", "local-agent", "local_agent":
            return .claudeDesktop
        case "claude-vscode":
            return .ide
        case "", "cli", "sdk-cli":
            return isIDETerminal(termProgram: termProgram, bundleId: bundleId) ? .ide : .cli
        default:
            return .other
        }
    }

    /// Codex 会话文件首行 `session_meta.originator`:Codex App 为 `Codex Desktop`,TUI 为 `codex-tui`。
    static func codexEntry(originator: String?, termProgram: String?, bundleId: String?) -> Entry {
        let value = originator ?? ""
        if value.hasPrefix("Codex ") || value.lowercased().hasSuffix("_desktop") { return .codexApp }
        if value == "codex_vscode" { return .ide }
        if value.isEmpty, bundleId == "com.openai.codex" { return .codexApp }
        if ["", "codex-tui", "codex_cli_rs", "codex_exec"].contains(value) {
            return isIDETerminal(termProgram: termProgram, bundleId: bundleId) ? .ide : .cli
        }
        return .other
    }

    static func isIDETerminal(termProgram: String?, bundleId: String?) -> Bool {
        if termProgram == "vscode" { return true }
        let bundle = (bundleId ?? "").lowercased()
        let ideBundles = ["com.microsoft.vscode", "com.todesktop.", "com.jetbrains.", "dev.zed.",
                          "com.exafunction.windsurf", "com.google.android.studio"]
        return ideBundles.contains { bundle.hasPrefix($0) }
    }

    /// 只读首行(上限 256 KB),取 `session_meta.payload.originator`。
    nonisolated static func codexOriginator(transcriptPath: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        var head = Data()
        while head.count < 256 * 1024 {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            head.append(chunk)
            if chunk.contains(0x0A) { break }
        }
        let firstLine = head.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first ?? head
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(firstLine))) as? [String: Any],
              obj["type"] as? String == "session_meta",
              let payload = obj["payload"] as? [String: Any] else { return nil }
        return payload["originator"] as? String
    }

    // MARK: - Text

    static func step(_ event: HookEvent) -> String? {
        guard let tool = event.toolName, !tool.isEmpty else { return nil }
        guard let summary = event.toolSummary, !summary.isEmpty else { return tool }
        return "\(tool) · \(summary)"
    }

    static func truncate(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}
