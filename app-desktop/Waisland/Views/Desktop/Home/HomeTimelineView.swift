import AppKit
import Combine
import SwiftUI

/// 首页正文:置顶的「等你处理」、一根今天的时间轴(已经发生的、现在在跑的、接下来的),最底部是派活栏。
/// 时间轴贴着派活栏往上长:内容不满一屏时靠底,超出后默认停在底部,更早的往上翻。
struct HomeTimelineView: View {
    let feed: HomeFeed
    let snapshot: HomeSnapshot
    let router: HomeRouter
    let navigation: DesktopNavigation
    /// 「等你处理」里点过、正在离场的条目先滤掉(只订阅 hidden 键集合，不随特效帧刷新)
    @State private var hiddenIDs: Set<String> = Set(HomeExitEffects.shared.hidden.keys)
    /// 「等你处理」上一刻显示着的条目:列表变空时用它画整张卡碎掉的样子
    @State private var shownNeedsYou: [NeedsYouItem] = []
    /// 缓存 pastItems / todayItems 与共享 1Hz 时钟（非 Observable 盒，避免自身被秒脉冲触发重算）
    @State private var memo = TimelineMemo()
    @State private var clockBox = HomeClockBox()
    @ObservedObject private var themeStore = ThemeStore.shared

    init(feed: HomeFeed, snapshot: HomeSnapshot, router: HomeRouter, navigation: DesktopNavigation) {
        self.snapshot = snapshot
        self.feed = feed
        self.router = router
        self.navigation = navigation
    }

    static let columnWidth: CGFloat = 760
    private static let hoverBleed: CGFloat = 8

    private var needsSecondClock: Bool {
        snapshot.active.contains(where: Self.needsElapsedClock)
            || snapshot.timeline.earlier.contains { $0.live == .running }
            || snapshot.timeline.upcoming.contains { $0.live == .running }
    }

    private static func needsElapsedClock(_ node: DispatchNode) -> Bool {
        node.status != .waiting && node.startedAt != nil && (node.kind == .ticket || node.kind == .subagent)
    }

    var body: some View {
        let needsYou = snapshot.needsYou.filter { !hiddenIDs.contains($0.id) }
        let needsYouIDs = needsYou.map(\.id)
        let exits = HomeExitEffects.shared
        let isThemed = !themeStore.active.isDefault
        ZStack {
            if isThemed {
                GeometryReader { geo in
                    let colW = min(Self.columnWidth, max(0, geo.size.width - 48))
                    let gutter = max(0, (geo.size.width - colW) / 2)
                    ThemeSnowfallSwiftUIView(
                        slotID: .homeMarginsAndTimeline,
                        gutterWidth: gutter,
                        shelterRange: gutter...(gutter + colW),
                        showsBokehAndTrees: true,
                        showsBottomDrift: true,
                        densityScale: 0.78
                    )
                    .allowsHitTesting(false)
                }
                .sidebarFill()
            }
            VStack(spacing: 10) {
                VStack(spacing: 0) {
                    HomeHeader(summary: snapshot.summary, panel: navigation.rightPanel, showsThemeBadge: true)
                    if isThemed {
                        ThemeSlotSwiftUIView(slotID: .chatHeaderGarland)
                            .frame(height: 18)
                            .sidebarFill()
                            .allowsHitTesting(false)
                    }
                    VStack(spacing: 10) {
                        if !needsYou.isEmpty {
                            NeedsYouPanel(items: needsYou, router: router, wikiHeld: feed.services.wikiHeld)
                                .frame(height: NeedsYouPanel.height(rows: needsYou.count))
                                .frame(maxWidth: Self.columnWidth)
                                // 最后一条走了整张卡由特效层碎掉,这里立刻撤
                                .transition(.asymmetric(insertion: .opacity,
                                                        removal: AnyTransition.opacity.animation(.linear(duration: 0.04))))
                        }
                        GeometryReader { geo in
                            ScrollView(.vertical, showsIndicators: false) {
                                axis(snapshot)
                                    .frame(maxWidth: Self.columnWidth)
                                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .bottom)
                                    .padding(.horizontal, Self.hoverBleed)
                                    .background(HomeScrollObserver())
                            }
                            // 行的悬停底色向两侧各伸 8pt(DeskRowHover),滚动区跟着外扩,圆角才不被裁成直角
                            .padding(.horizontal, -Self.hoverBleed)
                            .homeScrollAnchor()
                        }
                    }
                    .padding(EdgeInsets(top: isThemed ? 4 : 14, leading: 24, bottom: 0, trailing: 24))
                    .sidebarCentered()
                    // 有条目离场时,下面的条目与时间线弹性补位(先快后慢,略带回弹)
                    .animation(HomeExitEffects.settle, value: needsYouIDs)
                }
                .onAppear {
                    shownNeedsYou = needsYou
                    clockBox.clock.setActive(needsSecondClock)
                }
                .onDisappear { clockBox.clock.setActive(false) }
                .onChange(of: needsSecondClock) { _, active in clockBox.clock.setActive(active) }
                .onReceive(exits.$hidden.map { Set($0.keys) }.removeDuplicates()) { hiddenIDs = $0 }
                // 最后一条处理完(在这里点的允许、去回答,或在别处处理掉的),整张卡碎成粒子;
                // 点先放着 / 收录走的最后一条已由卡自己碎过
                .onChange(of: needsYouIDs) { _, ids in
                    if ids.isEmpty, !shownNeedsYou.isEmpty, !exits.panelTaken {
                        NeedsYouPanel(items: shownNeedsYou, router: router, wikiHeld: feed.services.wikiHeld)
                            .dissolveWhole(rows: shownNeedsYou)
                    }
                    exits.panelTaken = false
                    shownNeedsYou = needsYou
                }
                .onChange(of: snapshot.needsYou.map(\.id)) { _, ids in
                    exits.reconcile(currentIDs: Set(ids), approvingNow: feed.services.wikiHeld.approving)
                }
                .onChange(of: feed.services.wikiHeld.approving) { _, approving in
                    exits.reconcile(currentIDs: Set(snapshot.needsYou.map(\.id)), approvingNow: approving)
                }
                // 往日区块使用 LazyVStack 时，滑在视口外的报错卡收不到重试广播；若主循环下一拍仍未被在场卡片接走，由这里兜底触发重跑。
                .onReceive(exits.retryRequests) { key in
                    guard let match = snapshot.timeline.past.lazy.flatMap(\.entries).first(where: {
                        guard let failure = $0.failure, canRetry(failure, at: $0.time) else { return false }
                        return JobRetry.entryID(jobID: failure.jobID, failedAt: $0.time ?? .distantPast) == key
                    }), let failure = match.failure else { return }
                    DispatchQueue.main.async {
                        guard !exits.vanishing.contains(key), canRetry(failure, at: match.time) else { return }
                        retry(failure, title: match.title, failedAt: match.time)
                    }
                }
                DispatchBar(router: router)
                    .frame(maxWidth: Self.columnWidth)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
                    .sidebarCentered()
            }
        }
    }

    private func axis(_ snapshot: HomeSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            earlier(snapshot.timeline)
            TimelineView(.everyMinute) { nowMark($0.date) }
            running(snapshot.active, ongoing: snapshot.timeline.ongoing)
            upcoming(snapshot.timeline, agenda: snapshot.agenda)
        }
    }

    // MARK: - 前几天与今天到现在

    enum EarlierItem: Identifiable {
        case label(id: String, text: String)
        case note(id: String, text: String)
        case skeleton(id: String, rows: Int)
        case entry(id: String, entry: TimelineEntry)

        var id: String {
            switch self {
            case .label(let id, _), .note(let id, _), .skeleton(let id, _), .entry(let id, _):
                return id
            }
        }
    }

    /// 跨天存档复用同一套天内 id（如 `done:evolve`、`today:job-run:*`），视图层拼上日期前缀确保唯一；
    /// 报错卡附带失败时刻，点重试后原报错卡撤下、灰色记录在原位淡入、新开跑卡片从「现在」上方进入。
    static func entryViewID(_ entry: TimelineEntry) -> String {
        if entry.failure != nil {
            return "\(entry.id):failed@\(Int((entry.time ?? .distantPast).timeIntervalSince1970))"
        }
        if let runKey = entry.runKey {
            return runKey
        }
        return entry.id
    }

    static func pastItems(_ line: HomeTimeline) -> [EarlierItem] {
        var items: [EarlierItem] = []
        for day in line.past {
            items.append(.label(id: "day:\(day.day)", text: Self.dayTitle(day.date)))
            for entry in day.entries {
                if day.day == line.pastFreshDay, entry.id == line.pastFreshID {
                    items.append(.label(id: "visit:past:\(day.day)", text: "上次来过之后"))
                }
                items.append(.entry(id: "past:\(day.day):\(entryViewID(entry))", entry: entry))
            }
        }
        return items
    }

    static func todayItems(_ line: HomeTimeline, slowLoaded: Bool) -> [EarlierItem] {
        var items: [EarlierItem] = []
        if line.freshFrom != 0 || !line.past.isEmpty {
            items.append(.label(id: "label:today-so-far", text: "今天到现在"))
        }
        if line.earlier.isEmpty {
            // 日程、回顾、投稿第一次读回来之前不下结论,先用骨架占位
            items.append(slowLoaded
                ? .note(id: "empty:today", text: "今天还没有发生什么")
                : .skeleton(id: "skeleton:today", rows: 3))
        }
        for (index, entry) in line.earlier.enumerated() {
            if index == line.freshFrom {
                items.append(.label(id: "visit:today", text: "上次来过之后"))
            }
            items.append(.entry(id: "today:\(entryViewID(entry))", entry: entry))
        }
        return items
    }

    static func earlierItems(_ line: HomeTimeline, slowLoaded: Bool) -> [EarlierItem] {
        pastItems(line) + todayItems(line, slowLoaded: slowLoaded)
    }

    /// 前几天(保留 7 天)排在今天之前,按视口惰性挂载;今天到现在全量常驻。
    @ViewBuilder private func earlier(_ line: HomeTimeline) -> some View {
        if !line.past.isEmpty {
            LazyVStack(alignment: .leading, spacing: 0) {
                earlierRows(memo.pastItems(line))
            }
        }
        earlierRows(memo.todayItems(line, slowLoaded: feed.board.slowLoaded))
    }

    private func earlierRows(_ items: [EarlierItem]) -> some View {
        ForEach(items) { item in
            switch item {
            case .label(_, let text):
                AxisLabel(text: text)
            case .note(_, let text):
                AxisNote(text: text)
            case .skeleton(_, let rows):
                AxisSkeleton(rows: rows)
            case .entry(_, let entry):
                entryRow(entry)
            }
        }
    }

    // MARK: - 现在

    private func nowMark(_ now: Date) -> some View {
        AxisRow(time: HomeClock.time(now), timeColor: HomeInk.runningText, minHeight: 34) {
            Circle().fill(WaiInk.running).frame(width: 11, height: 11)
        } content: {
            HStack(spacing: 8) {
                Text("现在")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HomeInk.runningText)
                if themeStore.active.isDefault {
                    Rectangle().fill(WaiInk.running.opacity(0.45)).frame(height: 1)
                } else {
                    let line = themeStore.active.tokens.homeNowLine.swiftUIColor
                    LinearGradient(colors: [line, line.opacity(0.28)], startPoint: .leading, endPoint: .trailing)
                        .frame(height: 1)
                }
                CanvasTextButton(title: "看全景") { navigation.homeCanvasExpanded = true }
            }
        }
    }

    @ViewBuilder private func running(_ active: [DispatchNode], ongoing: [TimelineEntry]) -> some View {
        if active.isEmpty && ongoing.isEmpty {
            AxisNote(text: "现在没有在跑的智能体")
        } else {
            ForEach(ongoing) { entry in
                AxisRow {
                    Circle().fill(WaiInk.running).frame(width: 7, height: 7)
                } content: {
                    rowText(entry.title, detail: entry.until.map { "进行到 " + HomeClock.time($0) })
                }
            }
            if !active.isEmpty {
                AxisRow {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                        ForEach(active) { node in
                            Button { router.open(node) } label: {
                                TimelineNodeCard(node: node, clock: Self.needsElapsedClock(node) ? clockBox.clock : nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    // MARK: - 接下来

    @ViewBuilder private func upcoming(_ line: HomeTimeline, agenda: AgendaSnapshot) -> some View {
        AxisLabel(text: "接下来")
        if line.upcoming.isEmpty {
            if feed.board.slowLoaded { AxisNote(text: "今天后面没有安排") } else { AxisSkeleton(rows: 2) }
        }
        ForEach(line.upcoming) { entryRow($0) }
        if let note = Self.permissionNote(agenda) { AxisNote(text: note) }
    }

    /// 往日的标签:昨天写「昨天」,更早的写日期与星期
    static func dayTitle(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) { return "昨天" }
        return HomeHeader.dateLabel(date, calendar: calendar)
    }

    static func permissionNote(_ agenda: AgendaSnapshot) -> String? {
        switch (agenda.calendarUnavailable, agenda.remindersUnavailable) {
        case (true, true): return "日历与提醒事项未授权,在 设置 ▸ 权限 里打开"
        case (true, false): return "日历未授权,在 设置 ▸ 权限 里打开"
        case (false, true): return "提醒事项未授权,在 设置 ▸ 权限 里打开"
        default: return nil
        }
    }

    // MARK: - 行

    @ViewBuilder private func entryRow(_ entry: TimelineEntry) -> some View {
        if let live = entry.live {
            LiveEntryRow(entry: entry, live: live, panel: navigation.rightPanel,
                         clock: live == .running ? clockBox.clock : nil, open: { router.open(entry) })
                // 跑完收成一行:卡片淡出、略向上收,原位的那一行淡入
                .transition(.asymmetric(insertion: .opacity,
                                        removal: AnyTransition.opacity.combined(with: .scale(scale: 0.97, anchor: .top))))
        } else if let failure = entry.failure {
            CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
                pin(.failed)
            } content: {
                FailureTimelineCard(title: entry.title, failure: failure,
                                    verb: "没跑成",
                                    key: JobRetry.entryID(jobID: failure.jobID, failedAt: entry.time ?? .distantPast),
                                    canRetry: canRetry(failure, at: entry.time),
                                    open: { router.open(entry) },
                                    retry: { retry(failure, title: entry.title, failedAt: entry.time) })
            }
            // 飞走的那张由特效层画,原位立刻撤,不跟着补位的弹性慢慢淡出(会和飞行中的卡叠影)
            .transition(.asymmetric(insertion: .opacity,
                                    removal: AnyTransition.opacity.animation(.linear(duration: 0.04))))
        } else if let review = entry.review {
            CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
                pin(entry.tone)
            } content: {
                ReviewTimelineCard(title: HomeTimeline.reviewCardTitle(review.day, now: Date()), review: review,
                                   open: { router.open(entry) }, refresh: { await feed.board.refreshDigestNow() })
            }
        } else if let batch = entry.batch, !batch.isEmpty {
            CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
                pin(entry.tone)
            } content: {
                WikiBatchTimelineCard(entry: entry) { router.open($0) }
            }
        } else if let changes = entry.changes, !changes.isEmpty {
            CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
                pin(entry.tone)
            } content: {
                ProfileChangesTimelineCard(title: entry.title, changes: changes, open: { router.open(entry) })
            }
        } else {
            plainRow(entry)
        }
    }

    @ViewBuilder private func plainRow(_ entry: TimelineEntry) -> some View {
        let future = entry.tone == .next || entry.tone == .upcoming
        let row = AxisRow(time: entry.time.map(HomeClock.time) ?? entry.slot ?? "",
                          timeColor: future ? DeskInk.primary : DeskInk.secondary) {
            pin(entry.tone)
        } content: {
            HStack(spacing: 8) {
                rowText(entry.title, detail: entry.detail, strong: entry.tone == .next,
                        dim: entry.tone == .muted)
                if entry.tone == .next {
                    Text("下一项")
                        .font(.system(size: 11))
                        .foregroundStyle(HomeInk.runningText)
                }
                Spacer(minLength: 0)
            }
        }
        Group {
            if entry.target == nil {
                row
            } else {
                row.deskTapRow { router.open(entry) }
            }
        }
        .transition(entry.isRetryRecord ? Self.recordArrival : Self.rowArrival)
    }

    /// 报错卡飞走后原位的灰色记录:等卡片离开、位置收拢到一半再淡入,像卡片在原地留下的影子
    private static let recordArrival = AnyTransition.asymmetric(
        insertion: AnyTransition.opacity.animation(.easeOut(duration: 0.3).delay(0.14)), removal: .opacity)
    /// 新出现的行(重跑的「正在跑」):从略高处落下并淡入
    private static let rowArrival = AnyTransition.asymmetric(
        insertion: AnyTransition.opacity.combined(with: .offset(y: -6)), removal: .opacity)

    /// 只有任务最近一次运行没跑成才能重试(往日存档里更早的报错只留记录);正在跑的不再给按钮
    private func canRetry(_ failure: TimelineEntry.Failure, at time: Date?) -> Bool {
        guard let time, let job = feed.board.jobs.first(where: { $0.id == failure.jobID }),
              let ran = job.lastRunAt, abs(ran.timeIntervalSince(time)) < 1 else { return false }
        return feed.center.jobRuns[job.id] == nil
    }

    /// 交接:原位记下一行灰色记录,在后台重跑这条任务,当场重读任务。
    /// 三件事落在同一次弹性里:报错卡撤掉、灰色记录留在原位、重跑的那一行出现在「现在」上方。
    private func retry(_ failure: TimelineEntry.Failure, title: String, failedAt: Date?) {
        let job = JobStore.load().first { $0.id == failure.jobID }
        withAnimation(HomeExitEffects.settle) {
            feed.board.recordRetry(JobRetry(jobID: failure.jobID, title: title, failedAt: failedAt ?? Date()))
            if let job { feed.center.runJob(job) }
            feed.board.reloadJobs()
        }
    }

    private func rowText(_ title: String, detail: String?, strong: Bool = false, dim: Bool = false) -> some View {
        var line = Text(title).fontWeight(strong ? .semibold : .regular)
        if let detail, !detail.isEmpty {
            line = line + Text("  ") + Text(detail).font(.system(size: 11.5)).foregroundColor(DeskInk.secondary)
        }
        return line
            .font(.system(size: 12.5))
            .foregroundStyle(dim ? DeskInk.secondary : DeskInk.primary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// 轴上的圆点;空心的先铺一层窗口底色,轴线不从中间穿过。
    @ViewBuilder private func pin(_ tone: TimelineEntry.Tone) -> some View {
        switch tone {
        case .ok:
            Circle().fill(WaiInk.done).frame(width: 7, height: 7)
        case .failed:
            Circle().fill(HomeInk.danger).frame(width: 7, height: 7)
        case .muted:
            Circle().fill(WaiInk.mute).frame(width: 7, height: 7)
        case .running:
            StatusPulseDot(color: WaiInk.running, size: 7)
        case .next:
            Circle().fill(DeskInk.window).overlay(Circle().strokeBorder(WaiInk.running, lineWidth: 1.5))
                .frame(width: 8, height: 8)
        case .upcoming:
            Circle().fill(DeskInk.window).overlay(Circle().strokeBorder(WaiInk.mute, lineWidth: 1.3))
                .frame(width: 8, height: 8)
        }
    }
}

/// 首页共享 1Hz 时钟：仅在有走秒卡片挂载时启动单一定时器，静态页面零唤醒。
@MainActor
private final class HomeSecondClock: ObservableObject {
    @Published private(set) var now = Date()
    nonisolated(unsafe) private var timer: Timer?

    func setActive(_ active: Bool) {
        if active {
            guard timer == nil else { return }
            now = Date()
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.now = Date() }
            }
            t.tolerance = 0.15
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    deinit { timer?.invalidate() }
}

@MainActor
private final class HomeClockBox {
    let clock = HomeSecondClock()
}

/// 缓存时间线列表派生数组，避免相同快照下反复构造与格式化日期标签。
@MainActor
private final class TimelineMemo {
    private var pastKey: (days: [HomeTimeline.PastDay], freshDay: String?, freshID: String?, todayDay: String)?
    private var cachedPast: [HomeTimelineView.EarlierItem] = []
    private var todayKey: (entries: [TimelineEntry], freshFrom: Int?, hasPast: Bool, slowLoaded: Bool)?
    private var cachedToday: [HomeTimelineView.EarlierItem] = []

    func pastItems(_ line: HomeTimeline) -> [HomeTimelineView.EarlierItem] {
        let todayDay = HomeDigest.dayString(Date())
        if let k = pastKey, k.days == line.past, k.freshDay == line.pastFreshDay,
           k.freshID == line.pastFreshID, k.todayDay == todayDay {
            return cachedPast
        }
        let items = HomeTimelineView.pastItems(line)
        pastKey = (line.past, line.pastFreshDay, line.pastFreshID, todayDay)
        cachedPast = items
        return items
    }

    func todayItems(_ line: HomeTimeline, slowLoaded: Bool) -> [HomeTimelineView.EarlierItem] {
        let hasPast = !line.past.isEmpty
        if let k = todayKey, k.entries == line.earlier, k.freshFrom == line.freshFrom,
           k.hasPast == hasPast, k.slowLoaded == slowLoaded {
            return cachedToday
        }
        let items = HomeTimelineView.todayItems(line, slowLoaded: slowLoaded)
        todayKey = (line.earlier, line.freshFrom, hasPast, slowLoaded)
        cachedToday = items
        return items
    }
}

/// 时间线上正在跑或排着的卡片行:仅运行中订阅共享秒时钟,排队态保持静止。
private struct LiveEntryRow: View {
    let entry: TimelineEntry
    let live: TimelineEntry.Live
    let panel: RightPanelModel
    let clock: HomeSecondClock?
    let open: () -> Void
    @State private var selected = false

    var body: some View {
        Group {
            if let clock {
                RunningLiveEntryContent(entry: entry, live: live, clock: clock, selected: selected, open: open)
            } else {
                CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
                    Circle().fill(DeskInk.window).overlay(Circle().strokeBorder(WaiInk.mute, lineWidth: 1.3))
                        .frame(width: 8, height: 8)
                } content: {
                    RunningTimelineCard(entry: entry, run: nil, now: Date(), selected: selected, open: open)
                }
            }
        }
        .onAppear { selected = Self.isShowing(entry, in: panel) }
        .onReceive(panel.objectWillChange) { _ in
            DispatchQueue.main.async {
                let next = Self.isShowing(entry, in: panel)
                if next != selected { selected = next }
            }
        }
    }

    private static func isShowing(_ entry: TimelineEntry, in panel: RightPanelModel) -> Bool {
        guard !panel.isCollapsed, case .detail(let detail)? = entry.target else { return false }
        return panel.selectedTab?.kind.dedupeKey == "detail:" + detail.key
    }
}

private struct RunningLiveEntryContent: View {
    let entry: TimelineEntry
    let live: TimelineEntry.Live
    @ObservedObject var clock: HomeSecondClock
    let selected: Bool
    let open: () -> Void
    @ObservedObject private var runs = RunTracker.shared

    var body: some View {
        let run = entry.runKey.flatMap(runs.run)
        CardAxisRow(time: entry.time.map(HomeClock.time) ?? "") {
            if run?.stalled(now: clock.now) == true {
                StatusPulseDot(color: WaiInk.waiting, size: 7, breathing: false)
            } else {
                StatusPulseDot(color: WaiInk.running, size: 7)
            }
        } content: {
            RunningTimelineCard(entry: entry, run: run, now: clock.now, selected: selected, open: open)
        }
    }
}

// MARK: - 轴

/// 时间轴的一行:左边时刻,中间轴线与圆点,右边内容。轴线画在行的背景上,行有多高线就有多长。
private struct AxisRow<Mark: View, Content: View>: View {
    static var timeWidth: CGFloat { 48 }
    static var markWidth: CGFloat { 34 }

    var time = ""
    var timeColor = DeskInk.secondary
    var minHeight: CGFloat = 32
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            Text(time)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(timeColor)
                .lineLimit(1)
                .frame(width: Self.timeWidth, alignment: .trailing)
            mark().frame(width: Self.markWidth)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: minHeight)
        .background(alignment: .leading) {
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1)
                .padding(.leading, Self.timeWidth + Self.markWidth / 2 - 0.5)
        }
    }
}

/// 画成卡片的一行:时刻与圆点对齐到卡片的标题行,轴线照样贯穿整行。
private struct CardAxisRow<Mark: View, Content: View>: View {
    var time = ""
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(time)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(DeskInk.secondary)
                .lineLimit(1)
                .frame(width: AxisRow<EmptyView, EmptyView>.timeWidth,
                       height: TimelineCardMetrics.headerHeight, alignment: .trailing)
                .padding(.top, TimelineCardMetrics.insetTop)
            mark()
                .frame(width: AxisRow<EmptyView, EmptyView>.markWidth, height: TimelineCardMetrics.headerHeight)
                .padding(.top, TimelineCardMetrics.insetTop)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .background(alignment: .leading) {
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1)
                .padding(.leading, AxisRow<EmptyView, EmptyView>.timeWidth + AxisRow<EmptyView, EmptyView>.markWidth / 2 - 0.5)
        }
    }
}

extension AxisRow where Mark == EmptyView {
    init(minHeight: CGFloat = 32, @ViewBuilder content: @escaping () -> Content) {
        self.init(minHeight: minHeight, mark: { EmptyView() }, content: content)
    }
}

/// 时间轴上的骨架行:轴上一个灰点,右边一条灰块,整组一道扫光
private struct AxisSkeleton: View {
    var rows = 3

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { i in
                AxisRow {
                    SkeletonDot()
                } content: {
                    SkeletonBar(fraction: SkeletonInk.width(i) * 0.6, height: 10)
                }
            }
        }
        .shimmering()
    }
}

/// 轴上的小节名。
private struct AxisLabel: View {
    let text: String

    var body: some View {
        AxisRow(minHeight: 26) {
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(DeskInk.secondary)
        }
    }
}

/// 轴上的一句说明:某一段没有内容,或权限没开。
private struct AxisNote: View {
    let text: String

    var body: some View {
        AxisRow(minHeight: 30) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(DeskInk.secondary)
        }
    }
}

// MARK: - 在跑的节点

/// 「现在」下面的一张卡:谁在跑、跑到哪一步或在等什么;点开去它的会话。
private struct TimelineNodeCard: View {
    let node: DispatchNode
    let clock: HomeSecondClock?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var waiting: Bool { node.status == .waiting }

    var body: some View {
        HStack(spacing: 8) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(node.kind == .subagent ? "子智能体" : node.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DeskInk.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let clock {
                    LiveNodeMetaText(node: node, clock: clock)
                } else {
                    Text(Self.staticMeta(node))
                        .font(.system(size: 11))
                        .foregroundStyle(waiting ? WaiInk.waiting : DeskInk.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(HomeInk.node, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(waiting ? WaiInk.waiting.opacity(0.8) : Color.white.opacity(0.12)))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var leading: some View {
        switch node.kind {
        case .main:
            PixelLogo(state: waiting ? .waiting : .running, size: 18)
        case .external:
            HookSourceMark(source: node.agent, size: 15)
        default:
            StatusPulseDot(color: waiting ? WaiInk.waiting : WaiInk.running, breathing: !waiting && !reduceMotion)
        }
    }

    static func staticMeta(_ node: DispatchNode) -> String {
        if node.status == .waiting { return ["等你确认", node.waitingFor].compactMap { $0 }.joined(separator: " ") }
        switch node.kind {
        case .main:
            return "在回答"
        case .ticket:
            return "第 \(node.stepCount) 步"
        case .subagent:
            return node.title
        case .external:
            let place = node.place.map { "在 \($0)" + ($0.last?.isASCII == true ? " 里" : "里") }
                ?? node.agent.map(DispatchGraph.agentName)
            let step = node.step?.replacingOccurrences(of: " · ", with: " ")
            return [place, step].compactMap { $0 }.joined(separator: "，")
        case .job:
            return ""
        }
    }

    static func timedMeta(_ node: DispatchNode, now: Date) -> String {
        let elapsed = node.startedAt.map { "已跑 " + HomeClock.duration(now.timeIntervalSince($0)) }
        switch node.kind {
        case .ticket:
            return ["第 \(node.stepCount) 步", elapsed].compactMap { $0 }.joined(separator: "，")
        case .subagent:
            return [node.title, elapsed].compactMap { $0 }.joined(separator: "，")
        default:
            return staticMeta(node)
        }
    }
}

private struct LiveNodeMetaText: View {
    let node: DispatchNode
    @ObservedObject var clock: HomeSecondClock

    var body: some View {
        Text(TimelineNodeCard.timedMeta(node, now: clock.now))
            .font(.system(size: 11))
            .foregroundStyle(DeskInk.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

private extension View {
    /// macOS 15 起省略 `.sizeChanges` 默认锚点（防止懒加载高度或视口变化时 SwiftUI 内部偏移与 AppKit 失步导致空白视口）；
    /// 贴底跟随由 `HomeScrollObserver` 直接同步到 `NSScrollView`。
    @ViewBuilder func homeScrollAnchor() -> some View {
        if #available(macOS 15.0, *) {
            self.defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
        } else {
            self.defaultScrollAnchor(.bottom)
        }
    }
}

/// 首页时间线滚动期标志（非响应式静态布尔，不触发 SwiftUI 视图重算），供行与卡片在滚动中跳过新 `.onHover(true)`。
@MainActor
enum HomeScrollActivity {
    static var isScrolling = false
}

/// 绑定所属 `NSScrollView`：
/// 1. 在用户未上滑离开底部（`pinnedToBottom == true`）期间，监听 `documentView` 与 `contentView` 尺寸变化，
///    直接把 `NSClipView` 滚到 `maxY`，保证首次打开与异步回顾/日程加载后严格贴底（离底 0pt）；
/// 2. 维护 `HomeScrollActivity.isScrolling`，避免快速滚过静止指针时逐帧翻转行级 `@State hovering`。
private struct HomeScrollObserver: NSViewRepresentable {
    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ nsView: ObserverView, context: Context) {}
    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) { nsView.teardown() }

    @MainActor
    final class ObserverView: NSView {
        private weak var boundScroll: NSScrollView?
        private var pinnedToBottom = true
        private var repinning = false
        private var inLiveScroll = false
        private var lastWheelAt: Date = .distantPast
        private var lastOriginY: CGFloat = 0
        private var lastDocHeight: CGFloat = 0
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        nonisolated(unsafe) private var wheelMonitor: Any?
        nonisolated(unsafe) private var idleWork: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            idleWork?.cancel()
            for token in observers { NotificationCenter.default.removeObserver(token) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scroll = enclosingScrollView else {
                teardown()
                return
            }
            if wheelMonitor == nil {
                wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard let self, let window = self.window, event.window === window,
                              let scroll = self.boundScroll, !scroll.isHiddenOrHasHiddenAncestor else { return }
                        let point = scroll.convert(event.locationInWindow, from: nil)
                        guard scroll.bounds.contains(point) else { return }
                        self.lastWheelAt = Date()
                        if event.scrollingDeltaY > 0 {
                            self.pinnedToBottom = false
                        }
                    }
                    return event
                }
            }
            guard boundScroll !== scroll else { return }
            for token in observers { NotificationCenter.default.removeObserver(token) }
            observers.removeAll()
            boundScroll = scroll
            pinnedToBottom = true
            let clip = scroll.contentView
            clip.postsFrameChangedNotifications = true
            clip.postsBoundsChangedNotifications = true
            let nc = NotificationCenter.default
            if let doc = scroll.documentView {
                doc.postsFrameChangedNotifications = true
                lastDocHeight = doc.frame.height
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: doc,
                                                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sizeChanged() }
                })
            }
            observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: clip,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sizeChanged() }
            })
            observers.append(nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveStarted() }
            })
            observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveEnded() }
            })
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.boundsMoved() }
            })
            scrollToBottomIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.scrollToBottomIfNeeded()
            }
        }

        private var userWheeled: Bool {
            Date().timeIntervalSince(lastWheelAt) < 0.6
        }

        private func sizeChanged() {
            guard let scroll = boundScroll, let doc = scroll.documentView else { return }
            lastDocHeight = doc.frame.height
            guard pinnedToBottom, !inLiveScroll, !userWheeled else { return }
            scrollToBottomIfNeeded()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pinnedToBottom, !self.inLiveScroll, !self.userWheeled else { return }
                self.scrollToBottomIfNeeded()
            }
        }

        private func scrollToBottomIfNeeded() {
            guard let scroll = boundScroll, let doc = scroll.documentView else { return }
            let clip = scroll.contentView
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            lastDocHeight = doc.frame.height
            if abs(clip.bounds.origin.y - maxY) > 0.5 {
                repinning = true
                clip.scroll(to: NSPoint(x: 0, y: maxY))
                scroll.reflectScrolledClipView(clip)
                repinning = false
            }
            lastOriginY = clip.bounds.origin.y
        }

        private func liveStarted() {
            inLiveScroll = true
            idleWork?.cancel()
            idleWork = nil
            HomeScrollActivity.isScrolling = true
        }

        private func liveEnded() {
            inLiveScroll = false
            idleWork?.cancel()
            idleWork = nil
            HomeScrollActivity.isScrolling = false
        }

        private func boundsMoved() {
            guard !repinning, let scroll = boundScroll, let doc = scroll.documentView else { return }
            let clip = scroll.contentView
            let y = clip.bounds.origin.y
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            let docUnchanged = abs(doc.frame.height - lastDocHeight) < 0.5
            if inLiveScroll || userWheeled || (docUnchanged && y < lastOriginY - 2) {
                HomeScrollActivity.isScrolling = true
                if !inLiveScroll {
                    idleWork?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, !self.inLiveScroll else { return }
                            self.idleWork = nil
                            HomeScrollActivity.isScrolling = false
                        }
                    }
                    idleWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
                }
                pinnedToBottom = y >= maxY - 2
            } else if y >= maxY - 2 {
                pinnedToBottom = true
            }
            lastOriginY = y
            lastDocHeight = doc.frame.height
        }

        func teardown() {
            inLiveScroll = false
            repinning = false
            boundScroll = nil
            idleWork?.cancel()
            idleWork = nil
            HomeScrollActivity.isScrolling = false
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            wheelMonitor = nil
            for token in observers { NotificationCenter.default.removeObserver(token) }
            observers.removeAll()
        }
    }
}
