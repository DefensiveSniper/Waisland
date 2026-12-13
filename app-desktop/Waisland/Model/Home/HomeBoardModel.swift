import Foundation
import SwiftUI

/// 首页要从盘上或子进程读的那部分数据:定时任务、自进化状态、今天的日程提醒、今天发生过的事。
/// 会话、工单与外部会话是内存里的实时对象,知识库待收录在全局的 `WikiHeldQueue`,都不经这里。
@MainActor
final class HomeBoardModel: ObservableObject {
    struct Sources {
        var jobs: @MainActor () -> [ScheduledJob]
        var proactivity: @MainActor () -> Proactivity
        var evolve: @MainActor () -> EvolveRun?
        var evolveAutomation: @MainActor () -> Bool
        var agenda: @MainActor () async -> AgendaSnapshot
        var digest: @MainActor () async -> HomeDigest = { HomeDigest() }
        var lastVisit: @MainActor () -> Date? = { nil }
        var markVisit: @MainActor (Date) -> Void = { _ in }
        var retries: @MainActor () -> [JobRetry] = { [] }
        var recordRetry: @MainActor (JobRetry) -> Void = { _ in }

        static let live = Sources(
            jobs: { JobStore.load() },
            proactivity: { Proactivity.current },
            evolve: { HomeBoardModel.loadEvolveRun(root: EvolveStore.root) },
            evolveAutomation: {
                let defaults = UserDefaults.standard
                return defaults.bool(forKey: SettingsKeys.evolveEnabled)
                    && defaults.bool(forKey: SettingsKeys.evolveAutomationEnabled)
            },
            agenda: { await EventKitService.shared.todayAgenda() },
            digest: { await HomeDigest.load() },
            lastVisit: { UserDefaults.standard.object(forKey: SettingsKeys.homeLastVisit) as? Date },
            markVisit: { UserDefaults.standard.set($0, forKey: SettingsKeys.homeLastVisit) },
            retries: { JobRetryLog.load() },
            recordRetry: { JobRetryLog.add($0) })
    }

    @Published private(set) var jobs: [ScheduledJob] = []
    /// 首页上点过重试的没跑成,时间线原位留灰色记录
    @Published private(set) var retries: [JobRetry] = []
    @Published private(set) var proactivity: Proactivity = .low
    @Published private(set) var evolve: EvolveRun?
    @Published private(set) var evolveAutomation = false
    @Published private(set) var agenda = AgendaSnapshot()
    @Published private(set) var digest = HomeDigest()
    /// 日程、回顾、投稿这一轮慢读第一次回来了没有;之前时间线用骨架占位
    @Published private(set) var slowLoaded = false
    /// 这次进首页之前,上一次离开首页的时刻
    @Published private(set) var lastVisit: Date?

    private var sources: Sources?
    private weak var held: WikiHeldQueue?
    private var timer: Timer?
    private var ticks = 0
    private var slowLoad: Task<Void, Never>?
    private var jobsObserver: NSObjectProtocol?
    private var evolveObserver: NSObjectProtocol?
    private var wikiObserver: NSObjectProtocol?
    private var retriesObserver: NSObjectProtocol?
    /// 慢的那一轮还在读时又要重读(新投稿事件):读完再来一轮,这次不丢
    private var slowAgain = false

    /// 页面出现时调;重复调用只换数据源并重读。知识库待收录跟着慢的那一轮一起重读。
    func start(_ sources: Sources, held: WikiHeldQueue? = nil) {
        self.sources = sources
        self.held = held
        lastVisit = sources.lastVisit()
        retries = sources.retries()
        reloadFast()
        reloadSlow()
        timer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // 任务开跑、跑完马上重读,时间线不等下一轮轮询;行的变化(正在跑换成结果、又没跑成换成报错卡)带着补位的弹性
        if jobsObserver == nil {
            jobsObserver = NotificationCenter.default.addObserver(forName: JobStore.didChange, object: nil,
                                                                  queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { withAnimation(HomeExitEffects.settle) { self?.reloadJobs() } }
            }
        }
        // 知识库有了新投稿事件:时间线上的投稿卡马上跟上(收下、处理中、收进、没纳入)
        if wikiObserver == nil {
            wikiObserver = NotificationCenter.default.addObserver(forName: WikiEventFeed.didReceive, object: nil,
                                                                  queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadSlow() }
            }
        }
        // 自进化进程要等记忆固结做完才退出:一退出就重读,那一行马上从「正在整理」换成结果
        if evolveObserver == nil {
            evolveObserver = NotificationCenter.default.addObserver(forName: .evolvePipelineDidFinish, object: nil,
                                                                    queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadFast() }
            }
        }
        // 在详情页或后台触发重跑记下灰色记录时，首页马上同步 retries
        if retriesObserver == nil {
            retriesObserver = NotificationCenter.default.addObserver(forName: JobRetryLog.didChange, object: nil,
                                                                     queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let sources = self.sources else { return }
                    let next = sources.retries()
                    if next != self.retries {
                        withAnimation(HomeExitEffects.settle) { self.retries = next }
                    }
                }
            }
        }
    }

    /// 主窗口关掉时首页并不消失:此刻就算一次离开,再打开时分界线从这里起
    func windowClosed() {
        let now = Date()
        sources?.markVisit(now)
        lastVisit = now
    }

    func stop() {
        sources?.markVisit(Date())
        timer?.invalidate()
        timer = nil
        slowLoad?.cancel()
        slowLoad = nil
        if let jobsObserver { NotificationCenter.default.removeObserver(jobsObserver) }
        jobsObserver = nil
        if let evolveObserver { NotificationCenter.default.removeObserver(evolveObserver) }
        evolveObserver = nil
        if let wikiObserver { NotificationCenter.default.removeObserver(wikiObserver) }
        wikiObserver = nil
        if let retriesObserver { NotificationCenter.default.removeObserver(retriesObserver) }
        retriesObserver = nil
    }

    private func tick() {
        ticks += 1
        reloadFast()
        // 知识库要起 python,日历要走 EventKit:两分钟一轮足够
        if ticks % 4 == 0 { reloadSlow() }
    }

    /// 记下一次重试:时间线在那次没跑成的位置留一行灰色记录
    func recordRetry(_ retry: JobRetry) {
        guard let sources else { return }
        sources.recordRetry(retry)
        retries = sources.retries()
    }

    func reloadJobs() {
        guard let sources else { return }
        let jobs = sources.jobs()
        if jobs != self.jobs { self.jobs = jobs }
    }

    private func reloadFast() {
        guard let sources else { return }
        reloadJobs()
        let level = sources.proactivity()
        if level != proactivity { proactivity = level }
        let evolve = sources.evolve()
        if evolve != self.evolve { self.evolve = evolve }
        let automation = sources.evolveAutomation()
        if automation != evolveAutomation { evolveAutomation = automation }
    }

    /// 盘上的回顾、画像刚被改过(比如重写了回顾):不等下一轮,马上重读
    func refreshDigest() { reloadSlow() }

    /// 立即重读回顾与投稿摘要（不等待日历与其它慢读取），用于重写回顾完成后无缝切换状态。
    func refreshDigestNow() async {
        guard let sources else { return }
        let d = await sources.digest()
        if d != self.digest { withAnimation(HomeExitEffects.settle) { self.digest = d } }
    }

    private func reloadSlow() {
        held?.refresh()
        guard let sources else { return }
        guard slowLoad == nil else { slowAgain = true; return }
        slowLoad = Task { [weak self] in
            let a = await sources.agenda()
            let d = await sources.digest()
            guard let self, !Task.isCancelled else { return }
            if a != self.agenda { self.agenda = a }
            if d != self.digest { withAnimation(HomeExitEffects.settle) { self.digest = d } }
            if !self.slowLoaded { self.slowLoaded = true }
            self.slowLoad = nil
            if self.slowAgain {
                self.slowAgain = false
                self.reloadSlow()
            }
        }
    }

    /// `status.json` 的 `last_run`(UTC ISO 8601)与本轮蒸馏出的技能数。
    nonisolated static func loadEvolveRun(root: URL) -> EvolveRun? {
        let url = root.appendingPathComponent("status.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stamp = object["last_run"] as? String,
              let at = ISO8601DateFormatter().date(from: stamp) else { return nil }
        let run = object["this_run"] as? [String: Any]
        return EvolveRun(at: at, distilled: (run?["distilled"] as? Int) ?? 0)
    }
}

/// 首页的数据源;离屏截图注入合成数据,线上用默认值。
private struct HomeBoardSourcesKey: EnvironmentKey {
    static var defaultValue: HomeBoardModel.Sources { .live }
}

extension EnvironmentValues {
    var homeBoardSources: HomeBoardModel.Sources {
        get { self[HomeBoardSourcesKey.self] }
        set { self[HomeBoardSourcesKey.self] = newValue }
    }
}
