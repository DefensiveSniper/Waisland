import Combine
import SwiftUI

/// 首页:一页时间线;「看全景」把在跑的智能体那张图在应用内放大。
struct DesktopHomeView: View {
    let surface: SurfaceState
    let navigation: DesktopNavigation
    @EnvironmentObject private var services: DesktopServices
    @Environment(\.homeBoardSources) private var sources
    @State private var canvasExpanded: Bool
    private var board: HomeBoardModel { navigation.homeBoard }

    init(surface: SurfaceState, navigation: DesktopNavigation) {
        self.surface = surface
        self.navigation = navigation
        _canvasExpanded = State(initialValue: navigation.homeCanvasExpanded)
    }

    var body: some View {
        HomeLiveScope(center: surface.center, cluster: surface.center.botCluster, liveAgents: services.liveAgents,
                      board: board, wikiHeld: services.wikiHeld) {
            content
        }
        .onReceive(navigation.$homeCanvasExpanded.removeDuplicates()) { canvasExpanded = $0 }
        .onAppear { board.start(sources, held: services.wikiHeld) }
        .onDisappear { board.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if note.object is MainWindow { board.windowClosed() }
        }
    }

    private var feed: HomeFeed { HomeFeed(center: surface.center, services: services, board: board) }
    private var router: HomeRouter { HomeRouter(surface: surface, navigation: navigation, services: services) }

    @ViewBuilder private var content: some View {
        if canvasExpanded {
            ExpandedCanvasView(feed: feed, router: router, navigation: navigation)
        } else {
            let snapshot = feed.snapshot(now: Date())
            HomeTimelineView(feed: feed, snapshot: snapshot, router: router, navigation: navigation)
                .task(id: snapshot.nextUpdate) {
                    let delay = max(0.05, snapshot.nextUpdate.timeIntervalSinceNow + 0.05)
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    board.objectWillChange.send()
                }
                .onReceive(RunTracker.shared.$outcomes.removeDuplicates().dropFirst()) { _ in
                    board.objectWillChange.send()
                }
                .onReceive(HomeTimelineArchive.shared.$revision.dropFirst()) { _ in
                    board.objectWillChange.send()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    board.objectWillChange.send()
                }
        }
    }
}

/// 仅监听首页真正消费的会话摘要变化，隔离输入框击键与无关流式 token 刷新。
@MainActor
private final class HomeSessionWatcher: ObservableObject {
    private var cancellables: Set<AnyCancellable> = []
    private var chatCancellable: AnyCancellable?
    private weak var center: SessionCenter?
    private weak var cluster: BotCluster?
    private var lastSignature = 0

    func bind(center: SessionCenter, cluster: BotCluster) {
        guard self.center !== center || self.cluster !== cluster else { return }
        self.center = center
        self.cluster = cluster
        cancellables.removeAll()
        rebindChats()
        center.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.rebindChats() }
            .store(in: &cancellables)
        cluster.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.rebindChats() }
            .store(in: &cancellables)
    }

    private func rebindChats() {
        guard let center, let cluster else { return }
        lastSignature = Self.signature(center: center, cluster: cluster)
        var chats: [ChatSession] = center.chatSessions
        var seen = Set(chats.map(\.id))
        for chat in cluster.tickets.keys.compactMap({ cluster.chat($0) }) where seen.insert(chat.id).inserted {
            chats.append(chat)
        }
        for chat in center.jobRuns.values where seen.insert(chat.id).inserted {
            chats.append(chat)
        }
        chatCancellable = Publishers.MergeMany(chats.map(\.objectWillChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, let center = self.center, let cluster = self.cluster else { return }
                let next = Self.signature(center: center, cluster: cluster)
                guard next != self.lastSignature else { return }
                self.lastSignature = next
                self.objectWillChange.send()
            }
    }

    private static func signature(center: SessionCenter, cluster: BotCluster) -> Int {
        var h = Hasher()
        h.combine(center.mainChat.dotState)
        for chat in center.chatSessions {
            h.combine(chat.id)
            h.combine(chat.unread)
            h.combine(chat.displayTitle)
            h.combine(chat.lastActivityAt)
            h.combine(chat.pendingApproval?.id)
            h.combine(chat.pendingUserInput?.id)
            if chat.role == .side && chat.unread {
                let lastText = chat.messages.last { $0.role == .assistant && !$0.text.isEmpty }?.text
                h.combine(lastText)
            }
        }
        for chat in center.jobRuns.values {
            h.combine(chat.id)
            h.combine(chat.customTitle)
            h.combine(chat.pendingApproval?.id)
            h.combine(chat.pendingUserInput?.id)
        }
        for id in cluster.tickets.keys.sorted() {
            guard let chat = cluster.chat(id) else { continue }
            h.combine(id)
            h.combine(chat.isBusy)
            h.combine(chat.pendingApproval?.id)
            h.combine(chat.pendingUserInput?.id)
            h.combine(chat.subagents.count)
            for sub in chat.subagents {
                h.combine(sub.id)
                h.combine(sub.state)
                h.combine(sub.current)
                h.combine(sub.steps.count)
            }
            if cluster.stage(id).isTurnActive {
                let steps = SessionCenter.botTurnSteps(chat, from: cluster.turnFirstMessage[id] ?? 0)
                h.combine(steps.count)
                h.combine(steps.last?.title)
                h.combine(steps.last?.state)
            }
        }
        return h.finalize()
    }
}

/// 只负责观察:会话中心、工单、外部会话、首页数据或知识库待收录一变,首页随之重算。
private struct HomeLiveScope<Content: View>: View {
    @ObservedObject var center: SessionCenter
    @ObservedObject var cluster: BotCluster
    @ObservedObject var liveAgents: LiveAgentRegistry
    @ObservedObject var board: HomeBoardModel
    @ObservedObject var wikiHeld: WikiHeldQueue
    @StateObject private var watcher = HomeSessionWatcher()
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = watcher.bind(center: center, cluster: cluster)
        content()
    }
}

/// 首页顶栏:标题、日期,右边一句话说清此刻的状况(由上层算好传值)。知识库页用同一条,换标题和小字。
/// 右侧面板收着时,最右边是和会话页同一个「显示右侧面板」按钮。
struct HomeHeader: View {
    var title = "首页"
    /// 标题右边的小字,首页是今天的日期
    var detail = HomeHeader.dateLabel(Date())
    let summary: String
    @ObservedObject var panel: RightPanelModel
    /// 小字与右侧面板开关之间的按钮(空间页的重新载入与「…」),样子同面板开关
    var actions: AnyView? = nil
    /// 仅首页启用日期旁的轻节日胶囊。
    var showsThemeBadge = false

    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        let theme = themeStore.active
        HStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeskInk.primary)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.6))
                if showsThemeBadge, !theme.isDefault,
                   let badge = theme.copy.homeHeaderBadge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(red: 1, green: 0xE0 / 255, blue: 0x82 / 255))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(theme.tokens.accent.withAlpha(0.12).swiftUIColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.tokens.accent.withAlpha(0.34).swiftUIColor, lineWidth: 1))
                }
                Spacer(minLength: 8)
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .allowsHitTesting(false)
            if let actions { actions }
            RightPanelToggleButton(model: panel)
        }
        // 按钮的悬停底比图标宽,右边距与会话页一样收 4pt,图标才对得齐
        .sidebarHeaderLeading(24)
        .padding(.trailing, panel.isCollapsed ? 20 : 24)
        .frame(height: 52)
        .background {
            if !theme.isDefault {
                DeskInk.window
                    .overlay { ThemeHeaderGlowOverlay() }
                    .allowsHitTesting(false)
            }
        }
        .windowDraggable()
        // 细线画在 52 高的栏下面(52–53),与会话页顶栏、右侧面板标签栏的那条对齐
        .padding(.bottom, 1)
        .overlay(alignment: .bottom) {
            if theme.isDefault {
                Rectangle().fill(DeskInk.hairline).frame(height: 1)
            } else {
                ThemeHeaderHairlineOverlay()
            }
        }
        .sidebarFill()
    }

    /// 「11 月 4 日 周三」。
    static func dateLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day, .weekday], from: date)
        let weekdays = ["日", "一", "二", "三", "四", "五", "六"]
        let weekday = weekdays[((parts.weekday ?? 1) - 1) % 7]
        return "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 周\(weekday)"
    }
}
