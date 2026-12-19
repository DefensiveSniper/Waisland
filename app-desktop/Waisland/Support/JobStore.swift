import Foundation

/// 网关凭证由提供商管理，任务只保存创建时的路由和推理参数。
struct JobModel: Codable, Equatable {
    let model: String
    let providerID: UUID?
    let baseURL: String
    var wireApi: String
    var effort: String

    var posture: ModelPosture {
        ModelPosture(model: model, effort: effort, wireApi: wireApi, providerID: providerID)
    }

    @MainActor static func capture(_ chat: ChatSession) -> Self {
        let config: AppServerBridge.Config
        if let bridge = chat.agent as? AppServerBridge {
            config = bridge.configSnapshot()
        } else {
            var template = AppServerBridge.Config.devDefault()
            template.apply(chat.posture)
            config = template
        }
        return Self(model: config.model, providerID: config.providerID, baseURL: config.baseURL,
                    wireApi: config.wireApi, effort: config.effort)
    }

    func selecting(_ model: String, provider: ModelProvider) -> Self {
        Self(model: model, providerID: provider.id, baseURL: provider.baseURL,
             wireApi: wireApi, effort: effort)
    }
}

/// 定时任务(job):岛侧唯一的定时原语。到点开独立会话跑一轮,模型调 tell_user 才有结果,不调即静默。
/// 落盘 `~/.wai/jobs/jobs.json`;设置页与内核工具(jobs_*)通过 `jobs.lock` 读写同一份。
struct ScheduledJob: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var schedule: JobSchedule
    var constraints: JobConstraints = JobConstraints()
    var prompt: String
    var createdModel: JobModel?
    var selectedModel: JobModel?
    var executionModel: JobModel? { selectedModel ?? createdModel }
    /// 上次运行留给下次的短笔记(进 prompt),模型用 jobs_update 改它。
    var scratch: String = ""
    /// 绑定的空间编号:运行时提示词带上空间目录,结果写进它的 data/;删空间时连带删掉。
    var space: String?
    /// 上报:跑出结果(tell_user)时交给主会话转告;关掉只记在首页。缺省开。
    var report: Bool = true
    var enabled: Bool = true
    /// 调度规则/约束最近一次变更或启用的时刻(防新建/恢复后立即误触发)。
    var scheduleUpdatedAt: Date?
    /// 最近一次按计划自动触发的时刻(与手动跑隔离,免得「立刻跑」吃掉当天计划)。
    var lastScheduledRunAt: Date?
    /// 最近一次实际运行时刻(含手动触发,仅作展示与排序)。
    var lastRunAt: Date?
    /// 单次任务(`once`)按计划触发并自动停用的时刻。
    var completedAt: Date?
    /// 上次运行的结果(回复首行);没跑成时是「⚠️ 报错原文」
    var lastResult: String?
    struct Run: Codable, Equatable {
        enum Status: String, Codable { case running, done, silent, stopped, failed, interrupted, timeout }
        let id: UUID
        var status: Status
    }
    var lastRun: Run?

    /// 没跑成的结果以它开头,后面是报错原文
    static let failureMark = "⚠️"

    /// 内置「主动检查」:主动性档位「高」时才跑,用户删不掉只能关。
    static let proactiveCheckID = "proactive-check"

    enum CodingKeys: String, CodingKey {
        case id, title, schedule, constraints
        case createdModel, selectedModel, prompt, scratch, space, report, enabled
        case scheduleUpdatedAt, lastScheduledRunAt, lastRunAt, completedAt, lastResult, lastRun
    }

    init(id: String, title: String, schedule: JobSchedule, constraints: JobConstraints = JobConstraints(),
         prompt: String, scratch: String = "", space: String? = nil, report: Bool = true, enabled: Bool = true,
         scheduleUpdatedAt: Date? = nil, lastScheduledRunAt: Date? = nil, lastRunAt: Date? = nil,
         completedAt: Date? = nil, lastResult: String? = nil) {
        self.id = id
        self.title = title
        self.schedule = schedule
        self.constraints = constraints
        self.prompt = prompt
        self.scratch = scratch
        self.space = space
        self.report = report
        self.enabled = enabled
        self.scheduleUpdatedAt = scheduleUpdatedAt
        self.lastScheduledRunAt = lastScheduledRunAt
        self.lastRunAt = lastRunAt
        self.completedAt = completedAt
        self.lastResult = lastResult
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        prompt = try c.decode(String.self, forKey: .prompt)
        createdModel = try c.decodeIfPresent(JobModel.self, forKey: .createdModel)
        selectedModel = try c.decodeIfPresent(JobModel.self, forKey: .selectedModel)
        scratch = try c.decodeIfPresent(String.self, forKey: .scratch) ?? ""
        let rawSpace = try c.decodeIfPresent(String.self, forKey: .space)
        space = rawSpace.flatMap { $0.isEmpty ? nil : $0 }
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        report = try c.decodeIfPresent(Bool.self, forKey: .report) ?? true
        scheduleUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .scheduleUpdatedAt)
        lastScheduledRunAt = try c.decodeIfPresent(Date.self, forKey: .lastScheduledRunAt)
        lastRunAt = try c.decodeIfPresent(Date.self, forKey: .lastRunAt)
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        lastRun = try c.decodeIfPresent(Run.self, forKey: .lastRun)
        lastResult = try c.decodeIfPresent(String.self, forKey: .lastResult)
        constraints = try c.decodeIfPresent(JobConstraints.self, forKey: .constraints) ?? JobConstraints()

        schedule = try c.decode(JobSchedule.self, forKey: .schedule)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(schedule, forKey: .schedule)
        if !constraints.isEmpty { try c.encode(constraints, forKey: .constraints) }
        try c.encode(prompt, forKey: .prompt)
        try c.encodeIfPresent(createdModel, forKey: .createdModel)
        try c.encodeIfPresent(selectedModel, forKey: .selectedModel)
        try c.encode(scratch, forKey: .scratch)
        if let space, !space.isEmpty { try c.encode(space, forKey: .space) }
        if !report { try c.encode(report, forKey: .report) }
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(scheduleUpdatedAt, forKey: .scheduleUpdatedAt)
        try c.encodeIfPresent(lastScheduledRunAt, forKey: .lastScheduledRunAt)
        try c.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try c.encodeIfPresent(completedAt, forKey: .completedAt)
        try c.encodeIfPresent(lastRun, forKey: .lastRun)
        try c.encodeIfPresent(lastResult, forKey: .lastResult)
    }

    /// 上次没跑成时的报错原文;跑成了、还没出结果或没跑过为 nil
    var failure: String? {
        if let status = lastRun?.status, ![.failed, .timeout, .interrupted].contains(status) { return nil }
        guard let result = lastResult, result.hasPrefix(Self.failureMark) else { return nil }
        let raw = result.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "没有报错原文" : raw
    }

    /// 调度计算基线：计划触发与规则变更里较晚的那个。
    var scheduleAnchor: Date? {
        [lastScheduledRunAt, scheduleUpdatedAt].compactMap { $0 }.max()
    }

    var scheduleLabel: String { schedule.label }

    /// 单次任务的时刻已经用掉或过去了：要再启动得先给它一个新时刻。
    func needsNewTime(now: Date = Date(), calendar: Calendar = .jobs) -> Bool {
        guard case .once(let at) = schedule else { return false }
        return completedAt != nil || (JobSchedule.parseLocalDateTime(at, calendar: calendar) ?? .distantPast) <= now
    }

    /// 单次任务用完之后的标签:跑过了,或者时刻过去了没跑成。
    var spentLabel: String? {
        guard schedule.isOnce, !enabled else { return nil }
        return completedAt != nil ? "已执行" : needsNewTime() ? "已过期" : nil
    }

    /// 换规则。基线从现在算起，免得刚改完就补跑；跑完或过期的单次任务给了新时刻、换了别的节奏,就重新启用。
    mutating func reschedule(_ schedule: JobSchedule, constraints: JobConstraints, now: Date = Date()) {
        guard schedule != self.schedule || constraints != self.constraints else { return }
        if schedule != self.schedule, schedule.isOnce || needsNewTime(now: now) {
            completedAt = nil
            enabled = true
        }
        self.schedule = schedule
        self.constraints = constraints
        scheduleUpdatedAt = now
    }

    /// 开跑时记账。手动跑只记 `lastRunAt`,不动计划基线;计划触发另记 `lastScheduledRunAt`,单次任务就此停用。
    mutating func markStarted(_ trigger: JobTrigger, now: Date) {
        if trigger == .scheduled {
            lastScheduledRunAt = now
            if schedule.isOnce {
                completedAt = now
                enabled = false
            }
        }
        lastRunAt = now
        lastRun = Run(id: UUID(), status: .running)
        lastResult = nil
    }

    /// 开关。时刻已过的单次任务打不开，返回 false。
    @discardableResult
    mutating func setEnabled(_ on: Bool, now: Date = Date()) -> Bool {
        guard on != enabled else { return true }
        if on, needsNewTime(now: now) { return false }
        enabled = on
        if on { scheduleUpdatedAt = now }
        return true
    }

    /// 到点判定：统一委托给 `JobScheduleEngine`。
    func isDue(now: Date = Date(), quiet: QuietHours? = nil, ignoringEnabled: Bool = false,
               calendar: Calendar = .jobs) -> Bool {
        JobScheduleEngine.isDue(self, now: now, quiet: quiet, ignoringEnabled: ignoringEnabled, calendar: calendar)
    }

    static func parseClock(_ text: String) -> (Int, Int)? {
        JobSchedule.parseClock(text)
    }
}

enum JobStore {
    static var fileURLOverride: URL?
    static var fileURL: URL {
        fileURLOverride ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wai/jobs/jobs.json")
    }
    private static let lock = NSRecursiveLock()
    private static var _lastLoadError: String?
    private static var _lastLoadWarning: String?

    /// 最近一次整份文件损坏（写操作已暂停，防止覆盖丢失）。
    static var lastLoadError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastLoadError
    }

    /// 最近一次单条记录解析失败（已原样保留未知条目）。
    static var lastLoadWarning: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastLoadWarning
    }

    private enum StoreSnapshot {
        case missing
        case loaded(jobs: [ScheduledJob], unparseable: [Any], warnings: [String])
        case corrupted(String)
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    /// 整段「读-改-写」持锁:进程内挡并发调用,文件锁挡内核的 jobs_* 工具(各会话的内核都写这份文件)。
    private static func transaction<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let fd = open(fileURL.deletingPathExtension().appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o644)
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        if fd >= 0 { flock(fd, LOCK_EX) }
        return body()
    }

    private static func loadSnapshot() -> StoreSnapshot {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            _lastLoadError = nil
            _lastLoadWarning = nil
            return .missing
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let msg = error.localizedDescription
            _lastLoadError = msg
            _lastLoadWarning = nil
            return .corrupted(msg)
        }
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data)
        } catch {
            let msg = "JSON 语法有误: \(error.localizedDescription)"
            _lastLoadError = msg
            _lastLoadWarning = nil
            return .corrupted(msg)
        }
        guard let array = rawObj as? [Any] else {
            let msg = "顶层结构必须是 JSON 数组"
            _lastLoadError = msg
            _lastLoadWarning = nil
            return .corrupted(msg)
        }

        let decoder = makeDecoder()
        var jobs: [ScheduledJob] = []
        var unparseable: [Any] = []
        var warnings: [String] = []
        for (index, element) in array.enumerated() {
            guard JSONSerialization.isValidJSONObject(element),
                  let itemData = try? JSONSerialization.data(withJSONObject: element)
            else {
                unparseable.append(element)
                warnings.append("第 \(index + 1) 项不是合法 JSON 对象")
                continue
            }
            do {
                jobs.append(try decoder.decode(ScheduledJob.self, from: itemData))
            } catch {
                unparseable.append(element)
                warnings.append("第 \(index + 1) 项解析失败: \(error.localizedDescription)")
            }
        }
        _lastLoadError = nil
        _lastLoadWarning = warnings.isEmpty ? nil : "有 \(warnings.count) 条定时任务解析失败，已保留原数据不覆盖"
        return .loaded(jobs: jobs, unparseable: unparseable, warnings: warnings)
    }

    @discardableResult
    private static func writeSnapshot(jobs: [ScheduledJob], unparseable: [Any]) -> Bool {
        let encoder = makeEncoder()
        guard let encoded = try? encoder.encode(jobs),
              let validArray = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any]
        else { return false }
        let combined = validArray + unparseable
        guard JSONSerialization.isValidJSONObject(combined),
              var data = try? JSONSerialization.data(withJSONObject: combined,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return false }
        data.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            return false
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
        return true
    }

    static func load() -> [ScheduledJob] {
        lock.lock(); defer { lock.unlock() }
        switch loadSnapshot() {
        case .loaded(let jobs, _, _): return jobs
        case .missing, .corrupted: return []
        }
    }

    /// 整份保存：如果原文件已损坏则拒绝覆盖，并保留无法解析的原始条目。
    static func save(_ jobs: [ScheduledJob]) {
        transaction {
            let unparseable: [Any]
            switch loadSnapshot() {
            case .corrupted:
                return
            case .loaded(_, let kept, _):
                unparseable = kept
            case .missing:
                unparseable = []
            }
            _ = writeSnapshot(jobs: jobs, unparseable: unparseable)
        }
    }

    /// 这个进程刚写过任务文件:首页据此马上重读,不等下一轮(内核 jobs_* 改的照旧等轮询)
    static let didChange = Notification.Name("JobStore.didChange")

    /// 原地改一条(按 id);不存在或文件损坏返回 false。
    @discardableResult
    static func update(id: String, _ mutate: (inout ScheduledJob) -> Void) -> Bool {
        transaction {
            var jobs: [ScheduledJob]
            let unparseable: [Any]
            switch loadSnapshot() {
            case .corrupted:
                return false
            case .missing:
                return false
            case .loaded(let loaded, let kept, _):
                jobs = loaded
                unparseable = kept
            }
            guard let i = jobs.firstIndex(where: { $0.id == id }) else { return false }
            mutate(&jobs[i])
            return writeSnapshot(jobs: jobs, unparseable: unparseable)
        }
    }

    @discardableResult
    static func upsert(_ job: ScheduledJob) -> Bool {
        transaction {
            var jobs: [ScheduledJob]
            let unparseable: [Any]
            switch loadSnapshot() {
            case .corrupted:
                return false
            case .missing:
                jobs = []; unparseable = []
            case .loaded(let loaded, let kept, _):
                jobs = loaded; unparseable = kept
            }
            if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job } else { jobs.append(job) }
            return writeSnapshot(jobs: jobs, unparseable: unparseable)
        }
    }

    @discardableResult
    static func remove(id: String) -> Bool {
        transaction {
            var jobs: [ScheduledJob]
            let unparseable: [Any]
            switch loadSnapshot() {
            case .corrupted, .missing:
                return false
            case .loaded(let loaded, let kept, _):
                jobs = loaded; unparseable = kept
            }
            guard !jobs.contains(where: { $0.id == id && $0.lastRun?.status == .running }) else { return false }
            let before = jobs.count
            jobs.removeAll { $0.id == id }
            guard jobs.count != before else { return false }
            return writeSnapshot(jobs: jobs, unparseable: unparseable)
        }
    }

    /// 启动时只结算上个进程留下的运行，保留已消费的计划触发点。
    static func recoverInterruptedRuns() {
        transaction {
            guard case .loaded(var jobs, let kept, _) = loadSnapshot() else { return }
            var changed = false
            for i in jobs.indices where jobs[i].lastRun?.status == .running {
                jobs[i].lastRun?.status = .interrupted
                jobs[i].lastResult = ScheduledJob.failureMark + " 应用退出，任务中断"
                changed = true
            }
            if changed { _ = writeSnapshot(jobs: jobs, unparseable: kept) }
        }
    }

    /// 内置「主动检查」的提示词。屏幕上发生的事由观察信号漏斗推送,这里只看日程与待办的前瞻。
    static let proactiveCheckPrompt = """
        看一眼今天剩余的日程(list_events)和待办(list_reminders),判断有没有**值得现在就告诉用户**的事:\
        临近的日程缺信息、快到期还没完成的待办、用户之前让你盯着的东西有了变化。\
        屏幕上发生的事由观察信号另行送达,不用去查观察记录。
        每轮先用 jobs_update 把检查时间和结论写入本任务的 scratch，确认保存成功后再决定是否上报。
        有值得上报的事，最后单独调用一次 tell_user 说清情况和下一步，提交成功立即结束任务。没有就静默结束。
        """

    /// 内置「主动检查」缺席时补上(默认关;主动性「高」档打开)。
    /// 若文件损坏则绝不写入，防止启动时把用户的任务表覆盖清空。
    static func ensureProactiveCheck(now: Date = Date(), model: JobModel? = nil) {
        transaction {
            var jobs: [ScheduledJob]
            let unparseable: [Any]
            switch loadSnapshot() {
            case .corrupted:
                return
            case .missing:
                jobs = []; unparseable = []
            case .loaded(let loaded, let kept, _):
                jobs = loaded; unparseable = kept
            }

            var changed = false
            if !jobs.contains(where: { $0.id == ScheduledJob.proactiveCheckID }) {
                jobs.insert(ScheduledJob(
                    id: ScheduledJob.proactiveCheckID, title: "主动检查",
                    schedule: .interval(everyMinutes: 30), prompt: proactiveCheckPrompt,
                    enabled: false, scheduleUpdatedAt: now), at: 0)
                jobs[0].createdModel = model
                changed = true
            }
            for i in jobs.indices where jobs[i].scheduleAnchor == nil && jobs[i].schedule.isRecurring {
                if jobs[i].enabled || jobs[i].id == ScheduledJob.proactiveCheckID {
                    jobs[i].scheduleUpdatedAt = now
                    changed = true
                }
            }
            if changed {
                _ = writeSnapshot(jobs: jobs, unparseable: unparseable)
            }
        }
    }

    static func slug(from title: String) -> String {
        let base = title.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let trimmed = base.split(separator: "-").joined(separator: "-")
        let short = trimmed.isEmpty ? "job" : String(trimmed.prefix(24))
        return short + "-" + String(UUID().uuidString.prefix(4)).lowercased()
    }
}
