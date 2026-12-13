import Foundation

enum JobTrigger {
    case manual
    case scheduled
}

/// 定时任务的执行面:每次运行开一个全新的短命会话(角色 `.job`,自己的 wai-app-server 子进程与线程),
/// 跑完即收进程。两次运行之间只靠任务的 scratch 传状态。
/// 调了 tell_user、且这条任务开着上报,才给主会话投 `<job_report>` 由它转告用户;
/// 没跑成只在首页报错卡上提示;静默与被停下的运行不打扰主会话。
@MainActor
extension SessionCenter {

    static let jobRole = """
        你在执行一条定时任务。这一轮由岛按计划触发,不是用户在跟你说话,用户也看不到这一轮的过程。
        - 按任务说明把事做完,能自己解决的常规问题自己解决。
        - 这一轮的正文没人看。有值得告诉用户的结果,用 tell_user 写清结果和用户可能要做的下一步,\
        它会交给主会话转告(这条任务关了上报时只记在首页);没有就不调用,直接结束。\
        任务说明里要你回复、告诉用户或「一句话说清」的内容,一律写进 tell_user。
        - 需要用户拍板的事(花钱、删东西、对外发消息、二选一)用 request_user_input 问,一次问一个具体问题。
        - 要给下次运行留笔记,用 jobs_update 改这条任务的 scratch。
        """

    /// 跑一条任务。同一条任务正在跑时不另起一份,返回 false。
    /// 手动跑只记 `lastRunAt`,不影响计划基线 `lastScheduledRunAt` 或单次任务完成状态;
    /// 计划触发额外记 `lastScheduledRunAt`,若为单次任务则记 `completedAt` 并自动停用。
    @discardableResult
    func runJob(_ job: ScheduledJob, trigger: JobTrigger = .manual) -> Bool {
        guard jobRuns[job.id] == nil else { return false }
        let now = Date()
        // 结果随开跑一起清掉:运行期间「上次运行」与「结果」不会是两次不同运行的拼接。
        let recorded = JobStore.update(id: job.id) { $0.markStarted(trigger, now: now) }
        // 计划触发记不下来就不跑:没记上的话下一分钟还会再触发一次
        guard recorded || trigger == .manual else { return false }
        let chat = makeJobChat(job)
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

    /// 任务的一轮结束。还有后台命令就先不收:报告叫醒的那一轮结束后再看(见 `adoptKernelTurn`)。
    func jobTurnEnded(_ job: ScheduledJob, chat: ChatSession, told: [String], error: String?) {
        let earlier = deferredJobRuns[job.id]
        let allTold = (earlier?.told ?? []) + told
        if error == nil, !chat.backgroundCommands.isEmpty {
            let deadline = earlier?.deadline ?? Date().addingTimeInterval(Self.jobBackgroundLimit)
            deferredJobRuns[job.id] = (job, allTold, deadline)
            if earlier == nil {
                Task { @MainActor [weak self, weak chat] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.jobBackgroundLimit * 1_000_000_000))
                    guard let self, let chat, let pending = self.deferredJobRuns[job.id] else { return }
                    self.deferredJobRuns[job.id] = nil
                    for id in chat.backgroundCommands { self.stopBackgroundCommand(chat, stepID: id) }
                    self.finishJobRun(pending.job, chat: chat, told: pending.told.joined(separator: "\n\n"),
                                      error: "后台命令 30 分钟还没跑完，已停掉")
                }
            }
            return
        }
        deferredJobRuns[job.id] = nil
        finishJobRun(job, chat: chat, told: allTold.joined(separator: "\n\n"), error: error)
    }

    /// 推迟中的任务运行:内核报告叫醒的那一轮结束了。
    func deferredJobTurnEnded(_ chat: ChatSession, told: [String], error: String?) {
        guard let jobID = jobRuns.first(where: { $0.value === chat })?.key,
              let pending = deferredJobRuns[jobID] else { return }
        jobTurnEnded(pending.job, chat: chat, told: told, error: error)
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

    private func makeJobChat(_ job: ScheduledJob) -> ChatSession {
        let posture = mainChat.posture
        var cfg = AppServerBridge.Config.devDefault()
        cfg.workingDirectory = FileManager.default.homeDirectoryForCurrentUser
        cfg.apply(posture)
        let bridge = AppServerBridge(config: cfg)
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

    /// 一次运行结束(正常、出错或被停下):记结果、按上报开关投主会话,然后收掉这次运行的进程。
    /// 结果是这次 tell_user 交出的话;没调就是「静默」。没跑成只在首页报错卡上提示,不投主会话。
    private func finishJobRun(_ job: ScheduledJob, chat: ChatSession, told: String, error: String?) {
        let result = told.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String
        if let error {
            let line = error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error
            summary = ScheduledJob.failureMark + " " + String(line.prefix(300))
        } else if result.isEmpty {
            summary = "静默"
        } else {
            // 「⚠️ 开头」留给没跑成:模型自己的话以它开头时摘掉,不被首页当成报错
            var line = result.split(whereSeparator: \.isNewline).first.map(String.init) ?? result
            while line.hasPrefix(ScheduledJob.failureMark) {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            summary = String(line.prefix(120))
        }
        // 先记结果再撤登记:首页的运行卡片按「不在跑了」去任务表读这次的结局
        JobStore.update(id: job.id) { $0.lastResult = summary }
        if jobRuns[job.id] === chat { jobRuns[job.id] = nil }
        RunTracker.shared.refreshJobs()
        let report = JobStore.load().first { $0.id == job.id }?.report ?? job.report
        if error == nil, report, let notice = Self.jobReportNotice(job, told: result) { postToMain(notice) }
        // 收进程放到这一轮的收尾代码走完之后
        Task { @MainActor [weak self, weak chat] in
            guard let self, let chat else { return }
            self.releaseComputerLease(endedBy: chat)
            chat.shutdown()
        }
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
