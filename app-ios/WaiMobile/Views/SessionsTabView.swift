import SwiftUI
import WaiMobileCore

/// 会话与任务页：主会话、工单、科研、侧聊（含已关闭的历史，滚到底分页加载）与定时任务。
struct SessionsTabView: View {
    @Bindable var model: MobileBridgeModel
    let onOpenTarget: (String) -> Void

    private var mainSessions: [BridgeSessionInfo] {
        model.inbox.sessions.filter { $0.role == .main }
    }

    private var ticketSessions: [BridgeSessionInfo] {
        model.inbox.sessions.filter { $0.role == .bot }
    }

    // 与桌面侧边栏同序：最近有动静的排前面
    private var researchSessions: [BridgeSessionInfo] {
        model.inbox.sessions.filter { $0.role == .research }.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private var sideSessions: [BridgeSessionInfo] {
        model.inbox.sessions.filter { $0.role == .side }.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !model.isPaired {
                    Text("请先在「设置」完成与 Mac 的配对。")
                        .font(.footnote)
                        .foregroundStyle(WaiMobileInk.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 48)
                } else if !model.hasReceivedInitialSnapshot {
                    VStack(spacing: 12) {
                        WaiSkeletonCard()
                        WaiSkeletonCard()
                    }
                    .waiShimmering()
                } else {
                    // 行直接挂在 LazyVStack 下，底部占位行滚进视口才触发翻页
                    ForEach(mainSessions, id: \.targetId) { sessionRow($0) }
                    sectionBlock("工单", sessions: ticketSessions)
                    sectionBlock("科研", sessions: researchSessions)
                    if !sideSessions.isEmpty || !model.historyEntries.isEmpty {
                        sectionHeader("侧聊")
                        ForEach(sideSessions, id: \.targetId) { sessionRow($0) }
                        ForEach(model.historyEntries) { historyRow($0) }
                        if model.historyHasMore {
                            // 换 id 让每页加载完都重新触发 onAppear，占位行一直在视口里也能续翻
                            historySkeletonRows
                                .id(model.historyEntries.count)
                                .onAppear { model.loadMoreHistory() }
                        }
                    }
                    if !model.inbox.liveRuns.isEmpty {
                        liveRunsBlock
                            .padding(.top, 18)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(WaiMobileInk.window)
        .navigationTitle("会话与任务")
        .toolbar {
            // 大标题位放自定义行，按钮组与标题同一行；离开导航栏后玻璃底需自己挂
            ToolbarItem(placement: .largeTitle) {
                LargeTitleRow(title: "会话与任务") {
                    titleBarButton("square.and.pencil") {
                        model.createSideSession()
                    }
                    .padding(.horizontal, 4)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }
        }
    }

    private func titleBarButton(_ systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 40, height: 40)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .disabled(!model.isIslandOnline)
    }

    // 桌面侧边栏样式：分组小标题 + 单行会话，不套卡片
    @ViewBuilder
    private func sectionBlock(_ title: String, sessions: [BridgeSessionInfo]) -> some View {
        if !sessions.isEmpty {
            sectionHeader(title)
            ForEach(sessions, id: \.targetId) { sessionRow($0) }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(WaiMobileInk.secondaryText)
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 6)
    }

    private func sessionRow(_ session: BridgeSessionInfo) -> some View {
        Button {
            onOpenTarget(session.targetId)
        } label: {
            rowLabel(title: session.role == .main ? "主会话" : session.title,
                     emphasized: session.role == .main) {
                leadingIcon(for: session)
            } trailing: {
                trailing(for: session)
            }
        }
        .buttonStyle(SessionRowButtonStyle())
    }

    // 已关闭的侧聊：点开即在 Mac 上恢复，恢复后会移到上方的开着的侧聊里
    private func historyRow(_ entry: BridgeArchiveEntry) -> some View {
        Button {
            model.resumeArchive(threadId: entry.threadId)
        } label: {
            rowLabel(title: entry.title, emphasized: false) {
                EmptyView()
            } trailing: {
                relativeTimeText(ms: entry.updatedAtMs)
            }
        }
        .buttonStyle(SessionRowButtonStyle())
        .disabled(!model.isIslandOnline)
    }

    private func rowLabel<Leading: View, Trailing: View>(
        title: String,
        emphasized: Bool,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10) {
            leading()
            Text(title)
                .font(.system(size: 16, weight: emphasized ? .semibold : .regular))
                .foregroundStyle(WaiMobileInk.primaryText)
                .lineLimit(1)
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .contentShape(.rect)
    }

    private var historySkeletonRows: some View {
        VStack(spacing: 0) {
            ForEach([0.62, 0.48, 0.55], id: \.self) { ratio in
                HStack(spacing: 12) {
                    WaiSkeletonBar(height: 14, cornerRadius: 7)
                        .containerRelativeFrame(.horizontal) { w, _ in w * ratio }
                    Spacer(minLength: 12)
                    WaiSkeletonBar(width: 40, height: 11)
                }
                .padding(.horizontal, 14)
                .frame(height: 46)
            }
        }
        .waiShimmering()
    }

    @ViewBuilder
    private func leadingIcon(for session: BridgeSessionInfo) -> some View {
        switch session.role {
        case .main:
            WaiPixelMascot(size: 20)
        case .research:
            Image(systemName: "flask")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WaiMobileInk.research)
                .frame(width: 20)
        default:
            EmptyView()
        }
    }

    // 运行、待处理、未读亮点；工单显示阶段；其余显示最近时间
    @ViewBuilder
    private func trailing(for session: BridgeSessionInfo) -> some View {
        if let stage = session.ticketStage {
            Text(ticketStageLabel(stage))
                .font(.caption.weight(.medium))
                .foregroundStyle(dotColor(for: session) ?? WaiMobileInk.tertiaryText)
        } else if let color = dotColor(for: session) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .frame(width: 28)
        } else if session.updatedAtMs > 0 {
            relativeTimeText(ms: session.updatedAtMs)
        }
    }

    // 每分钟刷新一次相对时间
    private func relativeTimeText(ms: Int64) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(Self.relativeTime(Date(timeIntervalSince1970: Double(ms) / 1000), now: context.date))
                .font(.caption)
                .foregroundStyle(WaiMobileInk.tertiaryText)
                .monospacedDigit()
        }
    }

    /// 与桌面侧边栏同一套相对时间文案
    static func relativeTime(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "\(Int(seconds / 3600)) 小时" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    private var liveRunsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("正在运行的定时任务")
                .font(.caption.weight(.semibold))
                .foregroundStyle(WaiMobileInk.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 10) {
                ForEach(model.inbox.liveRuns) { run in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(run.stalled ? WaiMobileInk.waiting : WaiMobileInk.running)
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(run.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(WaiMobileInk.primaryText)
                                .lineLimit(1)
                            Text(run.line)
                                .font(.caption)
                                .foregroundStyle(WaiMobileInk.secondaryText)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        Button("停止") {
                            model.stopTurn(targetId: run.targetId)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WaiMobileInk.danger)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(WaiMobileInk.card))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WaiMobileInk.hairline))
                }
            }
        }
    }

    private func dotColor(for session: BridgeSessionInfo) -> Color? {
        if session.phase == "awaitingUser" || session.ticketStage?.hasPrefix("needs_you/") == true {
            return session.ticketStage == "needs_you/failed" ? WaiMobileInk.danger : WaiMobileInk.waiting
        }
        if session.busy || session.phase == "running" { return WaiMobileInk.running }
        if session.unread { return WaiMobileInk.done }
        return nil
    }

    private func ticketStageLabel(_ raw: String) -> String {
        switch raw {
        case "needs_you/answer": return "等你回答"
        case "needs_you/blocked": return "受阻"
        case "needs_you/failed": return "失败"
        case "working": return "进行中"
        case "working/queued": return "排队中"
        case "idle": return "等后续"
        case "ended": return "已结束"
        default: return raw
        }
    }
}

private struct SessionRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(configuration.isPressed ? WaiMobileInk.rowPressed : .clear)
            )
    }
}
