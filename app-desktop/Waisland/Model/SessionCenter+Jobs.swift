import Foundation

@MainActor
final class JobRun {
    let job: ScheduledJob
    let id: UUID
    var timeout: Task<Void, Never>?
    var outcome: ScheduledJob.Run.Status = .running
    init(job: ScheduledJob, id: UUID) {
        self.job = job
        self.id = id
    }
    deinit { timeout?.cancel() }
}

enum JobTrigger {
    case manual
    case scheduled
}

/// 每次运行使用独立线程，跨次状态由 scratch 传递。
/// 成功且开启上报的任务通过 tell_user 向主会话投递结果。
@MainActor
extension SessionCenter {

    static let jobRole = """
        你在执行一条定时任务。这一轮由岛按计划触发,不是用户在跟你说话,用户也看不到这一轮的过程。
        - 按任务说明把事做完,能自己解决的常规问题自己解决。
        - 需要用户拍板的事(花钱、删东西、对外发消息、二选一)用 request_user_input 问,一次问一个具体问题。
        - 完成检查和操作后，若有状态要留给下次运行，先用 jobs_update 传本任务的 id 和 scratch，等工具确认保存成功。
        - 最后，有值得告诉用户的结果才单独调用一次 tell_user，写清结果和下一步。不要与 jobs_update 同批调用。提交成功立即结束任务。
        - 这一轮正文用户看不到。任务要求回复的内容一律写进 tell_user，由主会话转告（关闭上报时只记在首页）。没有值得上报的事就静默结束。
        """

    /// 跑一条任务。同一条任务正在跑时不另起一份,返回 false。
    /// 手动跑只记 `lastRunAt`,不影响计划基线 `lastScheduledRunAt` 或单次任务完成状态;
    /// 计划触发额外记 `lastScheduledRunAt`,若为单次任务则记 `completedAt` 并自动停用。
    @discardableResult
    func runJob(_ job: ScheduledJob, trigger: JobTrigger = .manual) -> Bool {
        guard !schedulingPaused, !isShuttingDown, jobRuns[job.id] == nil else { return false }
        let now = Date()
        // 结果随开跑一起清掉:运行期间「上次运行」与「结果」不会是两次不同运行的拼接。
        var started: ScheduledJob?
        let recorded = JobStore.update(id: job.id) {
            guard $0.lastRun?.status != .running else { return }
            $0.markStarted(trigger, now: now)
            started = $0
        }
        guard recorded, let job = started, let run = job.lastRun else { return false }
        guard let chat = makeJobChat(job) else {
            JobStore.update(id: job.id) {
                guard $0.lastRun?.id == run.id else { return }
                $0.lastRun?.status = .failed
                $0.lastResult = ScheduledJob.failureMark + " 执行模型的网关已变更，请重新选择模型"
            }
            RunTracker.shared.refreshJobs()
            return false
        }
        chat.jobRun = JobRun(job: job, id: run.id)
        jobRuns[job.id] = chat
        RunTracker.shared.refreshJobs()
        let scratch = job.scratch.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空的也明说,免得模型去任务列表里翻
        let scratchNote = scratch.isEmpty
            ? "这条任务的 scratch 是空的(第一次运行,或之前的运行没留笔记),不用再去查。"
            : "上次运行留下的 scratch:\n\(scratch)"
        let agentText = """
            <island_job id="\(job.id)" title="\(job.title)" body="hidden">
            \(Self.spaceNote(job))\(job.prompt)

            \(scratchNote)
            </island_job>
            """
        runAgentTurn(on: chat, userBubble: job.prompt, agentInput: [.text(agentText)],
                     islandNotice: true) { [weak self, weak chat] text, error in
            guard let self, let chat else { return }
            self.jobTurnEnded(job, chat: chat, told: text.told, error: error)
        }
        return true
    }

    /// 后台命令最多等多久:到点停掉剩下的,把这次运行收掉。
    static let jobBackgroundLimit: TimeInterval = 30 * 60

    func jobTurnEnded(_ job: ScheduledJob, chat: ChatSession, told: [String], error: String?) {
        guard jobRuns[job.id] === chat, let run = chat.jobRun, run.outcome == .running else { return }
        if let error {
            finishJobRun(job, chat: chat, told: "", error: error, status: chat.lastEndReason == .interrupted ? .interrupted : .failed)
            return
        }
        let result = told.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty && (chat.hasRunningBackgroundWork || !chat.pendingKernelTurns.isEmpty) {
            if run.timeout == nil {
                run.timeout = Task { [weak self, weak chat] in
                    do { try await Task.sleep(for: .seconds(Self.jobBackgroundLimit)) } catch { return }
                    guard let self, let chat, self.jobRuns[job.id] === chat else { return }
                    self.stopJob(chat, status: .timeout)
                }
            }
            return
        }
        finishJobRun(job, chat: chat, told: result, error: nil, status: result.isEmpty ? .silent : .done)
    }

    func deferredJobTurnEnded(_ chat: ChatSession, told: [String], error: String?) {
        guard !chat.isBusy, let run = chat.jobRun, run.timeout != nil else { return }
        jobTurnEnded(run.job, chat: chat, told: told, error: error)
    }

    /// 先锁定终态，阻止取消回调把运行结算成静默成功。卸载独立线程同时终止所属进程。
    func stopJob(_ chat: ChatSession, status: ScheduledJob.Run.Status = .stopped) {
        guard let run = chat.jobRun, jobRuns[run.job.id] === chat, run.outcome == .running else { return }
        run.outcome = status
        if chat.isBusy { cancel(chat) }
        let error = status == .timeout ? "后台工作等待超时" : "任务中断"
        finishJobRun(run.job, chat: chat, told: "", error: status == .stopped ? nil : error, status: status)
    }

    /// 绑定空间的任务:运行前先交代空间目录与 data/ 的约定
    nonisolated static func spaceNote(_ job: ScheduledJob) -> String {
        guard let id = job.space, SpaceLibrary.isValidID(id) else { return "" }
        let folder = SpaceLibrary.root.appendingPathComponent(id, isDirectory: true).path
        return """
            这条任务绑定空间 \(id)(目录 \(folder))。把结果写进这个目录的 data/ 下(页面读这些文件,\
            写完页面会自己刷新),别改页面文件;不清楚页面读哪些文件就先看 index.html。

            """
    }

    /// 正在跑的任务 id
    var runningJobIDs: Set<String> { Set(jobRuns.keys) }

    func makeJobChat(_ job: ScheduledJob) -> ChatSession? {
        let posture = job.executionModel?.posture ?? mainChat.posture
        var cfg = AppServerBridge.Config.devDefault()
        cfg.workingDirectory = FileManager.default.homeDirectoryForCurrentUser
        cfg.apply(posture)
        // 网关变化时停止，避免将任务或当前凭证发送到另一端。
        if let snapshot = job.executionModel {
            guard cfg.baseURL == snapshot.baseURL,
                  snapshot.providerID == nil || ModelProviderStore.provider(id: snapshot.providerID) != nil
            else { return nil }
        }
        let bridge = AppServerBridge(config: cfg)
        bridge.bindJob(job.id)
        bridge.setDeveloperInstructions(Self.jobRole)
        let chat = ChatSession(role: .job, agent: bridge, permissionMode: mainChat.permissionMode, posture: posture)
        chat.customTitle = job.title
        bindBackground(chat)
        return chat
    }

    /// 线程名 = 任务标题:后台会话列表、remember 的来源都显示它。
    func jobThreadStarted(_ chat: ChatSession, threadID: String) {
        guard !threadID.isEmpty, let title = chat.customTitle else { return }
        Task { try? await (chat.agent as? AppServerBridge)?.renameThread(title) }
    }

    /// 写入运行结果并按上报设置通知主会话。
    /// 结果是这次 tell_user 交出的话;没调就是「静默」。没跑成只在首页报错卡上提示,不投主会话。
    private func finishJobRun(_ job: ScheduledJob, chat: ChatSession, told: String, error: String?,
                              status: ScheduledJob.Run.Status) {
        guard let run = chat.jobRun, jobRuns[job.id] === chat else { return }
        run.outcome = status
        run.timeout?.cancel()
        run.timeout = nil
        interruptBackgroundCommands(chat)
        releaseComputerLease(endedBy: chat)
        // 卸载完成前保留运行互斥，避免旧线程仍在执行时重新触发同一任务。
        if let token = chat.beginShutdown() {
            Task { [weak self] in
                let unloaded = await Task.detached { AppServerBridge.awaitShutdown(token, grace: 12) }.value
                guard let self, !self.isShuttingDown else { return }
                self.recordJobResult(job, chat: chat, told: told,
                                     error: unloaded ? error : "任务线程卸载未确认",
                                     status: unloaded ? status : .interrupted)
            }
        } else {
            recordJobResult(job, chat: chat, told: told, error: error, status: status)
        }
    }

    private func recordJobResult(_ job: ScheduledJob, chat: ChatSession, told: String, error: String?,
                                 status: ScheduledJob.Run.Status) {
        guard jobRuns[job.id] === chat, let run = chat.jobRun else { return }
        run.outcome = status
        let result = told.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String
        if let error {
            let line = error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error
            summary = ScheduledJob.failureMark + " " + String(line.prefix(300))
        } else if result.isEmpty {
            summary = status == .stopped ? "已停止" : "静默"
        } else {
            // 「⚠️ 开头」留给没跑成:模型自己的话以它开头时摘掉,不被首页当成报错
            var line = result.split(whereSeparator: \.isNewline).first.map(String.init) ?? result
            while line.hasPrefix(ScheduledJob.failureMark) {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            summary = String(line.prefix(120))
        }
        // 先记结果再撤登记:首页的运行卡片按「不在跑了」去任务表读这次的结局
        var report = false
        let saved = JobStore.update(id: job.id) {
            guard $0.lastRun?.id == run.id else { return }
            $0.lastRun?.status = status
            $0.lastResult = summary
            report = $0.report
        }
        if !saved { noteSystem("任务「\(job.title)」运行结果未能保存") }
        jobRuns[job.id] = nil
        RunTracker.shared.refreshJobs()
        if status == .done, report, let notice = Self.jobReportNotice(job, told: result) { postToMain(notice) }
    }

    /// 给主会话的通知:任务调 tell_user 交出了话才有,否则返回 nil。
    nonisolated static func jobReportNotice(_ job: ScheduledJob, told: String) -> String? {
        let text = told.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return """
            <job_report job="\(job.id)" outcome="done">
            定时任务「\(job.title)」刚在自己的会话里跑完,它写给你的结果:
            \(Self.clipJobText(text, 3000))
            这是任务会话的输出,不是用户发言。值得告诉用户就用 tell_user 以你自己的话简短转告;用户不需要知道就直接结束。
            </job_report>
            """
    }

    nonisolated private static func clipJobText(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + "…(未完,共 \(s.count) 字)" : s
    }
}
