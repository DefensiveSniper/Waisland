import AppKit
import Combine
import Darwin
import Foundation
import SwiftTerm

/// 一个终端标签的全部状态:普通 TerminalView + 独立 LocalProcess + 命令记录器 + 磁盘记录句柄。
/// 不使用也不子类化 LocalProcessTerminalView(1.99.4 中其回调标记不可用或绕过用户输入),
/// 而是由 TerminalSession 直接桥接 TerminalViewDelegate 与 LocalProcessDelegate。
@MainActor
final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate, LocalProcessDelegate {
    let tabID: RightPanelTab.ID
    let sessionLabel: String
    let openedByWAI: Bool
    let isPreview: Bool

    let terminalView: TerminalView
    private(set) var process: LocalProcess?
    private(set) var recorder: TerminalRecorder
    private var logHandle: TerminalLogStore.SessionHandle?

    @Published private(set) var cwd: URL
    @Published private(set) var isExited = false
    @Published private(set) var exitCode: Int32?
    @Published private(set) var isRunningCommand = false
    @Published private(set) var isSelected = false
    @Published private(set) var lastCommand: TerminalRecorder.CommandRecord?

    /// 右键「问 WAI」选区回复,复用网页/文件的像素气泡与会话选择。
    let reply = PageReply()
    weak var replySurface: SurfaceState?

    var onCwdChange: ((URL) -> Void)?
    var onStateChange: (() -> Void)?

    /// 进程启动时记住 pid;收尾时即使 `process.shellPid` 已归零也能按组清理,且必须校验 > 1。
    private(set) var trackedPID: pid_t = 0
    private var startedAt = Date()
    private var endedAt: Date?
    private var lastUserInputAt = Date.distantPast
    nonisolated(unsafe) private var screenFlushWork: DispatchWorkItem?
    private var fontObserver: Any?
    private var tornDown = false
    private var commandFinishWaiters: [CheckedContinuation<TerminalRecorder.CommandRecord?, Never>] = []
    private var screenActivityWaiters: [CheckedContinuation<Void, Never>] = []
    private let logRoot: URL

    /// WAI 写进输入行、还没回车的各段;回车前要连起来看是不是提权命令
    private var waiLine: [String] = []
    /// 输入行里有 WAI 没法确认的内容:按过方向键、tab、esc(调出历史、补全、挪光标)
    private var waiLineUnknown = false
    /// 用户在这一行敲过字(远端 shell 里没有命令标记,只能靠它)
    private var userTouchedLine = false

    init(tabID: RightPanelTab.ID,
         sessionLabel: String,
         cwd: URL,
         openedByWAI: Bool,
         logRoot: URL = AppPaths.terminalRoot,
         previewOutput: String? = nil) {
        self.tabID = tabID
        self.sessionLabel = sessionLabel
        self.cwd = cwd
        self.openedByWAI = openedByWAI
        self.logRoot = logRoot
        self.isPreview = previewOutput != nil

        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 520))
        TerminalTheme.apply(to: view)
        self.terminalView = view

        let mark = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.recorder = TerminalRecorder(mark: mark, cols: 80, initialCwd: cwd.path)
        super.init()

        view.terminalDelegate = self
        wireRecorder()

        if let previewOutput {
            view.feed(text: previewOutput)
        } else {
            self.logHandle = TerminalLogStore.SessionHandle(root: logRoot, sessionLabel: sessionLabel)
            fontObserver = NotificationCenter.default.addObserver(
                forName: .terminalFontDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    TerminalTheme.apply(to: self.terminalView)
                }
            }
        }
    }

    deinit {
        if let fontObserver { NotificationCenter.default.removeObserver(fontObserver) }
        screenFlushWork?.cancel()
    }

    static func preview(title: String = "终端", sampleOutput: String) -> TerminalSession {
        TerminalSession(
            tabID: UUID(),
            sessionLabel: "s0",
            cwd: FileManager.default.homeDirectoryForCurrentUser,
            openedByWAI: false,
            previewOutput: sampleOutput
        )
    }

    // MARK: - 启动与重启

    func startIfNeeded() {
        guard !isPreview, process == nil, !tornDown else { return }
        launchShell()
    }

    func restart() {
        guard !isPreview, !tornDown else { return }
        let oldPID = activePID()
        if oldPID > 1 {
            terminateProcessGroup(pid: oldPID, synchronousWait: false)
        }
        process = nil
        trackedPID = 0
        if let logHandle {
            syncLogState(handle: logHandle, status: .closed, synchronous: true)
        }
        let mark = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        recorder = TerminalRecorder(mark: mark, cols: currentDimensions().cols, initialCwd: cwd.path, startingNumber: 1)
        wireRecorder()
        logHandle = TerminalLogStore.SessionHandle(root: logRoot, sessionLabel: sessionLabel)
        isExited = false
        exitCode = nil
        endedAt = nil
        startedAt = Date()
        isRunningCommand = false
        lastCommand = nil
        lastUserInputAt = .distantPast
        resetLine()
        terminalView.feed(text: "\r\n")
        launchShell()
        onStateChange?()
    }

    private func launchShell() {
        let localProcess = LocalProcess(delegate: self, dispatchQueue: .main)
        self.process = localProcess
        let shell = Self.resolvedShell()
        let env = Self.buildEnvironment(shell: shell, mark: recorder.mark)
        let dir = FileManager.default.fileExists(atPath: cwd.path) ? cwd.path : NSHomeDirectory()
        localProcess.startProcess(
            executable: shell,
            args: ["-l"],
            environment: env,
            execName: "login",
            currentDirectory: dir
        )
        trackedPID = localProcess.shellPid
        updateStateAndIndex()
    }

    private func wireRecorder() {
        recorder.onCwdChange = { [weak self] newPath in
            guard let self else { return }
            let url = URL(fileURLWithPath: newPath)
            if self.cwd.path != url.path {
                self.cwd = url
                self.onCwdChange?(url)
            }
        }
        recorder.onRecord = { [weak self] record in
            guard let self else { return }
            self.lastCommand = record
            self.logHandle?.appendCommand(record)
            self.onStateChange?()
        }
        recorder.onCommandFinish = { [weak self] record in
            guard let self else { return }
            self.isRunningCommand = self.recorder.isCommandRunning
            self.userTouchedLine = false
            self.flushScreen(sync: false)
            self.updateStateAndIndex()
            let waiters = self.commandFinishWaiters
            self.commandFinishWaiters.removeAll()
            for cont in waiters { cont.resume(returning: record) }
        }
    }

    // MARK: - 选区「问 WAI」与上下文菜单

    func beginAskWAIWithSelection() {
        guard let selected = terminalView.getSelection()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else { return }
        let bounds = terminalView.bounds
        let rect = CGRect(x: max(12, bounds.midX - 60), y: max(12, bounds.midY - 20), width: 120, height: 24)
        reply.documentSelected(PageReply.Anchor(target: .text(selected), first: rect, last: rect))
        if let surface = replySurface {
            reply.open(target: PageReply.defaultTarget(surface))
        }
    }

    func replySourceLine() -> String {
        if let n = lastCommand?.n {
            return "来自终端 \(sessionLabel)（\(cwd.path)，第 \(n) 条命令后）"
        }
        return "来自终端 \(sessionLabel)（\(cwd.path)）"
    }

    func clearScreen() {
        terminalView.clearScrollback()
        if process?.running == true {
            // 发送 Ctrl-L 让 shell 重绘当前提示符
            process?.send(data: [0x0C][...])
        }
        flushScreen(sync: false)
    }

    // MARK: - 底层无焦点写入与状态探测

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        updateStateAndIndex()
    }

    func waiWrite(_ text: String) {
        guard let process, process.running else { return }
        recorder.noteWaiInput(text, readByProgram: programReadsKeys)
        process.send(data: ArraySlice(Array(text.utf8)))
    }

    func waiSendBytes(_ bytes: [UInt8], note: String) {
        guard let process, process.running else { return }
        recorder.noteWaiInput(note, bytes: bytes, readByProgram: programReadsKeys)
        process.send(data: bytes[...])
    }

    // MARK: - 回车前核对输入行

    /// 回车会不会把提权命令交给 shell:按整行(含分段写入、续行)判断,确认不了就拒绝。nil = 可以回车。
    func enterRefusal(appending text: String = "") -> String? {
        guard lineGoesToShell else { return nil }
        if waiLineUnknown || userTouchedLine || text.contains("\t") {
            return "不能确认终端 \(sessionLabel) 当前输入行的内容（按过方向键、tab、esc，或用户敲过字），已拒绝回车。可先用 terminal_send_key 发 ctrl-c 清掉这一行，再用 terminal_run 写入完整命令。"
        }
        let parts = waiLine + [text]
        // 前面的段可能已被别的程序读走,每一段起头都要看
        for start in parts.indices {
            if let hit = TerminalCommandGuard.containsPrivilegeCommand(parts[start...].joined(), history: true) {
                return "拒绝在终端里执行提权命令「\(hit)」。请在回复里把完整命令写给用户自己输入，结束这一轮，等用户做好再告诉你。"
            }
        }
        return nil
    }

    func noteWaiLine(_ text: String, submitted: Bool) {
        if submitted {
            lineEntered(text)
        } else {
            waiLine.append(text)
            if text.contains("\t") || waiLine.count > 64 { waiLineUnknown = true }
        }
    }

    func noteWaiKey(_ key: String) {
        switch key {
        case "enter": lineEntered("")
        case "ctrl-c": resetLine()
        case "ctrl-d": break
        // 自己接管键盘的程序(less、vim、菜单)收走的键,不影响之后的输入行
        default: if lineGoesToShell { waiLineUnknown = true }
        }
    }

    private func lineEntered(_ text: String) {
        let rest = TerminalCommandGuard.pendingContinuation((waiLine + [text]).joined())
        resetLine()
        if let rest { waiLine = [rest] }
    }

    private func resetLine() {
        waiLine = []
        waiLineUnknown = false
        userTouchedLine = false
    }

    private static let shellLikePrograms: Set<String> = [
        "zsh", "bash", "sh", "dash", "ksh", "fish", "tcsh", "csh", "ssh", "mosh", "mosh-client", "tmux", "screen", "docker", "podman",
        "nerdctl", "kubectl", "telnet", "nc", "ncat", "script", "expect", "sudo", "su", "login", "et", "adb", "orb", "limactl",
    ]

    /// 现在写进去的内容会不会到某个 shell 手里:本机提示符、远端与嵌套 shell,以及不读键盘的命令(敲的字会留给提示符)。
    /// 只有自己接管键盘的程序(选择菜单、vim、REPL)不算;看不出来按会算。
    private var lineGoesToShell: Bool {
        let pid = activePID()
        return withPrimaryFD { fd -> Bool? in
            let group = tcgetpgrp(fd)
            guard group > 0, group != pid, let term = readTermios(fd: fd), (term.c_lflag & UInt(ICANON)) == 0 else { return true }
            var pids = [pid_t](repeating: 0, count: 256)
            let count = Int(proc_listpgrppids(group, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
            let members = pids.prefix(max(0, min(count, pids.count))).filter { $0 > 1 }
            guard !members.isEmpty else { return true }
            return members.contains { member in
                var name = [CChar](repeating: 0, count: 256)
                guard proc_name(member, &name, UInt32(name.count)) > 0 else { return true }
                return Self.shellLikePrograms.contains(String(cString: name).lowercased())
            }
        } ?? true
    }

    /// 命令正跑着、自己逐键读键盘(less、vim、REPL、ssh):敲的字归它,不会留给提示符。
    private var programReadsKeys: Bool {
        guard recorder.isCommandRunning, let term = readTermios() else { return false }
        return (term.c_lflag & UInt(ICANON)) == 0
    }

    /// 终端自己回的话(光标位置、设备属性、焦点),不是用户敲的。
    private static func isTerminalReply(_ data: ArraySlice<UInt8>) -> Bool {
        guard data.first == 0x1B, data.count > 2, let kind = data.dropFirst().first, let last = data.last else { return false }
        if kind == UInt8(ascii: "]") || kind == UInt8(ascii: "P") { return true }
        return kind == UInt8(ascii: "[") && "Rcntyu".utf8.contains(last) || data.elementsEqual([0x1B, 0x5B, 0x49]) || data.elementsEqual([0x1B, 0x5B, 0x4F])
    }

    /// 供 `terminal_run` 等待命令完成(收到 D)、进程退出或超时。
    func waitForCommandCompletion(timeoutSeconds: TimeInterval) async -> TerminalRecorder.CommandRecord? {
        if !recorder.isCommandRunning || isExited {
            return lastCommand
        }
        return await withCheckedContinuation { continuation in
            commandFinishWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                guard let self, !self.commandFinishWaiters.isEmpty else { return }
                let waiters = self.commandFinishWaiters
                self.commandFinishWaiters.removeAll()
                for cont in waiters { cont.resume(returning: nil) }
            }
        }
    }

    func waitForOutputActivity(timeoutSeconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            screenActivityWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                guard let self, !self.screenActivityWaiters.isEmpty else { return }
                let waiters = self.screenActivityWaiters
                self.screenActivityWaiters.removeAll()
                for cont in waiters { cont.resume() }
            }
        }
    }

    var isBusy: Bool {
        guard !isExited, let process, process.running else { return false }
        if recorder.isCommandRunning { return true }
        return hasForegroundChildViaPty()
    }

    var hasMarks: Bool { recorder.hasSeenMarks }

    var userIsActive: Bool {
        if recorder.hasSeenMarks, recorder.hasUncommittedUserInput { return true }
        return Date().timeIntervalSince(lastUserInputAt) < 3.0
    }

    /// `ECHO` 关且 `ICANON` 开:连续两次采样都命中才认定在等密码(zsh 提示符下 ECHO 本来也关,所以必须结合 ICANON)。
    func isWaitingForPassword() async -> Bool {
        guard isPasswordPromptSample() else { return false }
        try? await Task.sleep(nanoseconds: 120_000_000)
        return isPasswordPromptSample()
    }

    func isPasswordPromptSample() -> Bool {
        guard let term = readTermios() else { return false }
        let echoOn = (term.c_lflag & UInt(ECHO)) != 0
        let canonOn = (term.c_lflag & UInt(ICANON)) != 0
        return !echoOn && canonOn
    }

    func hasForegroundChildViaPty() -> Bool {
        let pid = activePID()
        guard pid > 1 else { return false }
        return withPrimaryFD { fd in
            let fg = tcgetpgrp(fd)
            if fg > 0 && fg != pid { return true }
            if !recorder.hasSeenMarks, let term = readTermios(fd: fd) {
                return (term.c_lflag & UInt(ICANON)) != 0
            }
            return false
        } ?? false
    }

    func currentCwdResolved() -> URL {
        if let marked = recorder.cwd, !marked.isEmpty {
            return URL(fileURLWithPath: marked)
        }
        let pid = activePID()
        if pid > 1, let path = Self.processCwd(pid: pid) {
            return URL(fileURLWithPath: path)
        }
        return cwd
    }

    func currentCommandOutput(maxLines: Int = 120) -> String? {
        recorder.currentOutput(maxLines: maxLines)
    }

    func screenText(maxLines: Int? = nil) -> (text: String, isAlternateBuffer: Bool) {
        // 不用 .viewport:它跟着用户的滚动位置走
        let snap = terminalView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .active)
        let isAlt = snap?.inputState.isAlternateBuffer ?? false
        var lines = (snap?.rows ?? []).map { row -> Substring in
            let text = row.text
            guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text[..<text.startIndex] }
            return text[...last]
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        if let maxLines, lines.count > maxLines {
            lines = Array(lines.suffix(maxLines))
        }
        return (lines.joined(separator: "\n"), isAlt)
    }

    func currentState() -> TerminalLogStore.SessionState {
        let snap = terminalView.terminalInputStateSnapshot()
        let status: TerminalLogStore.Status = tornDown ? .closed : (isExited ? .exited : .running)
        return TerminalLogStore.SessionState(
            session: sessionLabel,
            tabId: tabID,
            cwd: currentCwdResolved().path,
            pid: activePID(),
            status: status,
            exitCode: exitCode,
            isAlternateScreen: snap?.isAlternateBuffer ?? false,
            isBusy: isBusy,
            isSelected: isSelected,
            openedByWAI: openedByWAI,
            startedAt: startedAt,
            endedAt: endedAt,
            updatedAt: Date(),
            dirName: logHandle?.dirName ?? ""
        )
    }

    func flushScreen(sync: Bool = false) {
        screenFlushWork?.cancel()
        screenFlushWork = nil
        let text = screenText().text
        if sync {
            logHandle?.writeScreenSync(text)
        } else {
            logHandle?.writeScreen(text)
        }
    }

    func listCommands(before: Int?, limit: Int) -> [TerminalRecorder.CommandRecord] {
        let done = logHandle?.listCommands(before: before, limit: limit) ?? []
        guard let running = recorder.runningRecord(), running.n < (before ?? .max) else { return done }
        return Array(([running] + done).prefix(max(1, limit)))
    }

    func readCommand(n: Int, offset: Int, limit: Int) -> (record: TerminalRecorder.CommandRecord, slice: [String], totalLines: Int)? {
        if let running = recorder.runningRecord(), running.n == n {
            return TerminalLogStore.SessionHandle.slice(running, offset: offset, limit: limit)
        }
        return logHandle?.readCommand(n: n, offset: offset, limit: limit)
    }

    // MARK: - 关闭与进程组清理

    func tearDown(synchronous: Bool = false) {
        guard !tornDown else { return }
        tornDown = true
        screenFlushWork?.cancel()
        screenFlushWork = nil
        if let fontObserver {
            NotificationCenter.default.removeObserver(fontObserver)
            self.fontObserver = nil
        }

        recorder.finishInterrupted(exitCode: nil)
        let pid = activePID()
        let waiters = commandFinishWaiters
        commandFinishWaiters.removeAll()
        for cont in waiters { cont.resume(returning: nil) }
        let activity = screenActivityWaiters
        screenActivityWaiters.removeAll()
        for cont in activity { cont.resume() }

        if pid > 1 {
            terminateProcessGroup(pid: pid, synchronousWait: synchronous)
        }
        endedAt = endedAt ?? Date()
        flushScreen(sync: synchronous)
        if let logHandle {
            syncLogState(handle: logHandle, status: .closed, synchronous: synchronous)
        }
        TerminalLogStore.updateIndex(entry: nil, tabId: tabID, root: logRoot, synchronous: synchronous)
        process = nil
    }

    private func terminateProcessGroup(pid: pid_t, synchronousWait: Bool) {
        guard pid > 1 else { return }
        // 不调用 process.terminate():交互式 zsh 忽略 SIGTERM
        killpg(pid, SIGHUP)
        if synchronousWait {
            let deadline = Date().addingTimeInterval(0.35)
            while Date() < deadline {
                if kill(pid, 0) != 0 && errno == ESRCH { return }
                usleep(25_000)
            }
            killpg(pid, SIGKILL)
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                if kill(pid, 0) == 0 || errno != ESRCH {
                    killpg(pid, SIGKILL)
                }
            }
        }
    }

    // MARK: - TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        recorder.cols = max(newCols, 20)
        var size = currentWindowSize(cols: newCols, rows: newRows)
        if let process, process.running {
            _ = process.updateWindowSize(&size)
        }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // 仅在没有 zsh 命令标记时采纳 OSC 7
        guard !recorder.hasSeenMarks, let directory, !directory.isEmpty else { return }
        let url: URL
        if let parsed = URL(string: directory), parsed.isFileURL {
            url = parsed
        } else {
            url = URL(fileURLWithPath: directory)
        }
        if cwd.path != url.path {
            cwd = url
            onCwdChange?(url)
            updateStateAndIndex()
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        lastUserInputAt = Date()
        if !Self.isTerminalReply(data) {
            recorder.noteUserInput(Array(data), readByProgram: programReadsKeys)
        }
        if data.contains(0x0D) || data.contains(0x03) {
            resetLine()
        } else if !Self.isTerminalReply(data) {
            userTouchedLine = true
        }
        process?.send(data: data)
    }

    func scrolled(source: TerminalView, position: Double) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let str = String(bytes: content, encoding: .utf8) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([str as NSString])
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    // MARK: - LocalProcessDelegate

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            terminalView.feed(byteArray: slice)
            recorder.ingest(slice)
            let runningNow = recorder.isCommandRunning
            if runningNow != isRunningCommand {
                isRunningCommand = runningNow
                updateStateAndIndex()
                onStateChange?()
            }
            if !screenActivityWaiters.isEmpty {
                let waiters = screenActivityWaiters
                screenActivityWaiters.removeAll()
                for cont in waiters { cont.resume() }
            }
            scheduleScreenFlush()
        }
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            isExited = true
            self.exitCode = exitCode
            endedAt = Date()
            isRunningCommand = false
            trackedPID = 0
            recorder.finishInterrupted(exitCode: exitCode)
            flushScreen(sync: false)
            updateStateAndIndex()
            onStateChange?()
            let waiters = commandFinishWaiters
            commandFinishWaiters.removeAll()
            for cont in waiters { cont.resume(returning: lastCommand) }
            let activity = screenActivityWaiters
            screenActivityWaiters.removeAll()
            for cont in activity { cont.resume() }
        }
    }

    nonisolated func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            let dims = currentDimensions()
            return currentWindowSize(cols: dims.cols, rows: dims.rows)
        }
    }

    // MARK: - 辅助

    private func scheduleScreenFlush() {
        guard screenFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screenFlushWork = nil
                guard !self.tornDown else { return }
                self.flushScreen(sync: false)
            }
        }
        screenFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func updateStateAndIndex() {
        guard !isPreview, let logHandle else { return }
        let state = currentState()
        logHandle.writeState(state)
        if !tornDown {
            let folder = cwd.lastPathComponent
            let title = folder.isEmpty ? "终端" : "\(folder) 终端"
            let entry = TerminalLogStore.IndexEntry(
                session: sessionLabel,
                tabId: tabID,
                title: title,
                cwd: state.cwd,
                pid: state.pid,
                status: state.status,
                isSelected: isSelected,
                isBusy: state.isBusy,
                openedByWAI: openedByWAI,
                updatedAt: Date(),
                dirName: logHandle.dirName
            )
            TerminalLogStore.updateIndex(entry: entry, tabId: tabID, root: logRoot)
        }
    }

    private func syncLogState(handle: TerminalLogStore.SessionHandle, status: TerminalLogStore.Status, synchronous: Bool) {
        var state = currentState()
        state.status = status
        state.endedAt = state.endedAt ?? Date()
        if synchronous {
            handle.writeStateSync(state)
        } else {
            handle.writeState(state)
        }
    }

    private func activePID() -> pid_t {
        if let p = process?.shellPid, p > 1 { return p }
        return trackedPID
    }

    private func currentDimensions() -> (cols: Int, rows: Int) {
        let dims = terminalView.terminalInputStateSnapshot()?.dimensions
        return (max(dims?.cols ?? 80, 20), max(dims?.rows ?? 24, 5))
    }

    private func currentWindowSize(cols: Int, rows: Int) -> winsize {
        let frame = terminalView.frame
        return winsize(
            ws_row: UInt16(clamping: max(rows, 5)),
            ws_col: UInt16(clamping: max(cols, 20)),
            ws_xpixel: UInt16(clamping: max(Int(frame.width), 100)),
            ws_ypixel: UInt16(clamping: max(Int(frame.height), 100))
        )
    }

    private func withPrimaryFD<T>(_ body: (Int32) -> T?) -> T? {
        guard let process, case .success(let maybeFD) = process.duplicatePrimaryDescriptor(), let fd = maybeFD else {
            return nil
        }
        defer { close(fd) }
        return body(fd)
    }

    private func readTermios() -> termios? {
        withPrimaryFD { readTermios(fd: $0) }
    }

    private func readTermios(fd: Int32) -> termios? {
        var t = termios()
        return tcgetattr(fd, &t) == 0 ? t : nil
    }

    private static func processCwd(pid: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        let res = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnodeInfo, size)
        guard res == size else { return nil }
        return withUnsafePointer(to: vnodeInfo.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                let path = String(cString: cstr)
                return path.isEmpty ? nil : path
            }
        }
    }

    private static func resolvedShell() -> String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           !shell.isEmpty,
           FileManager.default.isExecutableFile(atPath: shell) {
            return shell
        }
        return "/bin/zsh"
    }

    /// 环境变量白名单:绝不继承 App 的 env(含 API key 与代理口令)。
    static func buildEnvironment(shell: String, mark: String, sourceEnv: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var env: [String: String] = [:]
        let home = sourceEnv["HOME"] ?? NSHomeDirectory()
        env["HOME"] = home
        env["USER"] = sourceEnv["USER"] ?? NSUserName()
        env["LOGNAME"] = sourceEnv["LOGNAME"] ?? NSUserName()
        env["SHELL"] = shell
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = sourceEnv["COLORTERM"] ?? "truecolor"
        env["LANG"] = sourceEnv["LANG"] ?? "zh_CN.UTF-8"
        if let lcAll = sourceEnv["LC_ALL"], !lcAll.isEmpty { env["LC_ALL"] = lcAll }
        env["TMPDIR"] = sourceEnv["TMPDIR"] ?? NSTemporaryDirectory()
        if let sshAuth = sourceEnv["SSH_AUTH_SOCK"], !sshAuth.isEmpty {
            env["SSH_AUTH_SOCK"] = sshAuth
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"

        if (shell as NSString).lastPathComponent == "zsh",
           let shimDir = AppPaths.terminalZshDir() {
            if let userZdotdir = sourceEnv["ZDOTDIR"], !userZdotdir.isEmpty {
                env["WAI_USER_ZDOTDIR"] = userZdotdir
            } else {
                env["WAI_USER_ZDOTDIR"] = home
                env["WAI_NO_ZDOTDIR"] = "1"
            }
            env["WAI_SHIM"] = shimDir.path
            env["WAI_MARK"] = mark
            env["ZDOTDIR"] = shimDir.path
        }

        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }
}
