import Foundation
import os

/// 内置终端工具 terminal_*:定义与审批档在内核(island_specs/terminal.json),内核经 island/tool/call 转来。
/// 编号 s1、s2… 在第一次打开或列出时编上,标签关闭后编号不回收。
@MainActor
enum TerminalTools {
    static weak var panel: RightPanelModel?

    private struct Registration {
        let tab: UUID
        var observed: [UUID: PanelObjectChecks.TerminalLocation] = [:]
    }

    // 审批在后台线程读取目录，和实际派发共用发起会话最近看到的位置。
    nonisolated private static let sessions = OSAllocatedUnfairLock(initialState: [String: Registration]())
    private static var counter = 0

    nonisolated static func location(of label: String, for chat: UUID) -> PanelObjectChecks.TerminalLocation? {
        sessions.withLock { $0[label]?.observed[chat] }
    }

    static func observe(_ session: TerminalSession, for chat: UUID) -> PanelObjectChecks.TerminalLocation? {
        let current = PanelObjectChecks.TerminalLocation(session)
        sessions.withLock { $0[session.sessionLabel]?.observed[chat] = current }
        return current
    }

    static func forget(_ chat: UUID) {
        sessions.withLock { entries in
            for label in entries.keys { entries[label]?.observed.removeValue(forKey: chat) }
        }
    }

    static func detach(_ tab: UUID) {
        sessions.withLock { entries in
            if let label = entries.first(where: { $0.value.tab == tab })?.key {
                entries.removeValue(forKey: label)
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func label(for id: RightPanelTab.ID) -> String {
        if let existing = sessions.withLock({ $0.first { $0.value.tab == id }?.key }) {
            return existing
        }
        counter += 1
        let name = "s\(counter)"
        sessions.withLock { $0[name] = Registration(tab: id) }
        return name
    }

    static func call(_ name: String, _ args: [String: Any], island: IslandViewModel?,
                     caller: ChatSession?) async -> EventKitService.Outcome? {
        guard name.hasPrefix("terminal_") else { return nil }
        guard let caller, caller.role == .main || caller.role == .side || caller.role == .research else { return .fail("当前会话不能操作终端。") }
        guard let panel else { return .fail("主窗口还没就绪,稍后再试。") }
        guard panel.accepts(caller) else { return .fail("当前面板属于其他工作区。") }
        prune(panel)
        do {
            return .done(try await run(name, args, panel: panel, caller: caller))
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private static func prune(_ panel: RightPanelModel) {
        let alive = panel.liveTabIDs
        sessions.withLock { $0 = $0.filter { alive.contains($0.value.tab) } }
    }

    private static func run(_ name: String, _ args: [String: Any], panel: RightPanelModel,
                            caller: ChatSession) async throws -> String {
        func str(_ key: String) -> String? {
            (args[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        func intArg(_ key: String) -> Int? {
            if let v = args[key] as? Int { return v }
            if let v = args[key] as? Double { return Int(v) }
            if let s = args[key] as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        }

        switch name {
        case "terminal_open":
            let cwd = try resolveOpenCwd(raw: str("cwd"), caller: caller)
            let id = panel.openTerminal(cwd: cwd, openedByWAI: true)
            let lbl = label(for: id)
            guard let tab = panel.tabs.first(where: { $0.id == id }) else {
                throw Failure(message: "没能创建终端标签。")
            }
            let session = panel.terminalSession(for: tab)
            // 等登录 shell 出第一个提示符(最多 ~1.2s)
            let deadline = Date().addingTimeInterval(1.2)
            while !session.hasMarks && !session.isExited && Date() < deadline {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            session.flushScreen(sync: true)
            let ready = !session.isExited && (session.process?.running == true)
            let location = observe(session, for: caller.id)
            if ready {
                panel.roll.participated(.terminal(id), tab: id, by: caller, action: .input, summary: "WAI 打开终端 \(lbl)")
            }
            return """
            已打开终端 \(lbl)
            cwd: \(location?.directory.path ?? "当前无法核对")
            shell 就绪: \(ready ? "是" : "否")
            """

        case "terminal_tabs":
            let rows = panel.tabs.compactMap { tab -> String? in
                guard case .terminal = tab.kind else { return nil }
                let lbl = label(for: tab.id)
                let session = panel.terminalSession(for: tab, startImmediately: false)
                let location = observe(session, for: caller.id)
                let status = session.isExited ? "exited" : "running"
                let busy = session.isBusy ? "忙" : "空闲"
                let owner = tab.openedByWAI ? "WAI 开的" : "用户开的"
                let watching = (!panel.isCollapsed && panel.selectedID == tab.id) ? "用户正在看" : "后台"
                let lastDesc: String
                if let last = session.lastCommand {
                    let codeText = Self.outcome(of: last, in: session)
                    lastDesc = "最后命令:「\(last.command)」(\(codeText))"
                } else {
                    lastDesc = "暂无命令"
                }
                return "\(lbl)  \(location?.directory.path ?? "当前无法核对")  [\(status), \(busy), \(owner), \(watching)]  \(lastDesc)"
            }
            return rows.isEmpty ? "右侧面板里还没有终端标签。可用 terminal_open 新开一个。" : rows.joined(separator: "\n")

        default:
            break
        }

        guard let sessionName = str("session") else {
            throw Failure(message: "缺少 session(终端编号,如 s1)")
        }
        guard let id = sessions.withLock({ $0[sessionName]?.tab }),
              let tab = panel.tabs.first(where: { $0.id == id }),
              case .terminal = tab.kind else {
            throw Failure(message: "没有终端 \(sessionName):可能已被关掉。用 terminal_tabs 看还有哪些。")
        }
        let session = panel.terminalSession(for: tab, startImmediately: name == "terminal_read")
        let generation = caller.turnGeneration
        let observed = location(of: sessionName, for: caller.id)
        func validateInput() throws {
            guard caller.turnGeneration == generation, panel.accepts(caller),
                  panel.tabs.contains(where: { $0.id == id }), !Task.isCancelled else {
                throw Failure(message: "会话或终端已变化，已停止操作。")
            }
            // 密码探测和审批都可能让出执行权，发送字节前核对原会话看到的 shell 与目录。
            guard let observed, PanelObjectChecks.TerminalLocation(session) == observed else {
                throw Failure(message: "终端 \(sessionName) 的工作目录或进程已变化，或尚未核对。请用 terminal_read 或 terminal_tabs 查看当前状态后再决定。")
            }
            guard !session.userIsActive, panel.roll.waits[id] == nil else {
                throw Failure(message: "终端正在由用户操作或等待命令完成，请只读核对。")
            }
        }

        switch name {
        case "terminal_run":
            let rawText = args["text"] as? String ?? ""
            if let err = TerminalCommandGuard.validateInput(rawText) {
                throw Failure(message: err)
            }
            let submit = (args["submit"] as? Bool) ?? true
            if let priv = TerminalCommandGuard.containsPrivilegeCommand(rawText) {
                throw Failure(message: "拒绝在终端里执行提权命令「\(priv)」。请在回复里把完整命令写给用户自己输入，结束这一轮，等用户做好再告诉你。")
            }
            if session.isExited {
                throw Failure(message: "终端 \(sessionName) 的 shell 已退出（\(session.exitCode.map { "退出码 \($0)" } ?? "已结束")），不能再写入。")
            }
            if await session.isWaitingForPassword() {
                throw Failure(message: "status: waiting_password\n终端 \(sessionName) 正在等待输入密码（或确认口令），已拒绝写入。请让用户在右侧终端里自己输入完成后再告诉你（如需中断可用 terminal_send_key 发 ctrl-c）。")
            }
            try validateInput()

            if submit, let refusal = session.enterRefusal(appending: rawText) {
                throw Failure(message: refusal)
            }

            let waitMs = min(max(intArg("wait_ms") ?? 15_000, 100), 120_000)
            let beforeLastN = session.lastCommand?.n ?? 0
            // 写入时已经在跑的那条先结束,不是这次写入的结果
            let runningN = session.recorder.runningNumber
            func ownRecord() -> TerminalRecorder.CommandRecord? {
                guard let last = session.lastCommand, last.n > beforeLastN else { return nil }
                guard let runningN else { return last }
                let typed = rawText.trimmingCharacters(in: .whitespaces)
                return session.listCommands(before: last.n + 1, limit: 20).reversed().first {
                    $0.n > runningN && $0.command.trimmingCharacters(in: .whitespaces) == typed
                }
            }
            let wasRunning = session.isBusy
            let beforeScreen = session.screenText(maxLines: 120).text
            let payload = submit ? (rawText + "\r") : rawText
            session.waiWrite(payload)
            session.noteWaiLine(rawText, submitted: submit)
            panel.roll.participated(.terminal(id), tab: id, by: caller, action: .command,
                                    summary: "WAI 在终端 \(sessionName) \(submit ? "提交命令" : "输入内容")")

            if !submit {
                try? await Task.sleep(nanoseconds: 250_000_000)
                session.flushScreen(sync: true)
                let screen = session.screenText(maxLines: 80).text
                let status = await resolveNonCompletedStatus(session: session, quietCompleted: false)
                return formatRunResult(session: sessionName, status: status, exitCode: nil, note: "（未提交回车，以下是当前屏幕）", output: screen)
            }

            let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
            var lastSnapshot = session.screenText().text
            var lastChange = Date()

            while Date() < deadline {
                if session.isExited {
                    session.flushScreen(sync: true)
                    if let record = ownRecord() {
                        return formatRunResult(session: sessionName, status: "done", exitCode: record.exitCode, output: record.output)
                    }
                    return formatRunResult(session: sessionName, status: "done", exitCode: session.exitCode, note: "（shell 已退出，以下是当前屏幕）", output: session.screenText(maxLines: 120).text)
                }
                if let record = ownRecord() {
                    session.flushScreen(sync: true)
                    return formatRunResult(session: sessionName, status: "done", exitCode: record.exitCode, output: record.output)
                }
                if await session.isWaitingForPassword() {
                    session.flushScreen(sync: true)
                    return formatRunResult(session: sessionName, status: "waiting_password", exitCode: nil, note: "（正在等待输入密码，以下是当前屏幕）", output: session.screenText(maxLines: 80).text)
                }
                let currentScreen = session.screenText().text
                if currentScreen != lastSnapshot {
                    lastSnapshot = currentScreen
                    lastChange = Date()
                } else if wasRunning, !session.isBusy, Date().timeIntervalSince(lastChange) >= 0.35 {
                    break
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }

            session.flushScreen(sync: true)
            if let record = ownRecord() {
                return formatRunResult(session: sessionName, status: "done", exitCode: record.exitCode, output: record.output)
            }
            var status = await resolveNonCompletedStatus(session: session, quietCompleted: !session.hasMarks && Date().timeIntervalSince(lastChange) >= 0.4)
            // 写入时有别的命令在跑,又没等到自己那条:不能说它跑完了
            if runningN != nil, status == "done" { status = "unknown" }
            let snap = session.screenText(maxLines: 120)
            return Self.formatTimeoutResult(
                session: sessionName,
                status: status,
                wasRunning: wasRunning,
                hasMarks: session.hasMarks,
                currentCommandOutput: session.currentCommandOutput(maxLines: 120),
                beforeScreen: beforeScreen,
                afterScreen: snap.text,
                isAlternateBuffer: snap.isAlternateBuffer
            )

        case "terminal_send_key":
            guard let key = str("key"), let bytes = Self.keyBytes(for: key) else {
                throw Failure(message: "不支持的按键:\(args["key"] as? String ?? "")")
            }
            if session.isExited {
                throw Failure(message: "终端 \(sessionName) 的 shell 已退出，不能再发送按键。")
            }
            let waitingPwd = await session.isWaitingForPassword()
            if waitingPwd && key != "ctrl-c" {
                throw Failure(message: "status: waiting_password\n终端 \(sessionName) 正在等待输入密码，除 ctrl-c 外一律拒绝发送。请让用户在终端里自己输入。")
            }
            try validateInput()
            if key == "enter", let refusal = session.enterRefusal() {
                throw Failure(message: refusal)
            }
            let beforeLastN = session.lastCommand?.n ?? 0
            let wasBusy = session.isBusy
            session.noteWaiKey(key)
            session.waiSendBytes(bytes, note: "[\(key)]")
            panel.roll.participated(.terminal(id), tab: id, by: caller, action: .input, summary: "WAI 在终端 \(sessionName) 发送按键")
            try? await Task.sleep(nanoseconds: 150_000_000)
            if wasBusy {
                let waitEnd = Date().addingTimeInterval(0.6)
                while Date() < waitEnd && !session.isExited && (session.lastCommand?.n ?? 0) == beforeLastN && session.isBusy {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                if !session.isExited && session.hasMarks && (session.lastCommand?.n ?? 0) == beforeLastN && !session.isBusy {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
            session.flushScreen(sync: true)
            let screen = session.screenText(maxLines: 80).text
            let finishedRecord = (session.lastCommand?.n ?? 0) > beforeLastN ? session.lastCommand : nil
            let baseStatus = await resolveNonCompletedStatus(session: session, quietCompleted: false)
            let outcome = Self.resolveSendKeyOutcome(
                key: key,
                wasBusy: wasBusy,
                isExited: session.isExited,
                shellExitCode: session.exitCode,
                finishedRecord: finishedRecord,
                baseStatus: baseStatus
            )
            return formatRunResult(session: sessionName, status: outcome.status, exitCode: outcome.exitCode, note: outcome.note, output: screen)

        case "terminal_read":
            func report(_ body: String) -> String {
                let directory = observe(session, for: caller.id)?.directory.path
                return "cwd: \(directory ?? "当前无法核对")\n" + body
            }
            let view = str("view") ?? "screen"
            switch view {
            case "screen":
                session.flushScreen(sync: true)
                let snap = session.screenText(maxLines: intArg("limit"))
                let status = session.isExited ? "exited" : (session.isBusy ? "running" : "idle")
                let altNote = snap.isAlternateBuffer ? "（备用屏）" : ""
                return report("终端 \(sessionName) 当前屏幕\(altNote) [\(status)]\n\(snap.text)")
            case "commands":
                let before = intArg("before")
                let limit = intArg("limit") ?? 20
                let list = session.listCommands(before: before, limit: limit)
                if list.isEmpty {
                    return report("终端 \(sessionName) 还没有命令记录。")
                }
                let lines = list.map { rec -> String in
                    let code = Self.outcome(of: rec, in: session)
                    let lineCount = rec.output.isEmpty ? 0 : rec.output.split(separator: "\n", omittingEmptySubsequences: false).count
                    return "#\(rec.n) [\(rec.by.rawValue)] \(rec.command)  (\(code), \(lineCount) 行)"
                }
                return report("终端 \(sessionName) 命令列表（从新到旧）:\n" + lines.joined(separator: "\n"))
            case "command":
                guard let n = intArg("n") else {
                    throw Failure(message: "view=\"command\" 需要提供命令序号 n")
                }
                let offset = max(0, intArg("offset") ?? 0)
                let limit = max(1, min(intArg("limit") ?? 200, 1000))
                guard let found = session.readCommand(n: n, offset: offset, limit: limit) else {
                    throw Failure(message: "终端 \(sessionName) 里找不到序号为 #\(n) 的命令记录。")
                }
                let code = Self.outcome(of: found.record, in: session)
                let header = "#\(found.record.n) [\(found.record.by.rawValue)] \(found.record.command) (\(code))  行 \(offset)..<\(offset + found.slice.count) / 共 \(found.totalLines) 行"
                return report(header + "\n" + found.slice.joined(separator: "\n"))
            default:
                throw Failure(message: "不支持的 view:\(view)（可选 screen / commands / command）")
            }

        case "terminal_close":
            if !session.isExited { try validateInput() }
            guard tab.openedByWAI else {
                throw Failure(message: "终端 \(sessionName) 是用户自己打开的，WAI 不能替用户关掉。请让用户自己关。")
            }
            if session.isBusy {
                throw Failure(message: "终端 \(sessionName) 里还有命令在跑，不能强制关闭。请等待结束或让用户自己关。")
            }
            panel.close(tab.id)
            return "已关闭终端 \(sessionName)"

        default:
            throw Failure(message: "未知工具:\(name)")
        }
    }

    private static func resolveOpenCwd(raw: String?, caller: ChatSession) throws -> URL {
        if let raw {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
            throw Failure(message: "指定的工作目录不存在或已变化，请核对路径。")
        }
        if let bridge = caller.agent as? AppServerBridge {
            return bridge.workingDirectory
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private static func resolveNonCompletedStatus(session: TerminalSession, quietCompleted: Bool) async -> String {
        if await session.isWaitingForPassword() { return "waiting_password" }
        if session.isExited { return "done" }
        if session.hasMarks { return session.isBusy ? "running" : "done" }
        if session.hasForegroundChildViaPty() { return "running" }
        return quietCompleted ? "unknown" : "unknown"
    }

    private static func outcome(of record: TerminalRecorder.CommandRecord, in session: TerminalSession) -> String {
        if let code = record.exitCode { return "exit \(code)" }
        guard record.unfinished == true else { return "未执行" }
        return session.recorder.runningNumber == record.n ? "正在运行" : "没跑完就中断了"
    }

    static func formatRunResult(session: String, status: String, exitCode: Int32?,
                                note: String? = nil, output: String) -> String {
        var header = "终端 \(session) | status: \(status)"
        if let exitCode { header += " | exitCode: \(exitCode)" }
        var parts = [header]
        if let note, !note.isEmpty { parts.append(note) }
        if !output.isEmpty { parts.append(output) }
        return parts.joined(separator: "\n")
    }

    static func formatTimeoutResult(session: String,
                                    status: String,
                                    wasRunning: Bool,
                                    hasMarks: Bool,
                                    currentCommandOutput: String?,
                                    beforeScreen: String,
                                    afterScreen: String,
                                    isAlternateBuffer: Bool) -> String {
        let note: String
        let output: String
        if isAlternateBuffer {
            note = "（已进入备用屏，以下是当前屏幕）"
            output = afterScreen
        } else if !wasRunning && hasMarks, let cmdOut = currentCommandOutput {
            if !cmdOut.isEmpty {
                note = "（命令仍在运行，以下是目前已产生的新输出）"
                output = cmdOut
            } else {
                note = "（无新输出，以下是当前屏幕）"
                output = afterScreen
            }
        } else if afterScreen == beforeScreen {
            note = "（无新输出，以下是当前屏幕）"
            output = afterScreen
        } else {
            note = "（等待超时，以下是当前屏幕）"
            output = afterScreen
        }
        return formatRunResult(session: session, status: status, exitCode: nil, note: note, output: output)
    }

    static func resolveSendKeyOutcome(key: String,
                                      wasBusy: Bool,
                                      isExited: Bool,
                                      shellExitCode: Int32?,
                                      finishedRecord: TerminalRecorder.CommandRecord?,
                                      baseStatus: String) -> (status: String, exitCode: Int32?, note: String) {
        if isExited {
            return ("done", finishedRecord?.exitCode ?? shellExitCode, "（shell 已退出，以下是当前屏幕）")
        }
        if key == "ctrl-c" {
            if baseStatus == "running" || baseStatus == "waiting_password" {
                return (baseStatus, nil, "（以下是当前屏幕）")
            }
            let code: Int32? = finishedRecord?.exitCode ?? (wasBusy ? 130 : nil)
            return ("interrupted", code, "（以下是当前屏幕）")
        }
        if let record = finishedRecord {
            return ("done", record.exitCode, "（以下是当前屏幕）")
        }
        return (baseStatus, nil, "（以下是当前屏幕）")
    }

    static func keyBytes(for key: String) -> [UInt8]? {
        switch key {
        case "ctrl-c": return [0x03]
        case "ctrl-d": return [0x04]
        case "enter": return [0x0D]
        case "esc": return [0x1B]
        case "tab": return [0x09]
        case "up": return [0x1B, 0x5B, 0x41]
        case "down": return [0x1B, 0x5B, 0x42]
        case "right": return [0x1B, 0x5B, 0x43]
        case "left": return [0x1B, 0x5B, 0x44]
        default: return nil
        }
    }
}

/// 写入前输入守卫:拒绝多行/控制字符,并按命令位置识别提权命令。
enum TerminalCommandGuard {
    fileprivate static let privilegeNames: Set<String> = ["sudo", "su", "doas", "passwd"]

    static func validateInput(_ text: String) -> String? {
        for scalar in text.unicodeScalars {
            if scalar.value == 0x0A || scalar.value == 0x0D {
                return "terminal_run 只能写入单行文本（不能含换行）;需要多行脚本请用 exec_command 或让用户自己贴。"
            }
            if (scalar.value < 0x20 && scalar.value != 0x09) || scalar.value == 0x7F {
                return "terminal_run 不能包含控制字符;需要发送控制键请用 terminal_send_key。"
            }
        }
        return nil
    }

    /// 识别位于命令位置上的 `sudo` / `su` / `doas` / `passwd`:含管道与逻辑符、分组、关键字、重定向、命令替换(双引号里的也算)、
    /// 路径、包装器及其带值选项、`sh -c` 与 `eval` 的内容。尽力而为:变量、别名拼出来的认不出。
    /// `history` 为真时(内容会进 shell),历史展开(`!!`、`^a^b`)无法确认,也算命中。
    static func containsPrivilegeCommand(_ line: String, history: Bool = false) -> String? {
        var scanner = Scanner(line, history: history)
        if history, line.first == "^" { return "^ 历史替换" }
        scanner.list(until: nil)
        return scanner.hit
    }

    /// 回车之后这一行若还没写完(行尾反斜杠、引号或括号没闭合),返回要和下一行接起来看的内容;写完了返回 nil。
    static func pendingContinuation(_ line: String) -> String? {
        var scanner = Scanner(line, history: false)
        scanner.stopsAtHit = false
        scanner.list(until: nil)
        if scanner.trailingBackslash { return String(line.dropLast()) }
        return scanner.open ? line + "\n" : nil
    }

    private struct Scanner {
        private static let keywords: Set<String> = ["if", "then", "elif", "else", "fi", "do", "done", "while", "until", "!", "{", "}",
                                                    "coproc", "noglob", "nocorrect", "builtin", "eval", "-"]
        /// 包装器 → 后面带一个值的选项
        private static let wrappers: [String: Set<String>] = [
            "env": ["-u", "-C", "-P", "--unset", "--chdir"], "command": [], "exec": ["-a"], "nohup": [], "setsid": [],
            "time": ["-f", "-o"], "nice": ["-n", "--adjustment"], "timeout": ["-s", "-k", "--signal", "--kill-after"],
            "gtimeout": ["-s", "-k", "--signal", "--kill-after"], "stdbuf": ["-i", "-o", "-e"], "caffeinate": ["-t", "-w"],
            "arch": ["-arch"], "xargs": ["-n", "-P", "-I", "-L", "-s", "-E", "-J", "-R", "-S", "-d", "-a"],
        ]
        private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]

        private let c: [Character]
        private let history: Bool
        private var i = 0
        var stopsAtHit = true
        private(set) var hit: String?
        private(set) var open = false
        private(set) var trailingBackslash = false

        init(_ text: String, history: Bool) {
            c = Array(text)
            self.history = history
        }

        private var stopped: Bool { stopsAtHit && hit != nil }
        private func at(_ k: Int) -> Character? { k >= 0 && k < c.count ? c[k] : nil }

        /// 一段命令列表,读到 `end`(`)` 或反引号)为止。
        mutating func list(until end: Character?) {
            var expecting = true, redirect = false, codeNext = false, isShell = false, isEval = false
            var skip = 0, positional = 0
            var wrapper: String?

            func reset() {
                expecting = true; redirect = false; codeNext = false; isShell = false; isEval = false
                skip = 0; positional = 0; wrapper = nil
            }

            while let ch = at(i), !stopped {
                if ch == end { i += 1; return }
                if ch == "&", at(i + 1) == ">" { i += 1; continue }
                if ch == "\n" || ch == ";" || ch == "|" || ch == "&" { i += 1; reset(); continue }
                if ch.isWhitespace { i += 1; continue }
                if ch == "(" {
                    if at(i + 1) == "(" { balanced("(", ")") } else { i += 1; list(until: ")") }
                    reset()
                    continue
                }
                if ch == ")" { i += 1; reset(); continue }   // case 的分支
                if ch == "<" || ch == ">" {
                    if at(i + 1) == "(" { i += 2; list(until: ")"); continue }
                    while let op = at(i), op == "<" || op == ">" { i += 1 }
                    if let op = at(i), op == "&" || op == "|" || op == "!" { i += 1 }
                    redirect = true
                    continue
                }
                guard let word = readWord(until: end) else { continue }
                if redirect { redirect = false; continue }
                if skip > 0 { skip -= 1; continue }
                if codeNext { codeNext = false; nested(word); continue }
                if word == "]]" { reset(); continue }
                if !expecting {
                    if ["-exec", "-execdir", "-ok", "-okdir"].contains(word) { reset() }
                    else if isShell, word.hasPrefix("-"), !word.hasPrefix("--"), word.contains("c") { codeNext = true }
                    continue
                }
                if TerminalCommandGuard.isEnvAssignment(word) { continue }
                if isEval, word.contains(where: { !$0.isLetter && !$0.isNumber && !"/._-".contains($0) }) { nested(word); continue }
                if let name = wrapper, word.hasPrefix("-"), word.count > 1 {
                    if Self.wrappers[name]?.contains(word) == true { skip = 1 }
                    if name == "env", word == "-S" || word == "--split-string" { codeNext = true }
                    continue
                }
                if positional > 0 { positional -= 1; continue }
                if Self.keywords.contains(word) { isEval = isEval || word == "eval"; continue }
                if word.hasPrefix("{"), word.contains(","),
                   let found = word.split(whereSeparator: { "{},".contains($0) }).compactMap({ Self.privilege(String($0)) }).first {
                    hit = hit ?? found   // 花括号展开后就是命令
                    continue
                }
                if let found = Self.privilege(word) { hit = hit ?? found; continue }
                let name = Self.baseName(word)
                if word == "repeat" || word == "function" { skip = 1; continue }
                if Self.wrappers[name] != nil {
                    wrapper = name
                    positional = name.hasSuffix("timeout") ? 1 : 0
                    continue
                }
                expecting = false
                isShell = Self.shells.contains(name)
            }
            if end != nil, !stopped { open = true }
        }

        /// 文件系统不分大小写,`SUDO` 一样能跑;`=sudo` 是 zsh 的路径展开。
        private static func baseName(_ word: String) -> String {
            let path = word.hasPrefix("=") ? String(word.dropFirst()) : word
            return (path as NSString).lastPathComponent.lowercased()
        }

        private static func privilege(_ word: String) -> String? {
            let name = baseName(word)
            return privilegeNames.contains(name) ? name : nil
        }

        private mutating func nested(_ text: String) {
            hit = hit ?? TerminalCommandGuard.containsPrivilegeCommand(text)
        }

        /// 读一个词,去引号;里面的命令替换就地递归。重定向前的文件描述符不算词,返回 nil。
        private mutating func readWord(until end: Character?) -> String? {
            var text = ""
            var plain = true
            while let ch = at(i), !stopped {
                if ch == end || ch.isWhitespace || ";|&)".contains(ch) { break }
                if ch == "<" || ch == ">" {
                    if plain, !text.isEmpty, text.allSatisfy(\.isNumber) { return nil }
                    break
                }
                if ch == "(" {
                    if text == "=" { i += 1; list(until: ")"); continue }          // =(cmd)
                    if text.hasSuffix("=") { balanced("(", ")"); continue }        // 数组赋值
                    break
                }
                switch ch {
                case "\\":
                    plain = false
                    guard let next = at(i + 1) else { trailingBackslash = true; i += 1; continue }
                    if next != "\n" { text.append(next) }
                    i += 2
                case "'":
                    plain = false
                    i += 1
                    while let q = at(i), q != "'" { text.append(q); i += 1 }
                    if at(i) == nil { open = true }
                    i += 1
                case "\"":
                    plain = false
                    i += 1
                    doubleQuoted(into: &text)
                default:
                    expansion(into: &text)
                }
            }
            return text
        }

        private mutating func doubleQuoted(into text: inout String) {
            while let ch = at(i), !stopped {
                if ch == "\"" { i += 1; return }
                if ch == "\\" {
                    guard let next = at(i + 1) else { trailingBackslash = true; i += 1; continue }
                    if next != "\n" { text.append(next) }
                    i += 2
                } else {
                    expansion(into: &text, quoted: true)
                }
            }
            if !stopped { open = true }
        }

        /// 展开类的一段,或一个普通字符。替换出来的内容未知,用占位符代替。
        private mutating func expansion(into text: inout String, quoted: Bool = false) {
            let ch = c[i]
            if ch == "$", at(i + 1) == "(" {
                if at(i + 2) == "(" { i += 1; balanced("(", ")") } else { i += 2; list(until: ")") }
                text.append("\u{FFFC}")
            } else if ch == "$", at(i + 1) == "{" {
                i += 1
                balanced("{", "}")
                text.append("\u{FFFC}")
            } else if ch == "$", at(i + 1) == "'", !quoted {
                i += 2
                while let q = at(i), q != "'" {
                    if q == "\\", let next = at(i + 1) { text.append(next); i += 2 } else { text.append(q); i += 1 }
                }
                if at(i) == nil { open = true }
                i += 1
            } else if ch == "`" {
                i += 1
                list(until: "`")
                text.append("\u{FFFC}")
            } else {
                if history, ch == "!", at(i - 1) != "$", let next = at(i + 1), !next.isWhitespace, !"=(\"'".contains(next) {
                    hit = hit ?? "! 历史展开"
                }
                text.append(ch)
                i += 1
            }
        }

        /// 从开括号起跳到配对的闭括号(算术、参数展开、数组);里面的命令替换照样递归。
        private mutating func balanced(_ left: Character, _ right: Character) {
            var depth = 0
            var ignored = ""
            while let ch = at(i), !stopped {
                if ch == "\\" { i += 2; continue }
                if ch == "'" {
                    i += 1
                    while let q = at(i), q != "'" { _ = q; i += 1 }
                    i += 1
                } else if ch == "\"" {
                    i += 1
                    doubleQuoted(into: &ignored)
                } else if ch == left {
                    depth += 1
                    i += 1
                } else if ch == right {
                    depth -= 1
                    i += 1
                    if depth == 0 { return }
                } else {
                    expansion(into: &ignored)
                }
            }
            if !stopped { open = true }
        }
    }

    fileprivate static func isEnvAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex else { return false }
        let name = word[..<eq]
        guard let first = name.first, first == "_" || first.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }
}
