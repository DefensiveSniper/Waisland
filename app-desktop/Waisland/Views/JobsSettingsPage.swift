import Combine
import SwiftUI

// MARK: - 设置 ▸ 任务

/// 任务页:主动性与静默时段、定时任务(一行一条,原地展开编辑)、内置后台处理、后台会话。
/// 定时任务与内核 tools(jobs_*)同源(`~/.wai/jobs/jobs.json`)。
struct JobsSettingsPage: View {
    /// 离屏快照用:打开时第一条任务直接展开编辑区
    static var previewEditFirst = false

    let vm: SurfaceState
    @AppStorage(SettingsKeys.proactivity) private var proactivity = "low"
    @AppStorage(SettingsKeys.quietHoursEnabled) private var quietEnabled = false
    @AppStorage(SettingsKeys.quietHoursStart) private var quietStart = "23:00"
    @AppStorage(SettingsKeys.quietHoursEnd) private var quietEnd = "08:00"
    @State private var jobs: [ScheduledJob] = []
    @State private var runningJobIDs: Set<String> = []
    @State private var reloadGeneration = 0
    @State private var loadError: String?
    @State private var loadWarning: String?
    /// 正在原地编辑的任务;新建的那条不在列表里,放在 `draft`
    @State private var editingID: String?
    @State private var draft: ScheduledJob?
    @State private var draftSnapshot: ScheduledJob?
    /// 时刻已过的单次任务被重新打开:编辑区带着下一个同样的时刻展开,保存才算启用
    @State private var rearmingID: String?
    @State private var wikiStatus: WikiBridge.Status?
    @State private var detail: SessionSummary?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                JobsSettingsCard {
                    EmptyView()
                } content: {
                    SettingRow {
                        SlidingSegments(items: [("off", "关"), ("low", "低"), ("high", "高")], selection: $proactivity)
                    } label: {
                        Text("主动性")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    Rectangle()
                        .fill(SettingsInk.hairline)
                        .frame(height: 1)
                        .padding(.leading, 12)

                    SettingRow {
                        HStack(spacing: 6) {
                            ClockField(text: $quietStart)
                            Text("到").foregroundStyle(.secondary)
                            ClockField(text: $quietEnd)
                        }
                        .opacity(quietEnabled ? 1 : 0.35)
                        .disabled(!quietEnabled)
                        .animation(.easeOut(duration: 0.2), value: quietEnabled)
                        Toggle("", isOn: $quietEnabled).labelsHidden().toggleStyle(WaiSwitchStyle())
                    } label: {
                        Text("静默时段")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }

                JobsSettingsCard {
                    HStack {
                        Text("定时任务 \(jobs.count)")
                        Spacer()
                        Button {
                            var fresh = ScheduledJob(id: JobStore.slug(from: "job"), title: "",
                                                     schedule: .interval(everyMinutes: 60), prompt: "")
                            fresh.createdModel = JobModel.capture(vm.selectedChat)
                            editingID = nil
                            draftSnapshot = fresh
                            draft = fresh
                        } label: {
                            Label("新建", systemImage: "plus").labelStyle(.titleAndIcon).fontWeight(.regular)
                        }
                        .buttonStyle(FieldButtonStyle())
                        .disabled(draft != nil || loadError != nil)
                    }
                } content: {
                    if let loadError {
                        Label("jobs.json 读取异常，已暂停写入以防丢失：\(loadError)",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    } else if let loadWarning {
                        Label(loadWarning, systemImage: "info.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }

                    AccordionReveal(isExpanded: draft != nil) {
                        if let snap = draftSnapshot {
                            JobEditor(job: snap, mainChat: vm.center.mainChat, builtin: false, isNew: true) { edit in
                                // 没写进去就留着编辑区,刚填的不丢
                                let written = edit.map { create($0.saved) } ?? true
                                if written { self.draft = nil }
                                reload()
                            } onDelete: {}
                            .id(snap.id)
                            .padding(10)
                        }
                    }

                    if jobs.isEmpty, draft == nil, loadError == nil {
                        Text("还没有定时任务。对主会话说「每周一三五早上 9 点看一下 X」或「12 月 5 号下午 2 点半提醒我」就会建一条。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }

                    ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                        if index > 0 || draft != nil {
                            Rectangle()
                                .fill(SettingsInk.hairline)
                                .frame(height: 1)
                                .padding(.leading, 12)
                        }
                        JobRow(job: job, mainChat: vm.center.mainChat,
                               muted: job.id == ScheduledJob.proactiveCheckID && proactivity != "high",
                               running: runningJobIDs.contains(job.id),
                               editing: editingID == job.id,
                               rearming: rearmingID == job.id,
                               onToggle: { toggle(job) },
                               onRun: { vm.center.runJob(job, trigger: .manual); reload() },
                               onEdit: {
                                   rearmingID = nil
                                   editingID = editingID == job.id ? nil : job.id
                               },
                               onSave: { edit in
                                   if save(edit) {
                                       editingID = nil
                                       rearmingID = nil
                                   }
                                   reload()
                               },
                               onDelete: { delete(job) })
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .id(job.id)
                    }
                }

                if let wikiStatus, wikiStatus.enabled {
                    JobsSettingsCard {
                        Text("内置后台处理")
                    } content: {
                        WikiJobRow(status: wikiStatus) { WikiTickScheduler.shared.kick(after: 0) }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                }

                BackgroundSessionsSection(onOpen: { detail = $0 })
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .onAppear {
            runningJobIDs = vm.center.runningJobIDs
            if Self.previewEditFirst {
                reloadSync()
                editingID = jobs.first(where: { $0.id != ScheduledJob.proactiveCheckID })?.id
            } else {
                reload()
            }
        }
        .onReceive(vm.center.$jobRuns.map { Set($0.keys) }.removeDuplicates()) { runningJobIDs = $0 }
        .task { wikiStatus = await WikiBridge.status() }
        // 开跑、跑完都会写任务文件:行上的「正在跑」跟着撤
        .onReceive(NotificationCenter.default.publisher(for: JobStore.didChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .evolvePipelineDidFinish)) { _ in
            Task { wikiStatus = await WikiBridge.status() }
        }
        .sheet(item: $detail) { BackgroundSessionSheet(session: $0) }
    }

    /// 新任务的基线从保存这一刻起算:点「新建」之后才过去的时刻不补跑。
    private func create(_ job: ScheduledJob) -> Bool {
        var job = job
        job.createdModel = JobModel.capture(vm.selectedChat)
        job.scheduleUpdatedAt = Date()
        return JobStore.upsert(job)
    }

    /// 只把用户在编辑区动过的字段写到最新记录上:编辑期间模型写的笔记、改的规则,没动过的都留着。
    /// 任务文件写不进去返回 false;记录已被删掉就不写回。
    private func save(_ edit: JobEdit) -> Bool {
        let (opened, saved) = (edit.opened, edit.saved)
        let written = JobStore.update(id: saved.id) {
            if saved.title != opened.title { $0.title = saved.title }
            if saved.prompt != opened.prompt { $0.prompt = saved.prompt }
            if saved.scratch != opened.scratch { $0.scratch = saved.scratch }
            if saved.selectedModel != opened.selectedModel { $0.selectedModel = saved.selectedModel }
            if saved.report != opened.report { $0.report = saved.report }
            let schedule = saved.schedule != opened.schedule ? saved.schedule : $0.schedule
            let constraints = saved.constraints != opened.constraints ? saved.constraints : $0.constraints
            $0.reschedule(schedule, constraints: constraints)
        }
        return written || !JobStore.load().contains { $0.id == saved.id } && JobStore.lastLoadError == nil
    }

    private func reloadSync() {
        jobs = JobStore.load()
        loadError = JobStore.lastLoadError
        loadWarning = JobStore.lastLoadWarning
    }

    private func reload() {
        reloadGeneration &+= 1
        let gen = reloadGeneration
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                (JobStore.load(), JobStore.lastLoadError, JobStore.lastLoadWarning)
            }.value
            guard gen == reloadGeneration else { return }
            jobs = result.0
            loadError = result.1
            loadWarning = result.2
        }
    }

    private func toggle(_ job: ScheduledJob) {
        var allowed = true
        JobStore.update(id: job.id) { allowed = $0.setEnabled(!job.enabled) }
        if !allowed {
            rearmingID = job.id
            editingID = job.id
        }
        reload()
    }

    private func delete(_ job: ScheduledJob) {
        guard job.id != ScheduledJob.proactiveCheckID else { return }
        guard vm.center.jobRuns[job.id] == nil, JobStore.remove(id: job.id) else {
            vm.center.noteSystem("请先停止运行中的任务，再删除")
            return
        }
        editingID = nil
        reload()
    }
}

// MARK: - 卡片与向下手风琴展开容器

/// 纯 SwiftUI 分组卡片，替代 `Form(.grouped)`（后者在动态高度编辑区会出现系统分隔线错位和行跳动）。
struct JobsSettingsCard<Header: View, Content: View>: View {
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if Header.self != EmptyView.self {
                header()
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.settingsCard))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5))
        }
    }
}

/// 从顶部边缘向下展开、收起时顺着顶边缩回，严格裁切在行头下方，避免行头跳动或盖过上方行。
private struct AccordionReveal<Content: View>: View {
    let isExpanded: Bool
    var snapImmediate = false
    @ViewBuilder var content: () -> Content

    @State private var mounted = false
    @State private var progress: CGFloat = 0
    @State private var generation = 0

    private static var curve: Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: 0.28)
    }

    var body: some View {
        AccordionRevealLayout(progress: progress) {
            if mounted {
                content()
                    .opacity(Double(min(max(progress * 1.4, 0), 1)))
                    .transition(.identity)
            }
        }
        .clipped()
        .allowsHitTesting(isExpanded)
        .onAppear {
            if isExpanded {
                mounted = true
                progress = 1
            }
        }
        .onChange(of: isExpanded) { _, now in
            generation += 1
            let gen = generation
            if now {
                mounted = true
                if snapImmediate {
                    progress = 1
                } else {
                    DispatchQueue.main.async {
                        guard generation == gen, isExpanded else { return }
                        withAnimation(Self.curve) { progress = 1 }
                    }
                }
            } else {
                if snapImmediate {
                    progress = 0
                    mounted = false
                } else {
                    withAnimation(Self.curve) {
                        progress = 0
                    } completion: {
                        if generation == gen && !isExpanded {
                            mounted = false
                        }
                    }
                }
            }
        }
    }
}

private struct AccordionRevealLayout: SwiftUI.Layout, Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else {
            return CGSize(width: proposal.width ?? 0, height: 0)
        }
        let full = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let clamped = min(max(progress, 0), 1)
        return CGSize(width: proposal.width ?? full.width, height: full.height * clamped)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY),
                      anchor: .topLeading,
                      // 给定高度的话,编辑区里两个多行框会互相抢空间,把底下的按钮挤出裁切线
                      proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

// MARK: - 一条任务

/// 一行:标题、节奏标签、例外/已执行徽标、悬停操作(立刻跑 / 编辑)、开关。
private struct JobRow: View {
    let job: ScheduledJob
    let mainChat: ChatSession
    /// 内置主动检查在非「高」档下不会跑
    let muted: Bool
    let running: Bool
    let editing: Bool
    let rearming: Bool
    let onToggle: () -> Void
    let onRun: () -> Void
    let onEdit: () -> Void
    let onSave: (JobEdit) -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    private var builtin: Bool { job.id == ScheduledJob.proactiveCheckID }
    private var exceptionCount: Int { job.constraints.effectiveCount(for: job.schedule) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if running {
                    StatusPulseDot(color: WaiInk.running, size: 7)
                }
                Text(job.title)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .foregroundStyle(job.enabled || builtin ? Color.primary : Color.secondary)
                JobChip(text: job.scheduleLabel)
                if builtin {
                    JobChip(text: muted ? "主动性「高」才跑" : "内置，随主动性「高」", tint: .orange)
                }
                if let spent = job.spentLabel { JobChip(text: spent) }
                if exceptionCount > 0 {
                    JobChip(text: "例外 \(exceptionCount)", tint: FieldInk.error)
                }
                if !job.report { JobChip(text: "不上报") }
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    Button(action: onRun) {
                        Label(running ? "正在跑" : "立刻跑", systemImage: "play.fill")
                    }
                    .disabled(running)
                    Button(editing ? "收起" : "编辑", action: onEdit)
                }
                .buttonStyle(JobGhostButtonStyle())
                .fixedSize()
                .opacity(hovering || editing ? 1 : 0)
                .allowsHitTesting(hovering || editing)
                .animation(.easeOut(duration: 0.15), value: hovering)
                if !builtin {
                    Toggle("", isOn: Binding(get: { job.enabled }, set: { _ in onToggle() }))
                        .labelsHidden().toggleStyle(WaiSwitchStyle())
                }
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            AccordionReveal(isExpanded: editing, snapImmediate: JobsSettingsPage.previewEditFirst) {
                JobEditor(job: job, mainChat: mainChat, builtin: builtin, isNew: false, rearming: rearming,
                          onDone: { edit in if let edit { onSave(edit) } else { onEdit() } },
                          onDelete: onDelete)
                .id(rearming)
                .padding(.top, 8)
            }
        }
    }
}

/// 节奏、内置、例外这类小标签
private struct JobChip: View {
    let text: String
    var tint: Color?

    var body: some View {
        Text(text)
            .font(.system(size: 10.5))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(tint.map { $0.opacity(0.16) } ?? Color.primary.opacity(0.08)))
            .foregroundStyle(tint.map { AnyShapeStyle($0.opacity(0.95)) } ?? AnyShapeStyle(.secondary))
    }
}

/// 行内的轻按钮:平时只是一行次要色的字,悬停浅底
struct JobGhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GhostFace(configuration: configuration)
    }

    private struct GhostFace: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .labelStyle(.titleAndIcon)
                .font(.system(size: 11.5))
                .imageScale(.small)
                .foregroundStyle(hovering && enabled ? Color.primary : Color.secondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering && enabled ? 0.07 : 0)))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - 编辑区

/// 一次编辑:打开时的样子和要保存的样子,两者不同的字段才算用户动过。
private struct JobEdit {
    let opened: ScheduledJob
    let saved: ScheduledJob
}

/// 原地展开的编辑区:两级节奏选择(每隔 / 定期[每天|每周|每月] / 指定日期 / Cron / 仅手动)、
/// 渐进式例外条件;不能保存的原因写在底下那一行。
private struct JobEditor: View {
    enum PrimaryMode: Hashable { case interval, periodic, once, cron, manual }
    enum PeriodicMode: Hashable { case daily, weekly, monthly }

    @State private var job: ScheduledJob
    @State private var opened: ScheduledJob
    @State private var providers: [ModelProvider] = []
    let mainChat: ChatSession
    let builtin: Bool
    let isNew: Bool
    /// nil = 取消
    let onDone: (JobEdit?) -> Void
    let onDelete: () -> Void

    @State private var primaryMode: PrimaryMode
    @State private var periodicMode: PeriodicMode
    @State private var minutesText: String
    @State private var periodicTimes: [String]
    @State private var weekdays: Set<Int>
    @State private var monthDays: Set<Int>
    @State private var monthLastDay: Bool
    @State private var onceDate: String
    @State private var onceTime: String
    @State private var cronExpr: String

    @State private var constraintsExpanded: Bool
    @State private var excludeDates: [String]
    @State private var excludeWeekdays: Set<Int>
    @State private var activeHoursEnabled: Bool
    @State private var activeStart: String
    @State private var activeEnd: String
    @State private var startDate: String?
    @State private var endDate: String?
    @State private var ignoreQuietHours: Bool

    /// 弹月历与下拉菜单的按钮位置
    @State private var monthAnchor = PillAnchorBox()
    @State private var excludeAnchor = PillAnchorBox()
    @State private var templateAnchor = PillAnchorBox()
    @State private var templateHover = false

    private static let cronTemplates: [(label: String, expr: String)] = [
        ("工作日 9 到 18 点每 2 小时", "0 9-18/2 * * 1-5"),
        ("每天 08:30 和 20:30", "30 8,20 * * *"),
        ("每季度首日 09:00", "0 9 1 1,4,7,10 *"),
        ("每月最后一天 18:00", "0 18 L * *"),
        ("工作日白天每 15 分钟", "*/15 9-17 * * 1-5"),
    ]

    init(job: ScheduledJob, mainChat: ChatSession, builtin: Bool, isNew: Bool, rearming: Bool = false,
         onDone: @escaping (JobEdit?) -> Void, onDelete: @escaping () -> Void) {
        // 过去的排除日期不带进编辑区,也不因为少了它们就算改过规则
        var job = job
        job.constraints = job.constraints.pruned()
        _job = State(initialValue: job)
        _opened = State(initialValue: job)
        self.mainChat = mainChat
        self.builtin = builtin
        self.isNew = isNew
        self.onDone = onDone
        self.onDelete = onDelete

        let pMode: PrimaryMode
        var subMode: PeriodicMode = .daily
        var mins = "60"
        var times = ["09:00"]
        var wDays: Set<Int> = [1, 2, 3, 4, 5]
        var mDays: Set<Int> = [1]
        var mLast = false
        var oDate = JobSchedule.formatYMD(Calendar.jobs.date(byAdding: .day, value: 1, to: Date()) ?? Date())
        var oTime = "14:30"
        var cExpr = "0 9-18/2 * * 1-5"

        switch job.schedule {
        case .interval(let m):
            pMode = .interval; mins = String(max(m, 5))
        case .daily(let t):
            pMode = .periodic; subMode = .daily; times = t.isEmpty ? ["09:00"] : t
        case .weekly(let w, let t):
            pMode = .periodic; subMode = .weekly
            wDays = Set(w.isEmpty ? [1, 2, 3, 4, 5] : w)
            times = t.isEmpty ? ["09:00"] : t
        case .monthly(let d, let t):
            pMode = .periodic; subMode = .monthly
            mDays = Set(d.filter { $0 > 0 })
            mLast = d.contains(-1)
            times = t.isEmpty ? ["09:00"] : t
        case .once(let at):
            pMode = .once
            if let parsed = JobSchedule.parseLocalDateTime(at) {
                oDate = JobSchedule.formatYMD(parsed)
                oTime = String(at.split(separator: "T").last ?? "14:30")
                if rearming {
                    // 下一个同样的时刻:今天还没到就今天,否则明天
                    let minute = JobSchedule.minuteOfDay(parsed)
                    let today = Calendar.jobs.startOfDay(for: Date())
                    let slots = [0, 1].compactMap { Calendar.jobs.date(byAdding: .day, value: $0, to: today) }
                        .compactMap { JobSchedule.moment($0, minute: minute) }
                    oDate = JobSchedule.formatYMD(slots.first { $0 > Date() } ?? parsed)
                }
            }
        case .cron(let expr):
            pMode = .cron; cExpr = expr
        case .manual:
            pMode = .manual
        }

        _primaryMode = State(initialValue: pMode)
        _periodicMode = State(initialValue: subMode)
        _minutesText = State(initialValue: mins)
        _periodicTimes = State(initialValue: times)
        _weekdays = State(initialValue: wDays)
        _monthDays = State(initialValue: mDays)
        _monthLastDay = State(initialValue: mLast)
        _onceDate = State(initialValue: oDate)
        _onceTime = State(initialValue: oTime)
        _cronExpr = State(initialValue: cExpr)

        let c = job.constraints
        _constraintsExpanded = State(initialValue: false)
        _excludeDates = State(initialValue: c.excludeDates)
        _excludeWeekdays = State(initialValue: Set(c.excludeWeekdays))
        _activeHoursEnabled = State(initialValue: c.activeHours != nil)
        _activeStart = State(initialValue: c.activeHours?.start ?? "09:00")
        _activeEnd = State(initialValue: c.activeHours?.end ?? "18:00")
        _startDate = State(initialValue: c.startDate)
        _endDate = State(initialValue: c.endDate)
        _ignoreQuietHours = State(initialValue: c.ignoreQuietHours)
    }

    private var times: [String] { JobSchedule.normalizeTimes(periodicTimes) ?? periodicTimes }

    private var monthDayList: [Int] { JobSchedule.sortMonthDays(Array(monthDays) + (monthLastDay ? [-1] : [])) }

    /// 「只在时段内」对每隔和 Cron 才有意义;别的节奏只有已经写了才露出来,好让人看见、能删。
    private var showsActiveHours: Bool { primaryMode == .interval || primaryMode == .cron || activeHoursEnabled }

    private var builtSchedule: JobSchedule {
        switch primaryMode {
        case .interval:
            return .interval(everyMinutes: Int(minutesText) ?? 0)
        case .periodic:
            switch periodicMode {
            case .daily:
                return .daily(times: times)
            case .weekly:
                return .weekly(weekdays: Array(weekdays).sorted(), times: times)
            case .monthly:
                return .monthly(days: monthDayList, times: times)
            }
        case .once:
            let hm = JobSchedule.parseClock(onceTime).map { JobSchedule.formatClock($0.0, $0.1) } ?? onceTime
            return .once(at: "\(onceDate)T\(hm)")
        case .cron:
            return .cron(expr: cronExpr.trimmingCharacters(in: .whitespacesAndNewlines))
        case .manual:
            return .manual
        }
    }

    private var builtConstraints: JobConstraints {
        // 仅手动时例外区不显示,原来写的留着,换回自动节奏还在
        JobConstraints(
            excludeDates: excludeDates,
            excludeWeekdays: excludeWeekdays.sorted(),
            activeHours: activeHoursEnabled ? JobActiveHours(start: activeStart, end: activeEnd) : nil,
            startDate: startDate,
            endDate: endDate,
            ignoreQuietHours: ignoreQuietHours
        )
    }

    private var scheduleError: String? {
        let schedule = builtSchedule, constraints = builtConstraints
        let changed = isNew || schedule != opened.schedule || constraints != opened.constraints
        if let err = schedule.validationError(requireFutureOnce: isNew || schedule != opened.schedule) { return err }
        if let err = constraints.validationError { return err }
        // 没动规则的老任务(比如跑完的单次)不拦,只改名字也要能保存
        if changed, !JobScheduleEngine.hasFuture(schedule, constraints: constraints),
           !(schedule == opened.schedule && opened.needsNewTime()) {
            return schedule.isOnce ? "这一天在不执行的日子里" : "按这些条件没有能跑的时间"
        }
        return nil
    }

    private var currentModel: JobModel { job.executionModel ?? JobModel.capture(mainChat) }

    private func modelField(_ key: WritableKeyPath<JobModel, String>) -> Binding<String> {
        Binding(get: { currentModel[keyPath: key] }, set: { value in
            var choice = currentModel
            guard choice[keyPath: key] != value else { return }
            choice[keyPath: key] = value
            job.selectedModel = choice
        })
    }

    private var initialModelLabel: String {
        guard let initial = job.createdModel else { return "跟随主会话" }
        let provider = providers.first { $0.id == initial.providerID }?.name ?? ModelProvider.host(of: initial.baseURL)
        return [isNew ? "当前会话" : "创建时", provider, initial.model].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var valid: Bool {
        let titleOK = !job.title.trimmingCharacters(in: .whitespaces).isEmpty
        let promptOK = !job.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return titleOK && promptOK && scheduleError == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            field("名称") {
                BoxField(text: $job.title, prompt: "标题")
            }

            field("执行模型") {
                ModelChoiceButton(followLabel: initialModelLabel, canClear: false, providers: providers,
                                  provider: providers.first { $0.id == job.selectedModel?.providerID },
                                  model: job.selectedModel?.model ?? "", following: job.selectedModel == nil) { id, model in
                    job.selectedModel = providers.first { $0.id == id }.map {
                        currentModel.selecting(model, provider: $0)
                    }
                }
                DropdownPicker(selection: modelField(\.effort),
                               options: [("", EffortCatalog.defaultLabel)] + EffortCatalog.levels.map { ($0, $0) })
                    .fixedSize()
                    .waiTooltip("思考强度")
                DropdownPicker(selection: modelField(\.wireApi),
                               options: WireRouting.all.map { ($0, WireRouting.label($0)) })
                    .fixedSize()
                    .waiTooltip("上游协议")
            }
            .onAppear { providers = ModelProviderStore.load() }
            .onReceive(NotificationCenter.default.publisher(for: .modelProvidersChanged)) { _ in
                providers = ModelProviderStore.load()
            }

            field("节奏", top: primaryMode != .interval && primaryMode != .manual) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        SlidingSegments(items: [
                            (PrimaryMode.interval, "每隔"),
                            (.periodic, "定期"),
                            (.once, "指定日期"),
                            (.cron, "Cron"),
                            (.manual, "仅手动"),
                        ], selection: $primaryMode, segmentPadding: 10)
                        if primaryMode == .interval {
                            NumberField(text: $minutesText).frame(width: CGFloat(max(minutesText.count, 2)) * 8 + 20)
                            Text("分钟").foregroundStyle(.secondary)
                        } else if primaryMode == .manual {
                            Text("不自动触发")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    switch primaryMode {
                    case .periodic:
                        periodicControls
                    case .once:
                        onceControls
                    case .cron:
                        cronControls
                    case .interval, .manual:
                        EmptyView()
                    }
                }
            }

            if primaryMode != .manual {
                field("例外条件", top: true) {
                    constraintsSection
                }
            }

            field("上报") {
                HStack(spacing: 8) {
                    Toggle("", isOn: $job.report).labelsHidden().toggleStyle(WaiSwitchStyle())
                    Text(job.report ? "结果交给主会话转告" : "结果只记在首页")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }

            field("任务说明", top: true) {
                MultilineField(text: $job.prompt, prompt: "例如：每周一三五早上看一眼日历，有冲突再告诉我。",
                               minLines: 4, monospaced: true, showsCount: false)
            }
            field("给下次的笔记", top: true) {
                MultilineField(text: $job.scratch, minLines: 1, maxHeight: 120, monospaced: true, showsCount: false)
            }
            HStack(spacing: 8) {
                if !builtin && !isNew {
                    Button("删除", action: onDelete)
                        .buttonStyle(JobDangerButtonStyle())
                        .padding(.leading, -7)
                }
                if let scheduleError {
                    Text(scheduleError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FieldInk.error)
                        .lineLimit(1)
                }
                Spacer()
                Button("取消") { onDone(nil) }
                    .buttonStyle(FieldButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("保存") { onDone(finished()) }
                    .buttonStyle(FieldButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black.opacity(0.1)))
    }

    // MARK: - 节奏子控件

    @ViewBuilder
    private var periodicControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            FlowTagRow(spacing: 8) {
                SlidingSegments(items: [
                    (PeriodicMode.daily, "每天"),
                    (.weekly, "每周"),
                    (.monthly, "每月"),
                ], selection: $periodicMode, segmentPadding: 10)
                ForEach(periodicTimes.indices, id: \.self) { idx in
                    HStack(spacing: 3) {
                        ClockField(text: $periodicTimes[idx])
                        if periodicTimes.count > 1 {
                            Button { periodicTimes.remove(at: idx) } label: { Image(systemName: "xmark") }
                                .buttonStyle(JobIconButtonStyle())
                                .waiTooltip("移除该时刻")
                        }
                    }
                }
                if periodicTimes.count < 8 {
                    Button("+ 时刻", action: addTime)
                        .buttonStyle(JobPillButtonStyle())
                }
            }

            if periodicMode == .weekly {
                HStack(spacing: 5) {
                    ForEach(1...7, id: \.self) { day in
                        JobDayToggle(title: JobSchedule.shortWeekdayName(day), on: weekdays.contains(day)) {
                            if weekdays.remove(day) == nil { weekdays.insert(day) }
                        }
                    }
                    Button("工作日") { weekdays = [1, 2, 3, 4, 5] }
                        .buttonStyle(JobPillButtonStyle())
                    Button("周末") { weekdays = [6, 7] }
                        .buttonStyle(JobPillButtonStyle())
                }
            } else if periodicMode == .monthly {
                FlowTagRow(spacing: 5) {
                    ForEach(JobSchedule.monthDayRuns(Array(monthDays)), id: \.self) { run in
                        ConstraintTag(text: JobSchedule.monthDayLabel(run), tint: .accentColor) {
                            monthDays.subtract(run)
                        }
                    }
                    if monthLastDay {
                        ConstraintTag(text: "最后一天", tint: .accentColor) { monthLastDay = false }
                    }
                    Button("+ 选日期", action: pickMonthDays)
                        .buttonStyle(JobPillButtonStyle())
                        .background(PillAnchorView(box: monthAnchor))
                }
            }
        }
    }

    private var onceControls: some View {
        HStack(spacing: 8) {
            DateField(date: Binding(get: { onceDate }, set: { if let day = $0 { onceDate = day } }))
            ClockField(text: $onceTime)
        }
    }

    private var cronControls: some View {
        let invalid = if case .failure = CronExpression.parse(cronExpr) { true } else { false }
        return HStack(spacing: 8) {
            BoxField(text: $cronExpr, prompt: "分 时 日 月 周", invalid: invalid, monospaced: true)
            DropdownButton(anchor: templateAnchor, hovering: $templateHover, action: pickTemplate) {
                Text("常用模板")
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
        }
    }

    // MARK: - 例外条件折叠区

    @ViewBuilder
    private var constraintsSection: some View {
        let current = builtConstraints
        let count = current.effectiveCount(for: builtSchedule)
        VStack(alignment: .leading, spacing: 7) {
            FlowTagRow(spacing: 5) {
                ForEach(excludeDates, id: \.self) { token in
                    ConstraintTag(text: "排除 \(Self.prettyDateToken(token))", tint: FieldInk.error) {
                        excludeDates.removeAll { $0 == token }
                    }
                }
                if !excludeWeekdays.isEmpty {
                    let names = excludeWeekdays.sorted().map { "周" + JobSchedule.shortWeekdayName($0) }.joined(separator: "、")
                    ConstraintTag(text: "排除 \(names)", tint: FieldInk.error) {
                        excludeWeekdays.removeAll()
                    }
                }
                if activeHoursEnabled {
                    ConstraintTag(text: "只在 \(activeStart) 到 \(activeEnd)", tint: .accentColor) {
                        activeHoursEnabled = false
                    }
                }
                if startDate != nil || endDate != nil {
                    let label = switch (startDate.map(Self.prettyDateToken), endDate.map(Self.prettyDateToken)) {
                    case let (s?, e?): "\(s) 到 \(e)"
                    case let (s?, nil): "\(s) 起"
                    case let (nil, e?): "到 \(e)"
                    default: ""
                    }
                    ConstraintTag(text: label, tint: nil) {
                        startDate = nil
                        endDate = nil
                    }
                }
                if ignoreQuietHours {
                    ConstraintTag(text: "静默时段也跑", tint: .orange) {
                        ignoreQuietHours = false
                    }
                }
                Button {
                    constraintsExpanded.toggle()
                } label: {
                    Text(constraintsExpanded
                         ? "收起例外"
                         : (count > 0 ? "编辑例外" : "+ 添加例外"))
                }
                .buttonStyle(JobPillButtonStyle())
            }

            AccordionReveal(isExpanded: constraintsExpanded) {
                VStack(alignment: .leading, spacing: 9) {
                    constraintRow("不执行的日期") {
                        Button("+ 选日期", action: pickExcludeDates)
                            .buttonStyle(JobPillButtonStyle())
                            .background(PillAnchorView(box: excludeAnchor))
                        Text("按住拖动可以选一段")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    constraintRow("不执行的星期") {
                        ForEach(1...7, id: \.self) { day in
                            JobDayToggle(title: JobSchedule.shortWeekdayName(day), on: excludeWeekdays.contains(day),
                                         excluding: true) {
                                if excludeWeekdays.remove(day) == nil { excludeWeekdays.insert(day) }
                            }
                        }
                    }
                    if showsActiveHours {
                        constraintRow("只在时段内") {
                            Toggle("只在时段内", isOn: $activeHoursEnabled)
                                .labelsHidden().toggleStyle(WaiSwitchStyle())
                            HStack(spacing: 6) {
                                ClockField(text: $activeStart)
                                Text("到").foregroundStyle(.secondary)
                                ClockField(text: $activeEnd)
                            }
                            .padding(.leading, 4)
                            .opacity(activeHoursEnabled ? 1 : 0.35)
                            .disabled(!activeHoursEnabled)
                            .animation(.easeOut(duration: 0.2), value: activeHoursEnabled)
                        }
                    }
                    if !builtSchedule.isOnce {
                        constraintRow("有效期") {
                            // 两头互相顶:选得比另一头还晚或还早,就把另一头放开
                            DateField(date: Binding(get: { startDate }, set: { day in
                                startDate = day
                                if let day, let end = endDate, day > end { endDate = nil }
                            }), emptyTitle: "不限")
                            Text("到").foregroundStyle(.secondary)
                            DateField(date: Binding(get: { endDate }, set: { day in
                                endDate = day
                                if let day, let start = startDate, day < start { startDate = nil }
                            }), emptyTitle: "不限")
                        }
                    }
                    constraintRow("静默时段也跑") {
                        Toggle("静默时段也跑", isOn: $ignoreQuietHours)
                            .labelsHidden().toggleStyle(WaiSwitchStyle())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.14)))
            }
        }
    }

    // MARK: - 操作与格式化

    /// 从最后一个时刻往后三小时,撞上已有的再往后挪。
    private func addTime() {
        var minute = (JobSchedule.minutes([periodicTimes.last ?? "06:00"]).first ?? 360) + 180
        let taken = Set(JobSchedule.minutes(periodicTimes))
        while taken.contains(minute % 1_440) { minute += 60 }
        periodicTimes.append(JobSchedule.formatClock(minute % 1_440 / 60, minute % 60))
        periodicTimes.sort()
    }

    private func pickMonthDays() {
        guard let view = monthAnchor.view else { return }
        CalendarPopover.present(from: view, mode: .monthDays(days: monthDays, last: monthLastDay)) { result in
            guard case .monthDays(let days, let last) = result else { return }
            monthDays = days
            monthLastDay = last
        }
    }

    private func pickExcludeDates() {
        guard let view = excludeAnchor.view else { return }
        CalendarPopover.present(from: view, mode: .range(marked: excludeDates)) { result in
            guard case .range(let token) = result, !excludeDates.contains(token) else { return }
            excludeDates = (excludeDates + [token]).sorted()
        }
    }

    private func pickTemplate() {
        guard let view = templateAnchor.view else { return }
        let items = Self.cronTemplates.map { template in
            DeskMenuItem.choice(template.label, checked: template.expr == cronExpr) { cronExpr = template.expr }
        }
        DropdownMenu.present(items, from: view)
    }

    private func constraintRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            content()
        }
        .frame(minHeight: 26)
    }

    private func finished() -> JobEdit {
        var out = job
        out.title = out.title.trimmingCharacters(in: .whitespaces)
        out.schedule = builtSchedule
        out.constraints = builtConstraints
        return JobEdit(opened: opened, saved: out)
    }

    private func field<Content: View>(_ label: String, top: Bool = false,
                                      @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: top ? .top : .center, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .leading)
                .padding(.top, top ? 6 : 0)
            content()
        }
    }

    private static func prettyDateToken(_ token: String) -> String {
        if let r = JobSchedule.parseDateRange(token),
           let (_, am, ad) = JobSchedule.parseYMD(r.start),
           let (_, bm, bd) = JobSchedule.parseYMD(r.end) {
            return String(format: "%02d/%02d 到 %02d/%02d", am, ad, bm, bd)
        }
        if let (_, m, d) = JobSchedule.parseYMD(token) {
            return String(format: "%02d/%02d", m, d)
        }
        return token
    }

}

private struct ConstraintTag: View {
    let text: String
    var tint: Color?
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(text).font(.system(size: 11.5)).lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(PhaseButtonStyle { label, phase in
                label.opacity(ButtonInk.glyph(rest: 0.75, hover: 1, phase))
            })
        }
        .padding(.horizontal, 7)
        .frame(height: 21)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(tint.map { $0.opacity(0.15) } ?? Color.primary.opacity(0.08)))
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
    }
}

/// 「+ 时刻」「工作日」这类小按钮:浅底圆角
private struct JobPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonStyle { label, phase in
            label
                .font(.system(size: 11.5))
                .lineLimit(1)
                .foregroundStyle(phase.hovering ? Color.primary : Color.secondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(ButtonInk.fill(rest: 0.07, hover: 0.11, phase))))
                .contentShape(Rectangle())
        }
        .makeBody(configuration: configuration)
    }
}

/// 只有一个小图标的按钮:悬停变亮
private struct JobIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonStyle { label, phase in
            label
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.primary.opacity(ButtonInk.glyph(rest: 0.55, hover: 0.9, phase)))
                .frame(width: 14, height: 18)
                .contentShape(Rectangle())
        }
        .makeBody(configuration: configuration)
    }
}

/// 「删除」:红字,悬停浅红底
private struct JobDangerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonStyle { label, phase in
            label
                .font(.system(size: 12))
                .foregroundStyle(FieldInk.error)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(FieldInk.error.opacity(ButtonInk.fill(rest: 0, hover: 0.13, phase))))
                .contentShape(Rectangle())
        }
        .makeBody(configuration: configuration)
    }
}

/// 一格星期:选中蓝底蓝框;`excluding` 时选中是红底划掉
private struct JobDayToggle: View {
    let title: String
    let on: Bool
    var excluding = false
    let action: () -> Void

    var body: some View {
        let tint = excluding ? FieldInk.error : Color.accentColor
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: on && !excluding ? .medium : .regular))
                .strikethrough(on && excluding)
                .foregroundStyle(on ? tint : Color.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(PhaseButtonStyle { [on] label, phase in
            label
                .background(shape.fill(on ? tint.opacity(phase.hovering ? 0.28 : 0.2)
                    : Color.primary.opacity(ButtonInk.fill(rest: 0.06, hover: 0.1, phase))))
                .overlay(shape.strokeBorder(on ? tint.opacity(0.55) : .clear, lineWidth: 1))
        })
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct FlowTagRow: SwiftUI.Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 420
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func arrange(width: CGFloat, subviews: LayoutSubviews) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineH: CGFloat = 0
        var lineStart = 0
        var out: [CGRect] = []
        // 一行排完再按这行的高度居中:分段、时刻框、小按钮高矮不一
        func centerLine() {
            for i in lineStart..<out.count { out[i].origin.y = y + (lineH - out[i].height) / 2 }
            lineStart = out.count
        }
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                centerLine()
                x = 0; y += lineH + spacing; lineH = 0
            }
            out.append(CGRect(x: x, y: y, width: min(size.width, width), height: size.height))
            x += size.width + spacing
            lineH = max(lineH, size.height)
        }
        centerLine()
        return out
    }
}

// MARK: - 内置后台处理

/// 内置只读行「知识库处理」:不进 JobStore(那里一条任务就是主会话上的一轮模型),调度归 WikiTickScheduler。
private struct WikiJobRow: View {
    let status: WikiBridge.Status
    let onRun: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("知识库处理")
                    JobChip(text: "每 30 分钟")
                }
                Text(Self.resultLine(status))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onRun) { Label("立刻跑", systemImage: "play.fill") }
                .buttonStyle(JobGhostButtonStyle())
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .animation(.easeOut(duration: 0.15), value: hovering)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    static func resultLine(_ s: WikiBridge.Status) -> String {
        var line = s.last_run.isEmpty ? "还没跑过" : "上次 \(KnowledgeSettingsSection.pretty(s.last_run)) 运行"
        if let c = s.counts {
            line += "，现在 \(c.pending) 条待处理，\(c.held) 条等你确认，本周收进 \(c.merged_week) 条"
        }
        return line
    }
}
