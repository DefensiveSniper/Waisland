import Foundation
import SwiftTerm

/// 从终端 PTY 字节流中同步解析 OSC 133;E/C/D/W 命令标记,切出每条命令的起止、来源与渲染后输出。
/// 纯逻辑可离屏单测:喂字节流即可验证跨回调拆包、伪造标记、退格、进度条、备用屏与语法错误。
final class TerminalRecorder {
    enum Writer: Hashable, Sendable {
        case user
        case wai
    }

    enum Origin: String, Codable, Equatable, Sendable {
        case user
        case wai
        case mixed
    }

    struct CommandRecord: Codable, Equatable, Sendable {
        let n: Int
        let command: String
        let cwd: String?
        let startedAt: Date
        let endedAt: Date
        let exitCode: Int32?
        let by: Origin
        let output: String
        let truncated: Bool
        /// 没等到结束标记:还在跑,或 shell 退出、关标签时被打断
        var unfinished: Bool? = nil
    }

    struct PendingCommand: Equatable {
        let n: Int
        var command: String
        var by: Origin
        var started: Bool
        let startedAt: Date
    }

    /// 一行输入由谁写的。用户敲的内容不留,只有 WAI 整行写的留原文,用来认出是不是这一条。
    private struct InputLine {
        var writers: Set<Writer> = []
        var waiText: String?
        /// 命令跑着时或提示符出来之前写的:可能已被程序读走,等提示符报告这一行是空的就作废
        var early = false
    }

    static let maxOutputLines = 5000

    let mark: String
    var cols: Int {
        didSet { if cols != oldValue { screen?.resize(cols: max(cols, 20), rows: Self.screenRows) } }
    }
    var onRecord: ((CommandRecord) -> Void)?
    var onCwdChange: ((String) -> Void)?
    var onCommandFinish: ((CommandRecord?) -> Void)?

    private(set) var cwd: String?
    private(set) var current: PendingCommand?
    private(set) var hasSeenMarks = false
    private(set) var lastCompleted: CommandRecord?
    private(set) var nextNumber: Int
    private var splitter: Osc133Splitter
    /// 已写进终端、shell 还没读走的各行,最后一项是正在敲的那行(至少有一项)
    private var lines: [InputLine] = [InputLine()]
    private var sawPrompt = false
    private var sawLineReport = false
    private var lineHasText = false
    /// 当前命令的输出边收边画在这里:复用单个实例并按需重置,避免每条命令重复分配 50×5200 缓冲
    private var screen: Terminal?
    private var screenDirty = false

    init(mark: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""),
         cols: Int = 80,
         initialCwd: String? = nil,
         startingNumber: Int = 1) {
        self.mark = mark
        self.cols = max(cols, 20)
        self.cwd = initialCwd
        self.nextNumber = max(startingNumber, 1)
        self.splitter = Osc133Splitter(mark: mark)
    }

    var isCommandRunning: Bool { current?.started == true }
    /// 正在跑的那条的序号
    var runningNumber: Int? { isCommandRunning ? current?.n : nil }
    /// 用户有没提交的字:当前行敲了半截(含命令跑着时预先敲的),或续行里前面几行有用户写的。
    var hasUncommittedUserInput: Bool {
        if lines[lines.count - 1].writers.contains(.user) { return true }
        // 回车没交出去(在补全菜单里选了一项):行里还有字
        if lineHasText, !isCommandRunning, lines.contains(where: { $0.writers.contains(.user) }) { return true }
        return current.map { !$0.started && $0.by != .wai } ?? false
    }

    /// 取出当前正在执行中的命令已产生的渲染输出；若尚无命令或尚未收到 C 标记则返回 nil。
    func currentOutput(maxLines: Int = maxOutputLines) -> String? {
        guard let current, current.started else { return nil }
        return Self.text(of: screen, maxLines: maxLines).text
    }

    /// 正在跑的那条,按已产生的输出给一份快照(还没结束,不落盘)。
    func runningRecord(now: Date = Date()) -> CommandRecord? {
        guard let current, current.started else { return nil }
        return record(for: current, exitCode: nil, unfinished: true, now: now)
    }

    /// shell 退出或关标签时把没等到结束标记的命令收尾。`exitCode` 是 shell 自己的退出码(`exit 3`、`exec`),关标签时没有。
    func finishInterrupted(exitCode: Int32?, now: Date = Date()) {
        finish(exitCode: exitCode, unfinished: exitCode == nil, now: now)
        lines = [InputLine()]
    }

    /// `readByProgram`:正在跑的程序逐键读键盘,这些字不会留给提示符。
    func noteUserInput(_ bytes: [UInt8] = [], readByProgram: Bool = false) {
        guard !readByProgram else { return }
        note(bytes, by: .user, text: nil)
    }

    func noteWaiInput(_ text: String, bytes: [UInt8]? = nil, readByProgram: Bool = false) {
        if current?.started == true {
            let clean = text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            if !clean.isEmpty {
                let marker = "「WAI 输入：\(clean)」\r\n"
                screen?.feed(byteArray: Array(marker.utf8))
                screenDirty = true
            }
        }
        guard !readByProgram else { return }
        note(bytes ?? Array(text.utf8), by: .wai, text: bytes == nil ? text : nil)
    }

    private func note(_ bytes: [UInt8], by writer: Writer, text: String?) {
        if bytes.isEmpty { add(writer, text: nil) }
        var rest = bytes[...]
        while !rest.isEmpty {
            // 回车交行,ctrl-c 冲掉;命令跑着时 ctrl-\ 与 ctrl-z 也冲掉,ctrl-d 把这行交给程序,ctrl-u 删整行
            let end = rest.firstIndex {
                [0x0D, 0x0A, 0x03].contains($0) || isCommandRunning && [0x1C, 0x1A, 0x04, 0x15].contains($0)
            }
            let typed = rest[..<(end ?? rest.endIndex)]
            if !typed.isEmpty { add(writer, text: text == nil ? nil : String(decoding: typed, as: UTF8.self)) }
            guard let end else { return }
            switch rest[end] {
            case 0x0D, 0x0A:
                // 只按了回车的空行也有主
                add(writer, text: text == nil ? nil : "")
                lines.append(InputLine(early: isEarly))
                if lines.count > 64 { lines.removeFirst() }
            case 0x04, 0x15: lines[lines.count - 1] = InputLine(early: isEarly)
            default: lines = [InputLine(early: isEarly)]
            }
            rest = rest[rest.index(after: end)...]
        }
    }

    private var isEarly: Bool { isCommandRunning || !sawPrompt }

    private func add(_ writer: Writer, text: String?) {
        var line = lines.removeLast()
        let fresh = line.writers.isEmpty
        if fresh { line.early = isEarly }
        line.writers.insert(writer)
        if let text, writer == .wai, fresh || line.waiText != nil {
            line.waiText = (line.waiText ?? "") + text
        } else {
            line.waiText = nil
        }
        lines.append(line)
    }

    /// shell 读走了一行:有 WAI 写的、原文相同的就认那行,否则认最早的一行。
    private func takeLine(_ text: String) -> Set<Writer> {
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }
        let index = lines.firstIndex { $0.writers == [.wai] && $0.waiText.map(trim) == trim(text) } ?? 0
        lineHasText = false
        let taken = lines[index].writers
        lines.removeFirst(index + 1)
        if lines.isEmpty { lines = [InputLine()] }
        return taken
    }

    /// zsh 报告当前行有没有字。空:预先写的都已被程序读走,用户敲的也删光了。有字却不知道谁写的,算用户的。
    private func lineReported(isEmpty: Bool) {
        sawLineReport = true
        guard !isCommandRunning else { return }
        lineHasText = !isEmpty
        if isEmpty {
            lines.removeAll { $0.early }
            if lines.isEmpty { lines = [InputLine()] }
            lines[lines.count - 1].writers.remove(.user)
        } else if lines.allSatisfy({ $0.writers.isEmpty }) {
            lines[lines.count - 1].writers = [.user]
        }
    }

    func ingest(_ slice: ArraySlice<UInt8>, now: Date = Date()) {
        for piece in splitter.split(slice) {
            switch piece {
            case .bytes(let bytes):
                if current != nil {
                    screen?.feed(byteArray: bytes)
                    if !bytes.isEmpty { screenDirty = true }
                }
            case .line(let text):
                hasSeenMarks = true
                // 命令已经 C 了就忽略后来的 E(vared 会在命令跑着时再发一次)
                if current?.started != true {
                    let origin = Self.origin(from: takeLine(text))
                    // 续行:前面几行也算
                    let before = current?.by ?? origin
                    current = PendingCommand(
                        n: nextNumber,
                        command: text,
                        by: before == origin ? origin : .mixed,
                        started: false,
                        startedAt: now
                    )
                    resetScreen()
                }
            case .start(let command):
                hasSeenMarks = true
                let origin = current?.by ?? Self.origin(from: takeLine(command))
                let startedAt = current?.startedAt ?? now
                current = PendingCommand(
                    n: nextNumber,
                    command: command,
                    by: origin,
                    started: true,
                    startedAt: startedAt
                )
                resetScreen()
            case .buffer(let isEmpty):
                lineReported(isEmpty: isEmpty)
            case .end(let exitCode, let newCwd):
                hasSeenMarks = true
                if let newCwd, !newCwd.isEmpty, newCwd != cwd {
                    cwd = newCwd
                    onCwdChange?(newCwd)
                }
                let finished = finish(exitCode: exitCode, now: now)
                // 等行报告来核对;从来没有报告的 shell 没法核对,照旧清空
                if sawPrompt, !sawLineReport { lines = [InputLine()] }
                for i in lines.indices { lines[i].early = true }
                sawPrompt = true
                lineHasText = false
                onCommandFinish?(finished)
            }
        }
    }

    /// 结束当前命令(如有),返回写入的记录;空回车或无 E/C 的 D 返回 nil。
    @discardableResult
    private func finish(exitCode: Int32?, unfinished: Bool = false, now: Date) -> CommandRecord? {
        guard let pending = current else { return nil }
        let record = record(for: pending, exitCode: exitCode, unfinished: unfinished, now: now)
        current = nil
        // 只有 E 没有 C 且画出来没字的:空回车,不写记录
        if !pending.started && record.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        nextNumber += 1
        lastCompleted = record
        onRecord?(record)
        return record
    }

    private func record(for pending: PendingCommand, exitCode: Int32?, unfinished: Bool, now: Date) -> CommandRecord {
        let rendered = Self.text(of: screen, maxLines: Self.maxOutputLines)
        return CommandRecord(
            n: pending.n,
            command: pending.command,
            cwd: cwd,
            startedAt: pending.startedAt,
            endedAt: now,
            exitCode: pending.started ? exitCode : nil,
            by: pending.by,
            output: rendered.text,
            truncated: rendered.truncated,
            unfinished: unfinished && pending.started ? true : nil
        )
    }

    private static func origin(from writers: Set<Writer>) -> Origin {
        if writers.contains(.user) && writers.contains(.wai) { return .mixed }
        if writers.contains(.wai) { return .wai }
        return .user
    }

    private static let screenRows = 50

    private func resetScreen() {
        if let existing = screen {
            guard screenDirty else { return }
            existing.resetToInitialState()
            screenDirty = false
        } else {
            screen = makeScreen()
            screenDirty = false
        }
    }

    private func makeScreen() -> Terminal {
        Terminal(
            delegate: QuietTerminalDelegate.shared,
            options: TerminalOptions(cols: max(cols, 20), rows: Self.screenRows, scrollback: Self.maxOutputLines + 200)
        )
    }

    /// 取主缓冲文字(备用屏内容不进主缓冲,自动排除;退格/进度条/clear 均自然处理)。
    private static func text(of screen: Terminal?, maxLines: Int) -> (text: String, truncated: Bool) {
        guard let terminal = screen else { return ("", false) }
        let data = terminal.getBufferAsData(kind: .normal)
        let raw = String(decoding: data, as: UTF8.self)
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            line[..<(line.lastIndex { !$0.isWhitespace }.map(line.index(after:)) ?? line.startIndex)]
        }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        let truncated = lines.count > maxLines
        if truncated {
            lines = Array(lines.suffix(maxLines))
        }
        return (lines.joined(separator: "\n"), truncated)
    }
}

private final class QuietTerminalDelegate: TerminalDelegate {
    static let shared = QuietTerminalDelegate()
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

/// 同步拆出 `\e]133;<E|C|D|W>;<mark>;…(\a|\e\\)` 标记;不完整的前缀留到下一批字节,对不上 mark 的原样放回输出流。
struct Osc133Splitter {
    enum Piece: Equatable {
        case bytes([UInt8])
        case line(String)
        case start(String)
        case end(exitCode: Int32?, cwd: String?)
        case buffer(isEmpty: Bool)
    }

    private static let prefixBytes: [UInt8] = Array("\u{1B}]133;".utf8)
    private static let maxPendingBytes = 64 * 1024

    private let mark: String
    private var buffer: [UInt8] = []

    init(mark: String) {
        self.mark = mark
    }

    mutating func split(_ slice: ArraySlice<UInt8>) -> [Piece] {
        guard !slice.isEmpty else { return [] }
        buffer.append(contentsOf: slice)
        var pieces: [Piece] = []
        var cursor = 0

        func emitBytes(_ range: Range<Int>) {
            guard !range.isEmpty else { return }
            let chunk = Array(buffer[range])
            if case .bytes(var existing)? = pieces.last {
                existing.append(contentsOf: chunk)
                pieces[pieces.count - 1] = .bytes(existing)
            } else {
                pieces.append(.bytes(chunk))
            }
        }

        while cursor < buffer.count {
            guard let esc = buffer[cursor...].firstIndex(of: 0x1B) else {
                emitBytes(cursor..<buffer.count)
                cursor = buffer.count
                break
            }
            if esc > cursor {
                emitBytes(cursor..<esc)
                cursor = esc
            }
            let remaining = buffer.count - cursor
            // 还不够判断是不是 `\e]133;` 前缀:先留着等下一批
            if remaining < Self.prefixBytes.count {
                if buffer[cursor...].elementsEqual(Self.prefixBytes.prefix(remaining)) {
                    break
                }
                emitBytes(cursor..<(cursor + 1))
                cursor += 1
                continue
            }
            // 不是 `\e]133;`:放行这一个 ESC
            if !buffer[cursor..<(cursor + Self.prefixBytes.count)].elementsEqual(Self.prefixBytes) {
                emitBytes(cursor..<(cursor + 1))
                cursor += 1
                continue
            }
            // 是 `\e]133;` 开头:找结束符 BEL (0x07) 或 ST (0x1B 0x5C)
            var search = cursor + Self.prefixBytes.count
            var contentEnd: Int?
            var sequenceEnd: Int?
            while search < buffer.count {
                let b = buffer[search]
                if b == 0x07 {
                    contentEnd = search
                    sequenceEnd = search + 1
                    break
                }
                if b == 0x1B {
                    if search + 1 >= buffer.count {
                        // ST 可能跨块拆开,等下一字节
                        break
                    }
                    if buffer[search + 1] == 0x5C {
                        contentEnd = search
                        sequenceEnd = search + 2
                        break
                    }
                    // 里面冒出新的 ESC(非 ST):前一段没正常闭合,把第一个 ESC 当普通字节放行
                    emitBytes(cursor..<(cursor + 1))
                    cursor += 1
                    search = -1
                    break
                }
                search += 1
            }
            if search == -1 { continue }
            guard let contentEnd, let sequenceEnd else {
                // 未收完:超过上限当垃圾放行,否则留给下次
                if remaining > Self.maxPendingBytes {
                    emitBytes(cursor..<(cursor + 1))
                    cursor += 1
                    continue
                }
                break
            }
            let payloadBytes = Array(buffer[(cursor + Self.prefixBytes.count)..<contentEnd])
            if let parsed = parse(payloadBytes) {
                pieces.append(parsed)
            } else {
                emitBytes(cursor..<sequenceEnd)
            }
            cursor = sequenceEnd
        }

        if cursor > 0 {
            buffer.removeFirst(cursor)
        }
        return pieces
    }

    private func parse(_ payloadBytes: [UInt8]) -> Piece? {
        guard let payload = String(bytes: payloadBytes, encoding: .utf8) else { return nil }
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[1] == mark else { return nil }
        switch parts[0] {
        case "E":
            guard parts.count == 3, let text = decodeBase64(parts[2]) else { return nil }
            return .line(text)
        case "C":
            guard parts.count == 3, let cmd = decodeBase64(parts[2]) else { return nil }
            return .start(cmd)
        case "W":
            guard parts.count == 3 else { return nil }
            return .buffer(isEmpty: parts[2] == "0")
        case "D":
            guard parts.count == 4 else { return nil }
            let code = Int32(parts[2])
            let dir = decodeBase64(parts[3])
            return .end(exitCode: code, cwd: dir)
        default:
            return nil
        }
    }

    private func decodeBase64(_ encoded: String) -> String? {
        if encoded.isEmpty { return "" }
        guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
