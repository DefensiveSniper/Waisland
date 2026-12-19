import Foundation
import Combine

/// 跟着正在跑的定时任务。首页的运行卡片与右侧详情都读这里。
///
/// - 定时任务:每次运行在自己的会话里跑(`SessionCenter.jobRuns`),每秒从那个会话正在写的回复里抄步骤
///   (按 id 累积,插话换气泡也不丢);几条任务可以同时跑。跑完按任务表里的结果定结局,落盘留底(`RunStore`)。
@MainActor
final class RunTracker: ObservableObject {
    static let shared = RunTracker(store: RunStore.live)

    /// 正在跑的运行,按 key
    @Published private(set) var live: [String: LiveRun] = [:]
    /// 留过底的定时任务运行与结局:时间线据此点开运行详情、写「停下了」
    @Published private(set) var outcomes: [String: LiveRun.Outcome] = [:]
    /// 已点击「重试」、正在交接或启动中的运行 key，点击当帧即收起按钮
    @Published private(set) var pendingRetries: Set<String> = []

    /// 「去主会话」:由主窗口接上
    var openMain: () -> Void = {}

    private let store: RunStore
    private weak var center: SessionCenter?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// 正在跟的定时任务运行,按任务 id
    private var jobs: [String: TrackedJob] = [:]
    /// 从盘上读过的已结束运行
    private var finished: [String: LiveRun] = [:]
    /// 盘上没找到的:10 秒内不再去读(视图每秒都会问)
    private var misses: [String: Date] = [:]

    private struct TrackedJob {
        var jobID: String
        /// 这次运行的会话:跑完收了进程也留着引用,收尾时还要从它抄最后的步骤
        let chat: ChatSession
        var run: LiveRun
        var seen: [String: Date] = [:]
        var order: [String] = []
        var steps: [String: RunStep] = [:]
        var signature = 0
        var lastText = ""
        var textGrewAt: Date?
        var lastReply = ""
        /// 这次运行写过的回复(插话会换一条):收尾时再从它们抄一遍最后的样子
        var replyIDs: [UUID] = []
    }

    init(store: RunStore) {
        self.store = store
    }

    /// 主窗口建好时接上会话中心;重复调用只换引用
    func attach(center: SessionCenter, openMain: @escaping () -> Void) {
        self.center = center
        self.openMain = openMain
        guard timer == nil else { return }
        let store = self.store
        Task {
            let outcomes = await Task.detached(priority: .utility) { store.outcomes() }.value
            self.outcomes.merge(outcomes) { current, _ in current }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        observers.append(NotificationCenter.default.addObserver(forName: JobStore.didChange, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackJob() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: JobRetryLog.didChange, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        })
    }

    /// 供任务启停时同步刷新运行状态，避免卡片与详情页等待下一秒整点。
    func refreshJobs() {
        trackJob()
    }

    /// 一次运行:在跑的取实时的,跑完的取留底
    func run(_ key: String) -> LiveRun? {
        if let run = live[key] ?? finished[key] { return run }
        if let missed = misses[key], Date().timeIntervalSince(missed) < 10 { return nil }
        var loaded: LiveRun?
        if key.hasPrefix("job:") {
            loaded = store.load(key)
        }
        if let loaded, loaded.outcome != .running { finished[key] = loaded }
        if loaded == nil { misses[key] = Date() }
        return loaded
    }

    /// 停下正在跑的那次定时任务;后台进程不给停(杀掉会留下改了一半的文件和没放的锁)
    func stop(_ key: String) {
        guard let center, let id = jobs.first(where: { $0.value.run.key == key })?.key,
              let tracked = jobs[id] else { return }
        center.stopJob(tracked.chat)
    }

    /// 没跑成的那次是这个任务最近一次运行、它此刻也没在跑:能重试
    func canRetry(_ key: String) -> Bool {
        guard !pendingRetries.contains(key), let center, let (jobID, startedAt) = Self.jobParts(key),
              !HomeExitEffects.shared.vanishing.contains(JobRetry.entryID(jobID: jobID, failedAt: startedAt)),
              let job = JobStore.load().first(where: { $0.id == jobID }), let ran = job.lastRunAt,
              LiveRun.jobKey(jobID: jobID, startedAt: ran, runID: job.lastRun?.id) == key else { return false }
        return center.jobRuns[jobID] == nil
    }

    /// 重试:时间线上的报错卡在就交给它(原位留灰色记录);首页不在眼前时直接重跑
    func retry(_ key: String) {
        guard canRetry(key), let (jobID, startedAt) = Self.jobParts(key) else { return }
        pendingRetries.insert(key)
        let cardKey = JobRetry.entryID(jobID: jobID, failedAt: startedAt)
        HomeExitEffects.shared.retryRequests.send(cardKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            // 报错卡接了就在飞(交接期间一直登记着),不再另跑一次
            guard let self, let center else {
                self?.pendingRetries.remove(key)
                return
            }
            if HomeExitEffects.shared.vanishing.contains(cardKey) {
                DispatchQueue.main.asyncAfter(deadline: .now() + HomeExitEffects.absorbHold + 0.05) { [weak self] in
                    self?.pendingRetries.remove(key)
                }
                return
            }
            defer { self.pendingRetries.remove(key) }
            guard let scheduled = JobStore.load().first(where: { $0.id == jobID }),
                  let ran = scheduled.lastRunAt,
                  LiveRun.jobKey(jobID: jobID, startedAt: ran, runID: scheduled.lastRun?.id) == key,
                  center.jobRuns[jobID] == nil else { return }
            JobRetryLog.add(JobRetry(jobID: jobID, title: scheduled.title, failedAt: startedAt))
            center.runJob(scheduled)
        }
    }

    /// 运行定位键中保留时间和独立运行标识。
    static func jobParts(_ key: String) -> (String, Date)? {
        guard key.hasPrefix("job:"), let at = key.lastIndex(of: "@"),
              let stamp = key[key.index(after: at)...].split(separator: "#").first,
              let seconds = Double(stamp) else { return nil }
        return (String(key[key.index(key.startIndex, offsetBy: 4)..<at]), Date(timeIntervalSince1970: seconds))
    }

    /// 离屏图与单测:直接摆上几次运行
    func preview(_ runs: [LiveRun]) {
        for run in runs {
            if run.outcome == .running { live[run.key] = run } else { finished[run.key] = run; outcomes[run.key] = run.outcome }
        }
    }

    // MARK: - 每秒

    private func tick() {
        trackJob()
    }

    private func trackJob() {
        guard let center else { return }
        let running = center.jobRuns
        // 跑完了,或同一任务又开了一次(换了会话):前一次收尾
        for (id, tracked) in jobs where running[id] !== tracked.chat {
            finish(tracked)
            jobs[id] = nil
        }
        for (id, chat) in running where jobs[id] == nil {
            guard let scheduled = JobStore.load().first(where: { $0.id == id }) else { continue }
            let startedAt = scheduled.lastRunAt ?? Date()
            var run = LiveRun(key: LiveRun.jobKey(jobID: id, startedAt: startedAt, runID: chat.jobRun?.id), kind: .job,
                              title: scheduled.title, model: chat.posture.model, startedAt: startedAt,
                              outcome: .running, lastProgressAt: Date())
            run.prompt = scheduled.prompt
            run.activity = .starting
            jobs[id] = TrackedJob(jobID: id, chat: chat, run: run)
        }
        for (id, var tracked) in jobs {
            sample(tracked.chat, into: &tracked, now: Date())
            jobs[id] = tracked
            if live[tracked.run.key] != tracked.run { live[tracked.run.key] = tracked.run }
        }
    }

    /// 从这次运行的会话正在写的那条回复里抄这一刻的样子
    private func sample(_ chat: ChatSession, into tracked: inout TrackedJob, now: Date) {
        let reply = chat.transcript.streamingReplyID.flatMap { id in chat.messages.first { $0.id == id } }
        if let reply, !tracked.replyIDs.contains(reply.id) { tracked.replyIDs.append(reply.id) }
        let text = reply.map { Self.absorb($0, into: &tracked, now: now) } ?? ""
        let quiet = Self.isBlank(text)
        if text != tracked.lastText {
            if text.count > tracked.lastText.count, !quiet { tracked.textGrewAt = now }
            tracked.lastText = text
        }

        if chat.pendingApproval != nil || chat.pendingUserInput != nil {
            tracked.run.activity = .waiting
        } else if let running = tracked.run.steps.last(where: { $0.state == .running && !$0.thinking }) {
            tracked.run.activity = .tool(running.summary)
        } else if let grew = tracked.textGrewAt, now.timeIntervalSince(grew) < 3 {
            tracked.run.activity = .replying(LiveRun.tail(text))
        } else if tracked.run.steps.isEmpty, text.isEmpty {
            tracked.run.activity = .starting
        } else {
            tracked.run.activity = .thinking
        }

        var hasher = Hasher()
        for step in tracked.run.steps { hasher.combine(step.id); hasher.combine(step.state) }
        hasher.combine(text.count)
        let signature = hasher.finalize()
        if signature != tracked.signature {
            tracked.signature = signature
            tracked.run.lastProgressAt = now
        }
    }

    /// 把一条回复的步骤按 id 并进来,记下它交出的话;返回这条回复此刻的正文
    @discardableResult
    private static func absorb(_ reply: ChatMessage, into tracked: inout TrackedJob, now: Date) -> String {
        for step in reply.steps {
            if tracked.seen[step.id] == nil {
                tracked.seen[step.id] = now
                tracked.order.append(step.id)
            }
            tracked.steps[step.id] = RunStep(step, at: tracked.seen[step.id])
        }
        tracked.run.steps = tracked.order.compactMap { tracked.steps[$0] }
        let text = reply.text
        if !isBlank(text) { tracked.lastReply = text }
        return text
    }

    /// 任务会话的回复里只有 tell_user 交出的话(正文不上屏):空着就是还没开口
    static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 跑完:按任务表里这次的结果定结局,留底
    private func finish(_ tracked: TrackedJob) {
        var tracked = tracked
        // 最后一秒的步骤与正文:从这次写过的回复再抄一遍(还在会话里的话)
        for id in tracked.replyIDs {
            if let reply = tracked.chat.messages.first(where: { $0.id == id }) {
                Self.absorb(reply, into: &tracked, now: Date())
            }
        }
        var run = tracked.run
        let scheduled = JobStore.load().first { $0.id == tracked.jobID }
        run.finishedAt = Date()
        run.activity = nil
        if tracked.chat.jobRun?.outcome == .stopped {
            run.stoppedByUser = true
            run.outcome = .stopped
        } else if let failure = scheduled?.failure {
            run.outcome = .failed
            run.error = failure
        } else if let status = tracked.chat.jobRun?.outcome, [.failed, .interrupted, .timeout].contains(status) {
            let failure = "任务未完成"
            run.outcome = .failed
            run.error = failure
        } else {
            run.outcome = .done
            if !Self.isBlank(tracked.lastReply) {
                run.reply = tracked.lastReply
            } else if let result = scheduled?.lastResult, result != "静默", !result.isEmpty {
                run.reply = result   // 回复已经不在会话里:用任务表记下的头一行
            }
        }
        live[run.key] = nil
        finished[run.key] = run
        outcomes[run.key] = run.outcome
        store.save(run)
    }
}
