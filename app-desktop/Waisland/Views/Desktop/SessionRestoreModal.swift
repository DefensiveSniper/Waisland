import SwiftUI

/// 桌面端「恢复历史会话」:主窗口正中的弹窗。左边搜索与列表,右边是选中那段的概况与最近几轮,
/// 看过再恢复。键盘:上下换一段,回车恢复,Esc 关闭;点弹窗外面也关闭。
/// 列表数据与恢复动作沿用 `SurfaceState` 的会话选择器(`sessions` / `resumeSession`)。
struct SessionRestoreModal: View {
    @ObservedObject var surface: SurfaceState
    let navigation: DesktopNavigation
    @State private var query = ""
    @State private var selectedID: String?
    @State private var previews: [String: [Exchange]] = [:]
    @FocusState private var searchFocused: Bool

    struct Exchange: Hashable {
        let isUser: Bool
        let text: String
        let attributed: AttributedString?
    }

    private static let size = CGSize(width: 780, height: 500)

    var body: some View {
        let filteredSessions = filtered
        let selectedSession = filteredSessions.first { $0.id == selectedID } ?? filteredSessions.first
        let now = Date()
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.42)
                    .contentShape(Rectangle())
                    .onTapGesture { surface.closeSessionPicker() }
                HStack(spacing: 0) {
                    listPane(filtered: filteredSessions, selected: selectedSession, now: now)
                        .frame(width: 290)
                    Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
                    previewPane(selected: selectedSession, now: now)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: min(Self.size.width, geo.size.width - 64),
                       height: min(Self.size.height, geo.size.height - 64))
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(white: 0.14)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.1)))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 30, y: 12)
            }
        }
        .onAppear { searchFocused = true }
        .onExitCommand { surface.closeSessionPicker() }
        .onChange(of: surface.sessions.map(\.id)) { _, _ in keepSelection() }
        .onChange(of: query) { _, _ in keepSelection() }
    }

    // MARK: - 列表

    private var filtered: [SessionSummary] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return surface.sessions }
        return surface.sessions.filter { s in
            let haystack = (s.title + " " + Self.place(of: s.cwd) + " " + s.model).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    private func listPane(filtered: [SessionSummary], selected: SessionSummary?, now: Date) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.4))
                TextField("搜索标题、目录或模型", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .onSubmit { restore(selected) }
                    .onKeyPress(.downArrow) { step(1); return .handled }
                    .onKeyPress(.upArrow) { step(-1); return .handled }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            Rectangle().fill(.white.opacity(0.07)).frame(height: 1)
            if surface.sessionsLoading {
                // 骨架:与列表行同高同形,点不了也滚不动
                SkeletonRows(count: 9, leading: .dot, rowHeight: 46, horizontalPadding: 14)
                    .padding(.top, 6)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .clipped()
            } else if filtered.isEmpty {
                hint(query.isEmpty ? "还没有可以恢复的会话" : "没有找到相关的会话")
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 1) {
                            ForEach(filtered) { session in
                                SessionRestoreRow(
                                    session: session,
                                    isSelected: session.id == selected?.id,
                                    unread: isUnread(session),
                                    whenText: Self.when(session.lastActivityAt, now: now),
                                    onSelect: { selectedID = session.id },
                                    onRestore: { restore(session) }
                                )
                                .id(session.id)
                            }
                        }
                        .padding(6)
                    }
                    .scrollIndicators(.automatic)
                    .onChange(of: selectedID) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id)
                    }
                }
                Text("共 \(filtered.count) 段")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.38))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(height: 30)
                    .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }
            }
        }
    }

    // MARK: - 预览

    @ViewBuilder private func previewPane(selected: SessionSummary?, now: Date) -> some View {
        if surface.sessionsLoading {
            // 列表还在读:右边也用骨架摆出标题、概况与两轮对话
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    SkeletonBar(fraction: 0.6, height: 15)
                    SkeletonBar(fraction: 0.85, height: 9)
                }
                SkeletonBar(width: 48, height: 9)
                    .padding(.top, 22)
                    .padding(.bottom, 12)
                SkeletonChat()
                Spacer(minLength: 0)
            }
            .padding(EdgeInsets(top: 22, leading: 22, bottom: 16, trailing: 20))
            .shimmering()   // 整栏一道光,里面的对话骨架不再另扫
        } else if let s = selected {
            VStack(alignment: .leading, spacing: 0) {
                Text(s.title.isEmpty ? "（无标题会话）" : s.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.summary(of: s, now: now))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                Text("最近聊到")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.38))
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                exchanges(of: s)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer()
                    RestoreButton(title: surface.center.liveSession(forThread: s.id) == nil ? "恢复这段会话" : "切到这段会话") {
                        restore(s)
                    }
                }
                .padding(.top, 12)
            }
            .padding(EdgeInsets(top: 20, leading: 22, bottom: 16, trailing: 20))
            .task(id: s.id) { await loadPreview(s) }
        } else {
            Color.clear
        }
    }

    @ViewBuilder private func exchanges(of s: SessionSummary) -> some View {
        if let lines = previews[s.id] {
            if lines.isEmpty {
                Text("这段会话里没有可预览的对话")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.4))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        if line.isUser {
                            Text(line.text)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(3)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(.white.opacity(0.08)))
                                .frame(maxWidth: 360, alignment: .trailing)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        } else {
                            Text(line.attributed ?? AttributedString(line.text))
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.74))
                                .lineSpacing(3)
                                .lineLimit(5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .clipped()
            }
        } else {
            SkeletonChat()
        }
    }

    private func loadPreview(_ s: SessionSummary) async {
        guard previews[s.id] == nil else { return }
        let url = s.fileURL
        let worker = Task.detached(priority: .userInitiated) { () -> [Exchange]? in
            guard !Task.isCancelled else { return nil }
            let raw = SessionStore.recentExchanges(of: url)
            var out: [Exchange] = []
            out.reserveCapacity(raw.count)
            for item in raw {
                if Task.isCancelled { return nil }
                let text = String(item.text.prefix(600))
                let isUser = item.role == .user
                let rendered = isUser ? nil : Self.inlineMarkdown(text)
                out.append(Exchange(isUser: isUser, text: text, attributed: rendered))
            }
            return out
        }
        let lines = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, let lines else { return }
        previews[s.id] = lines
    }

    // MARK: - 动作

    private func step(_ delta: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let current = list.firstIndex { $0.id == selectedID } ?? 0
        selectedID = list[min(max(current + delta, 0), list.count - 1)].id
    }

    /// 列表变了(加载完、改了搜索词):原来选中的不在了就落到第一段
    private func keepSelection() {
        let list = filtered
        if let id = selectedID, list.contains(where: { $0.id == id }) { return }
        selectedID = list.first?.id
    }

    private func restore(_ s: SessionSummary?) {
        guard let s else { return }
        navigation.page = .session
        surface.resumeSession(s)
    }

    private func isUnread(_ s: SessionSummary) -> Bool {
        guard surface.selectedChat.threadID != s.id else { return false }
        return SessionReadMarks.isUnread(id: s.id, lastActivity: s.lastActivityAt)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.45))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 文案

    /// 列表行上的时刻:今天写「今天 12:47」,其余同会话区的写法
    static func when(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? "今天 " + TranscriptTime.stamp(date, now: now)
            : TranscriptTime.stamp(date, now: now)
    }

    /// 「今天 12:47 开始，13:05 最后一次说话，用 gpt-6-luna，在主目录，记录 22.7 MB」
    static func summary(of s: SessionSummary, now: Date = Date()) -> String {
        var parts = [when(s.startedAt, now: now) + " 开始"]
        if s.lastActivityAt.timeIntervalSince(s.startedAt) >= 60 {
            let sameDay = Calendar.current.isDate(s.lastActivityAt, inSameDayAs: s.startedAt)
            parts.append((sameDay ? TranscriptTime.stamp(s.lastActivityAt, now: s.lastActivityAt)
                                  : when(s.lastActivityAt, now: now)) + " 最后一次说话")
        }
        if !s.model.isEmpty { parts.append("用 " + s.model) }
        parts.append("在" + place(of: s.cwd))
        parts.append("记录 " + ByteCountFormatter.string(fromByteCount: Int64(s.fileSize), countStyle: .file))
        return parts.joined(separator: "，")
    }

    /// 工作目录的叫法:主目录(或没记)写「主目录」,其余取最后一级
    static func place(of cwd: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard !cwd.isEmpty, cwd != home, cwd != home + "/" else { return "主目录" }
        return " " + (cwd as NSString).lastPathComponent
    }

    nonisolated static func inlineMarkdown(_ text: String) -> AttributedString {
        let cleaned = AssistantTextSanitizer.displayText(text)
        return (try? AttributedString(markdown: cleaned, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(cleaned)
    }
}

/// 隔离行级悬停状态，避免指针移过列表时触发整窗过滤与右侧预览重算。
private struct SessionRestoreRow: View {
    let session: SessionSummary
    let isSelected: Bool
    let unread: Bool
    let whenText: String
    let onSelect: () -> Void
    let onRestore: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.blue)
                .frame(width: 6, height: 6)
                .opacity(unread ? 1 : 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title.isEmpty ? "（无标题会话）" : session.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Text(whenText)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.white.opacity(isSelected ? 0.09 : hovering ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onSelect)
        .simultaneousGesture(TapGesture(count: 2).onEnded(onRestore))
    }
}

/// 弹窗右下角的恢复按钮:浅底深字,悬停提亮,按下压暗
private struct RestoreButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(white: 0.1))
                .padding(.horizontal, 14)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            label
                .background(shape.fill(Color(white: phase.hovering ? 1 : 0.9))
                    .overlay(shape.fill(phase.pressed ? ButtonInk.solidPress : .clear)))
                .animation(.easeOut(duration: 0.12), value: phase.hovering)
        })
    }
}
