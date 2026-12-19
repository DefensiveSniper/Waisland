import Combine
import Foundation

/// 一条转到后台的命令:右侧「后台任务」面板的一张卡。
struct BackgroundTaskRecord: Codable, Identifiable, Equatable, Sendable {
    /// 前六种与内核报告的 status 同名;interrupted = 内核进程没了,等不到结束
    enum Status: String, Codable, Sendable {
        case running, completed, failed, stopped, matched, timeout, interrupted
    }

    let id: String
    var title: String
    var command: String
    var sessionTitle: String
    var logPath: String?
    var startedAt: Date
    var endedAt: Date?
    var duration: TimeInterval?
    var status: Status = .running
    var exitCode: Int?
    var failureNote: String?
    /// 在界面上点停止停掉的
    var stoppedByUser = false
    var reportReceived: Bool?
    /// 结束时留下的日志末尾:日志文件被系统清掉后仍能看
    var tail: String?

    var isRunning: Bool { status == .running }
}

/// 后台命令的登记表,所有会话合在一起。内核的日志文件只有输出,名称、起止与结果记在这里。
@MainActor
final class BackgroundTaskStore: ObservableObject {
    static let limit = 30

    /// 在跑的在前(新开始的在上),结束的在后(新结束的在上)
    @Published private(set) var records: [BackgroundTaskRecord] = []

    private struct Owner { weak var chat: ChatSession? }
    /// 在跑的任务属于哪个会话、进程编号是什么;重启后在跑的都已中断,不落盘
    private var owners: [String: (owner: Owner, processID: String?)] = [:]
    /// 还没转到后台的命令:日志文件出现才算后台任务,前台直接跑完的不记
    private var candidates: [String: BackgroundTaskRecord] = [:]
    /// 无痕会话的任务只留在内存
    @Published private(set) var stopping: Set<String> = []
    private var unsaved: Set<String> = []
    // 面板可能被运行任务占满，最近的报告仍要挡住重复回执和迟到的启动事件。
    private var recentReportIDs: [String] = []
    private var file: URL?
    private let writer = DispatchQueue(label: "wai.background-tasks", qos: .utility)

    /// App 启动时接上存档;不接就只留在内存(单测、离屏出图)。
    func attach(file: URL) {
        self.file = file
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([BackgroundTaskRecord].self, from: data) else { return }
        let known = Set(records.map(\.id))
        records = Self.arranged(records + saved.filter { !known.contains($0.id) }.map { record in
            guard record.isRunning else { return record }
            let lastWrite = record.logPath.flatMap {
                try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date
            }
            return Self.ended(record, status: .interrupted, at: lastWrite ?? record.startedAt)
        })
        save()
    }

    static func key(_ call: String, in chat: ChatSession) -> String {
        "\(chat.threadID ?? chat.id.uuidString):\(call)"
    }

    // MARK: 登记

    /// 命令步骤的每次快照。`backgrounded`:回合收尾时确认它留在后台了。
    func observe(_ step: AgentStep, in chat: ChatSession, backgrounded: Bool = false) {
        guard step.kind == .command else { return }
        let id = Self.key(step.id, in: chat)
        guard !recentReportIDs.contains(id) else { return }
        if let index = records.firstIndex(where: { $0.id == id }) {
            if step.state == .done || step.state == .failed { finish(index, with: step) }
            return
        }
        if step.state == .running || step.state == .background {
            guard let processID = step.processID else { return }
            if candidates[id] == nil {
                candidates[id] = BackgroundTaskRecord(
                    id: id, title: step.title, command: step.raw.map(AppServerBridge.unwrapShell) ?? step.detail ?? "",
                    sessionTitle: chat.displayTitle,
                    logPath: BackgroundTaskLog.url(threadID: chat.threadID, processID: processID)?.path,
                    startedAt: step.startedAt ?? Date())
                owners[id] = (Owner(chat: chat), processID)
            }
            if backgrounded { promote(id) }
            return
        }
        guard let candidate = candidates[id] else { return }
        if Self.hasLog(candidate) {
            promote(id)
            if let index = records.firstIndex(where: { $0.id == id }) { finish(index, with: step) }
        } else {
            forget(id)
        }
    }

    /// 面板开着时定时调:回合还在跑、但命令已经转到后台的,从候选升为任务。
    func promoteBackgrounded() {
        for (id, candidate) in candidates where Self.hasLog(candidate) { promote(id) }
    }

    /// 内核的结束报告:退出码与结果以它为准。
    @discardableResult
    func apply(_ report: ExecReport, in chat: ChatSession) -> Bool {
        let id = Self.key(report.callID, in: chat)
        let existing = records.first { $0.id == id }
        guard existing?.reportReceived != true, !recentReportIDs.contains(id) else { return false }
        recentReportIDs.append(id)
        if recentReportIDs.count > Self.limit { recentReportIDs.removeFirst() }
        let now = Date()
        let seconds = ExecReport.seconds(report.duration).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        // 报告可先于步骤到达。只从已登记的进程取得日志路径。
        var record = existing ?? candidates[id] ?? BackgroundTaskRecord(
            id: id, title: report.description ?? report.command, command: report.command,
            sessionTitle: chat.displayTitle, logPath: nil, startedAt: now.addingTimeInterval(-(seconds ?? 0)))
        if let status = BackgroundTaskRecord.Status(rawValue: report.status), status != .running {
            record.status = status
        } else {
            record.status = report.failed ? .failed : .completed
        }
        record.reportReceived = true
        record.stoppedByUser = record.status == .stopped
        record.exitCode = report.exitCode
        record.failureNote = report.failure
        record.endedAt = record.endedAt ?? now
        record.duration = seconds ?? record.duration ?? max(0, now.timeIntervalSince(record.startedAt))
        record.tail = record.tail ?? BackgroundTaskLog.tail(of: record.logPath) ?? report.outputTail
        if !chat.memoryEnabled { unsaved.insert(id) }
        forget(id)
        records = Self.arranged(records.filter { $0.id != id } + [record])
        save()
        return true
    }

    /// 会话的内核进程没了:它名下还在跑的等不到结束了。
    func interrupt(_ chat: ChatSession) {
        promoteBackgrounded()
        for (id, entry) in owners where entry.owner.chat === chat || entry.owner.chat == nil {
            update(id) { if $0.isRunning { $0 = Self.ended($0, status: .interrupted, at: Date()) } }
            forget(id)
        }
    }

    // MARK: 停止

    func owner(of id: String) -> (chat: ChatSession, processID: String)? {
        guard let entry = owners[id], let chat = entry.owner.chat, let processID = entry.processID else { return nil }
        return (chat, processID)
    }

    func requestStop(_ id: String) -> Bool {
        owners[id] != nil && stopping.insert(id).inserted
    }

    func stopFailed(_ id: String) -> Bool {
        stopping.remove(id) != nil
    }

    // MARK: 内部

    private func promote(_ id: String) {
        guard let record = candidates.removeValue(forKey: id) else { return }
        if owners[id]?.owner.chat?.memoryEnabled == false { unsaved.insert(id) }
        records = Self.arranged(records + [record])
        save()
    }

    private func forget(_ id: String) {
        candidates[id] = nil
        release(id)
    }

    private func release(_ id: String) { owners[id] = nil; stopping.remove(id) }

    private func finish(_ index: Int, with step: AgentStep) {
        let record = records[index]
        guard record.isRunning else { return }
        update(record.id) {
            $0 = Self.ended($0, status: Self.status(of: step, record: record), at: Date())
            $0.exitCode = step.exitCode
            $0.failureNote = step.failureNote
            $0.duration = step.duration ?? $0.duration
            $0.tail = $0.tail ?? step.output.map { BackgroundTaskLog.clean($0) }
        }
        release(record.id)
    }

    /// 没有报告时按退出码认结果;`wait_for` 拼出来的脚本 124 是到时间、0 是等到了。
    private static func status(of step: AgentStep, record: BackgroundTaskRecord) -> BackgroundTaskRecord.Status {
        if step.exitCode == -1 { return .stopped }
        let waited = record.command.contains("end=$((SECONDS+") && record.command.contains("&& exit 124; sleep")
        if waited, step.exitCode == 124 { return .timeout }
        if step.state == .failed { return .failed }
        return waited ? .matched : .completed
    }

    private static func ended(_ record: BackgroundTaskRecord, status: BackgroundTaskRecord.Status,
                              at date: Date) -> BackgroundTaskRecord {
        var record = record
        record.status = status
        record.endedAt = date
        record.duration = max(0, date.timeIntervalSince(record.startedAt))
        record.tail = BackgroundTaskLog.tail(of: record.logPath)
        return record
    }

    /// 日志要晚于命令开始:进程编号会重复,旧日志不算。
    private static func hasLog(_ record: BackgroundTaskRecord) -> Bool {
        guard let path = record.logPath,
              let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        else { return false }
        return modified >= record.startedAt.addingTimeInterval(-2)
    }

    private static func arranged(_ records: [BackgroundTaskRecord]) -> [BackgroundTaskRecord] {
        let running = records.filter(\.isRunning).sorted { $0.startedAt > $1.startedAt }
        let ended = records.filter { !$0.isRunning }
            .sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
        return running + ended.prefix(max(0, limit - running.count))
    }

    private func update(_ id: String, _ change: (inout BackgroundTaskRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var next = records[index]
        change(&next)
        guard next != records[index] else { return }
        var all = records
        all[index] = next
        records = Self.arranged(all)
        save()
    }

    private func save() {
        unsaved.formIntersection(records.map(\.id))
        guard let file else { return }
        let payload = records.filter { !unsaved.contains($0.id) }
        writer.async {
            guard let data = try? JSONEncoder().encode(payload) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
            // 命令原文与输出可能含敏感内容,只给本人读
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    /// 退出前等最后一次写盘完成。
    func flush() { writer.sync {} }
}

/// 后台命令的日志文件:内核写在 `$TMPDIR/wai-exec/<线程>/<进程编号>.log`(内核继承岛的环境,TMPDIR 相同)。
enum BackgroundTaskLog {
    static func url(threadID: String?, processID: String?) -> URL? {
        guard let threadID, let processID else { return nil }
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: tmp, isDirectory: true)
            .appendingPathComponent("wai-exec", isDirectory: true)
            .appendingPathComponent(threadID, isDirectory: true)
            .appendingPathComponent("\(processID).log")
    }

    /// 日志末尾几行:只读文件尾部。没有文件或没有内容返回 nil。
    static func tail(of path: String?, lines: Int = 14, bytes: UInt64 = 8192) -> String? {
        guard let path, let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let text = clean(String(decoding: data, as: UTF8.self), lines: lines)
        return text.isEmpty ? nil : text
    }

    /// 去掉终端控制序列;用回车反复改写的进度行只留最后一次;每行与总行数都截短。
    static func clean(_ text: String, lines: Int = 14) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                String((line.split(separator: "\r").last ?? "").prefix(400))
            }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(lines)
            .joined(separator: "\n")
    }
}
