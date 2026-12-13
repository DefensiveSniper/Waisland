import SwiftUI
import AppKit

// MARK: - 设置 ▸ 任务 ▸ 后台会话

/// 后台处理各自跑出的会话(SkySight 的观察、自进化、其他自动化),按日期分组,一次先列 20 条,
/// 底部「再显示 20 条」往下加。点一行在弹窗里看完整过程。岛上的会话不在这里,桌面端能搜。
///
/// 浅扫只读每个文件的首行(够排序与分组),标题和模型按显示出来的那些行再补,几百条也不卡。
struct BackgroundSessionsSection: View {
    let onOpen: (SessionSummary) -> Void
    @State private var sessions: [SessionSummary] = []
    @State private var loading = true
    @State private var shown = Self.page

    private static let page = 20

    var body: some View {
        JobsSettingsCard {
            HStack(spacing: 8) {
                Text(loading ? "后台会话" : "后台会话 \(sessions.count)")
                Spacer()
                Button { reload() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13)).imageScale(.medium)
                }
                    .buttonStyle(JobGhostButtonStyle())
                    .waiTooltip("刷新")
                Button("打开数据目录") { NSWorkspace.shared.open(SessionStore.sessionsRoot) }
                    .buttonStyle(FieldButtonStyle())
                    .fontWeight(.regular)
            }
        } content: {
            if loading {
                SkeletonRows(count: 4, rowHeight: 36, horizontalPadding: 0)
                    .padding(12)
            } else if sessions.isEmpty {
                Text("还没有后台会话。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            } else {
                let days = Self.days(Array(sessions.prefix(shown)))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(days) { day in
                        Text(day.title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, day.id == days.first?.id ? 0 : 10)
                            .padding(.bottom, 2)
                        ForEach(day.sessions) { session in
                            BackgroundSessionRow(session: session) { onOpen(session) }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                Rectangle()
                    .fill(SettingsInk.hairline)
                    .frame(height: 1)
                    .padding(.leading, 12)

                HStack {
                    Text("已显示 \(min(shown, sessions.count)) 条，共 \(sessions.count) 条")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if shown < sessions.count {
                        Button("再显示 \(min(Self.page, sessions.count - shown)) 条") {
                            shown += Self.page
                            enrichShown()
                        }
                        .buttonStyle(FieldButtonStyle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
        }
        .onAppear { if sessions.isEmpty { reload() } }
    }

    struct Day: Identifiable {
        let id: String
        let title: String
        let sessions: [SessionSummary]
    }

    /// 按最后活动的那一天分组:今天、昨天,更早的写几月几日(不是今年的带年份)
    static func days(_ list: [SessionSummary], now: Date = Date(), calendar: Calendar = .current) -> [Day] {
        var out: [Day] = []
        for session in list {
            let start = calendar.startOfDay(for: session.lastActivityAt)
            let id = HomeDigest.dayString(start, calendar: calendar)
            if out.last?.id == id {
                out[out.count - 1] = Day(id: id, title: out[out.count - 1].title,
                                         sessions: out[out.count - 1].sessions + [session])
            } else {
                out.append(Day(id: id, title: dayTitle(start, now: now, calendar: calendar), sessions: [session]))
            }
        }
        return out
    }

    static func dayTitle(_ day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "昨天" }
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        let thisYear = calendar.component(.year, from: now)
        let md = "\(parts.month ?? 0)月\(parts.day ?? 0)日"
        return parts.year == thisYear ? md : "\(parts.year ?? 0)年" + md
    }

    /// 后台扫描会话目录(大量文件 IO,不能卡界面),只留不是岛上开的、也不是子智能体的
    private func reload() {
        loading = true
        Task.detached(priority: .userInitiated) {
            let list = SessionStore.listMeta().filter { !$0.isFromIsland && !$0.isSubagent }
            await MainActor.run {
                sessions = list
                shown = Self.page
                loading = false
                enrichShown()
            }
        }
    }

    /// 只给显示出来的行补标题与模型(浅扫时没读)
    private func enrichShown() {
        let pending = sessions.prefix(shown).filter { !$0.enriched }
        guard !pending.isEmpty else { return }
        Task {
            let filled = await Task.detached(priority: .userInitiated) { () -> [SessionSummary] in
                let titles = ThreadTitleStore.titles()
                return pending.map { SessionStore.enrich($0, threadTitles: titles) }
            }.value
            // id 来自文件内容而非文件名,撞了宁可丢一条也别崩
            var byID = Dictionary(filled.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard !byID.isEmpty else { return }
            sessions = sessions.map { byID.removeValue(forKey: $0.id) ?? $0 }
        }
    }
}

/// 后台会话出自哪一类处理:定时任务的运行按来源认,其余按落档目录分(见 `SessionStore.backgroundSessionRoots`)
enum BackgroundSessionKind {
    case job, skysight, evolve, other

    init(_ session: SessionSummary) {
        let path = session.fileURL.path
        if session.isJobRun { self = .job }
        else if path.hasPrefix(AppPaths.skysightRoot.path + "/") { self = .skysight }
        else if path.hasPrefix(EvolveStore.root.path + "/") { self = .evolve }
        else { self = .other }
    }

    var label: String {
        switch self {
        case .job: return "定时任务"
        case .skysight: return "SkySight"
        case .evolve: return "自进化"
        case .other: return "后台"
        }
    }

    var symbol: String {
        switch self {
        case .job: return "clock"
        case .skysight: return "eye"
        case .evolve: return "brain"
        case .other: return "terminal"
        }
    }
}

/// 一行后台会话:类别图标、标题,下面写类别与几点、用的模型、大小;悬停出现「查看」。
private struct BackgroundSessionRow: View {
    let session: SessionSummary
    let onOpen: () -> Void
    @State private var hovering = false

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var detail: String {
        let kind = BackgroundSessionKind(session)
        let size = ByteCountFormatter.string(fromByteCount: Int64(session.fileSize), countStyle: .file)
        let time = Self.time.string(from: session.lastActivityAt)
        let use = session.model.isEmpty ? "\(time)，\(size)" : "\(time) 用 \(session.model)，\(size)"
        return kind.label + "　" + use
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: BackgroundSessionKind(session).symbol)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).lineLimit(1)
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    Text("查看")
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .opacity(hovering ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: hovering)
            }
            .frame(height: 40)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.05 : 0)))
            .padding(.horizontal, -6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - 放大查看(sheet)

/// 后台会话的完整过程:消息与内联图片,只读
struct BackgroundSessionSheet: View {
    let session: SessionSummary
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [SessionMessage] = []
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(session.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            // 会话正文:user 右对齐、assistant 左对齐,图片内联渲染
            if loading {
                SkeletonChat(rounds: 3)
                    .padding(20)
                Spacer(minLength: 0)
            } else if messages.isEmpty {
                Spacer()
                Text("这条会话没有可显示的消息").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(messages) { TranscriptRow(message: $0) }
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 580, height: 640)
        .onAppear {
            let url = session.fileURL
            Task.detached(priority: .userInitiated) {
                let parsed = SessionStore.transcript(of: url)
                await MainActor.run {
                    messages = parsed
                    loading = false
                }
            }
        }
    }
}

/// 详情视图里的一条消息气泡(只读;assistant 渲染 Markdown,图片可点开)。
private struct TranscriptRow: View {
    let message: SessionMessage

    private var isUser: Bool { message.role == .user }

    var body: some View {
        HStack(alignment: .top) {
            if isUser { Spacer(minLength: 60) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                if !message.text.isEmpty {
                    Group {
                        if isUser {
                            Text(message.text)
                                .font(.system(size: 12.5))
                                .textSelection(.enabled)
                        } else {
                            MarkdownTextView(tail: message.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(isUser ? Color.accentColor.opacity(0.22)
                                       : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                ForEach(message.imagePaths, id: \.self) { path in
                    TranscriptImage(path: path)
                }
            }
            if !isUser { Spacer(minLength: 60) }
        }
    }
}

/// 会话里的图片缩略(文件可能已被清理 —— 缺失时显示占位)。点击在预览中打开。
private struct TranscriptImage: View {
    let path: String

    var body: some View {
        if let image = ImageCache.image(atPath: path) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 240, maxHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        } else {
            Label((path as NSString).lastPathComponent, systemImage: "photo")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}
