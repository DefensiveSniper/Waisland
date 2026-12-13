import AppKit
import Combine
import SwiftUI

/// 首页时间线里画成卡片的条目:每日回顾、自进化跑完当天「关于你」的变化、没跑成的定时任务。
/// 整张卡可点(打开右侧面板),悬停时底色提亮一档、描边加深,指针变小手。

// MARK: - 卡片外壳

struct TimelineCard<Content: View>: View {
    /// 整张卡染这个色(报错卡用红);nil 是普通的浅白底
    var tint: Color? = nil
    let action: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovering = false

    static var cornerRadius: CGFloat { 12 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(tint.map { $0.opacity(hovering ? 0.1 : 0.07) }
            ?? Color.white.opacity(hovering ? 0.075 : 0.045)))
        .overlay(shape.strokeBorder(tint.map { $0.opacity(hovering ? 0.42 : 0.3) }
            ?? Color.white.opacity(hovering ? 0.14 : 0.08)))
        .contentShape(shape)
        .onTapGesture(perform: action)
        .onHover { if !$0 || !HomeScrollActivity.isScrolling { hovering = $0 } }
        .handCursor()
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private extension View {
    @ViewBuilder func handCursor() -> some View {
        if #available(macOS 15.0, *) {
            self.pointerStyle(.link)
        } else {
            self
        }
    }
}

/// 卡片标题那一行的高度:时间线左边的时刻与圆点对齐到这一行
enum TimelineCardMetrics {
    static let headerHeight: CGFloat = 20
    static let insetTop: CGFloat = 12
}

// MARK: - 每日回顾

/// 回顾卡片:标题与总时长(或「重新写」),两行叙事,按分类着色的时间条与图例。
/// 叙事没写成的日子换成一句说明、时间条和「看了什么」的头两条,标题右边是「重新写」。
struct ReviewTimelineCard: View {
    let title: String
    let review: DailyReviewSummary
    let open: () -> Void
    /// 叙事写成后重读首页数据
    let refresh: () async -> Void

    var body: some View {
        TimelineCard(action: open) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DeskInk.primary)
                Spacer(minLength: 8)
                if review.narrative != nil {
                    if review.totalMinutes > 0 {
                        Text("共 " + DailyReviewSummary.duration(review.totalMinutes))
                            .font(.system(size: 11))
                            .foregroundStyle(DeskInk.secondary)
                    }
                } else {
                    ReviewRedoTrailing(day: review.day, refresh: refresh)
                }
            }
            .frame(height: TimelineCardMetrics.headerHeight)
            if let narrative = review.narrative {
                Text(narrative)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineSpacing(4)
                    .lineLimit(2)
                    .padding(.top, 5)
            } else {
                ReviewMissingSubtitle(day: review.day)
            }
            if !review.shares.isEmpty {
                ShareBar(shares: review.shares)
                    .padding(.top, 10)
                ShareLegend(shares: review.shares)
                    .padding(.top, 6)
            }
            if review.narrative == nil, !review.seen.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(review.seen.enumerated()), id: \.offset) { _, item in
                        (Text(item.time + "　").monospacedDigit().foregroundColor(DeskInk.secondary)
                            + Text(item.text).foregroundColor(Color.white.opacity(0.68)))
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.top, 10)
            }
        }
    }
}

private struct ReviewRedoTrailing: View {
    let day: String
    let refresh: () async -> Void
    @ObservedObject private var redo = DailyReviewRedo.shared

    var body: some View {
        if redo.running.contains(day) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在重写…")
                    .font(.system(size: 11))
                    .foregroundStyle(DeskInk.secondary)
            }
        } else if DailyEntry(id: day, path: "", timelineOnly: true).canRedo {
            RedoButton { redo.run(day, then: refresh) }
        }
    }
}

private struct ReviewMissingSubtitle: View {
    let day: String
    @ObservedObject private var redo = DailyReviewRedo.shared

    var body: some View {
        Text(redo.failed.contains(day) ? "这次也没写成，只记下了时间轴" : "这天没写成叙事，只记下了时间轴")
            .font(.system(size: 11.5))
            .foregroundStyle(DeskInk.secondary)
            .padding(.top, 3)
    }
}

/// 「重新写」:小按钮,悬停提亮;点它只重写,不触发卡片的打开
private struct RedoButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                Text("重新写")
                    .font(.system(size: 11.5))
            }
            .foregroundStyle(Color.white.opacity(0.88))
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(hovering ? 0.16 : 0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// 重写回顾叙事的进度,按天记;卡片随首页每秒重算,状态放在这里不随视图重建丢失
@MainActor
final class DailyReviewRedo: ObservableObject {
    static let shared = DailyReviewRedo()
    @Published private(set) var running: Set<String> = []
    /// 上一次重写没写成的日子
    @Published private(set) var failed: Set<String> = []

    func run(_ day: String, then refresh: @escaping () async -> Void) {
        guard !running.contains(day) else { return }
        running.insert(day)
        failed.remove(day)
        DailyRedo.run(day) { [weak self] ok, _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ok {
                    await refresh()
                    self.running.remove(day)
                } else {
                    self.failed.insert(day)
                    self.running.remove(day)
                    await refresh()
                }
            }
        }
    }
}

/// 时间条:按分类时长分段着色,段间留 2pt 缝
private struct ShareBar: View {
    let shares: [DailyReviewSummary.Share]

    var body: some View {
        GeometryReader { geo in
            let total = max(1, shares.map(\.minutes).reduce(0, +))
            let gaps = CGFloat(max(0, shares.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(shares, id: \.name) { share in
                    Rectangle()
                        .fill(ReviewPalette.color(share.name))
                        .frame(width: max(2, (geo.size.width - gaps) * CGFloat(share.minutes) / CGFloat(total)))
                }
            }
        }
        .frame(height: 6)
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
    }
}

private struct ShareLegend: View {
    let shares: [DailyReviewSummary.Share]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(shares, id: \.name) { share in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(ReviewPalette.color(share.name))
                        .frame(width: 7, height: 7)
                    Text(share.name + " " + DailyReviewSummary.duration(share.minutes))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
        }
    }
}

enum ReviewPalette {
    static func color(_ name: String) -> Color {
        switch name {
        case "开发": return Color(red: 0.29, green: 0.56, blue: 0.89)
        case "浏览": return Color(red: 0.25, green: 0.69, blue: 0.56)
        case "沟通": return Color(red: 0.85, green: 0.64, blue: 0.25)
        case "写作/笔记": return Color(red: 0.85, green: 0.47, blue: 0.31)
        case "观看/收听": return Color(red: 0.79, green: 0.40, blue: 0.54)
        default: return Color.white.opacity(0.25)
        }
    }
}

// MARK: - 没跑成的定时任务

/// 定时任务的报错卡:红底红边,标题行右边是「重试」;下面一行红字说没跑成的原因,再下面一行是报错原文(悬停看全文)。
/// 点重试:卡片像「等你处理」里收录的条目一样被抽出来、飞进侧边栏的主会话(任务就在主会话上重跑),
/// 原位让出来,下面的条目弹性补位。
struct FailureTimelineCard: View {
    let title: String
    let failure: TimelineEntry.Failure
    /// 卡上那句的开头:定时任务「没跑成」,记忆固结「没整理完」
    var verb = "没跑成"
    /// 这张卡在离场特效里的键(同一任务每次运行各不相同)
    let key: String
    /// 是这条任务最近一次运行、主会话也没排着它:能重试
    let canRetry: Bool
    let open: () -> Void
    let retry: () -> Void
    private final class FrameBox: @unchecked Sendable { var rect: CGRect = .zero }

    @State private var vanishing = false
    @State private var frameBox = FrameBox()

    var body: some View {
        let base = card(retryButton: canRetry)
            .opacity(vanishing ? 0 : 1)
            .allowsHitTesting(!vanishing)
            .onReceive(HomeExitEffects.shared.retryRequests) { if $0 == key, canRetry { handOff() } }
        if canRetry {
            base
                .onAppear { vanishing = HomeExitEffects.shared.vanishing.contains(key) }
                .onReceive(HomeExitEffects.shared.$vanishing.map { $0.contains(key) }.removeDuplicates()) {
                    vanishing = $0
                }
                .onDesktopRootFrameChange {
                    frameBox.rect = $0
                }
        } else {
            base
        }
    }

    private func card(retryButton: Bool) -> some View {
        TimelineCard(tint: HomeInk.danger, action: open) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HomeInk.danger)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DeskInk.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if retryButton { RetryButton(action: handOff) }
            }
            .frame(height: TimelineCardMetrics.headerHeight)
            Text(failure.reason.map { verb + "：" + $0 } ?? verb)
                .font(.system(size: 12.5))
                .foregroundStyle(HomeInk.dangerText)
                .lineLimit(2)
                .padding(.top, 4)
                .padding(.leading, 22)
            Text(failure.shown)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.42))
                .lineLimit(1)
                .truncationMode(.tail)
                .waiTooltip(failure.raw)
                .padding(.top, 3)
                .padding(.leading, 22)
        }
    }

    /// 截一张卡的样子交给特效层飞向主会话,原位隐身;稍后从时间线里拿掉,再真正重跑
    private func handOff() {
        let effects = HomeExitEffects.shared
        guard !effects.vanishing.contains(key) else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        // 截图垫上窗口底色:卡片本身是半透明的红,飞在别的内容上要看得出是一张卡
        let face = card(retryButton: true)
            .background(DeskInk.window, in: RoundedRectangle(cornerRadius: TimelineCard<EmptyView>.cornerRadius,
                                                             style: .continuous))
        let rect = frameBox.rect
        if rect.width > 1, let image = HomeExitEffects.snapshot(face, size: rect.size, scale: scale) {
            effects.absorb(image, scale: scale, frame: rect)
        }
        effects.handOff(key, hold: HomeExitEffects.absorbHold, perform: retry)
    }
}

/// 报错卡上的「重试」:红底小按钮,悬停提亮;点它只重试,不触发卡片的打开
private struct RetryButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                Text("重试")
                    .font(.system(size: 11.5))
            }
            .foregroundStyle(HomeInk.dangerText)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(HomeInk.danger.opacity(hovering ? 0.28 : 0.18)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: - 关于你的变化

/// 知识库投稿卡:相邻的投稿合成一张。卡头一句汇总,下面列最近几份(新的在上,带状态点和时刻),
/// 点一份在右侧看那一份;点卡片别处打开投稿总览。
struct WikiBatchTimelineCard: View {
    let entry: TimelineEntry
    let open: (TimelineEntry) -> Void

    static let maxRows = 4

    var body: some View {
        let rows = entry.batch ?? []
        TimelineCard(action: { open(entry) }) {
            HStack(spacing: 9) {
                Image(systemName: "books.vertical")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WaiInk.done)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(WaiInk.done.opacity(0.14)))
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DeskInk.primary)
            }
            .frame(height: TimelineCardMetrics.headerHeight)
            if let summary = entry.detail, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeskInk.secondary)
                    .padding(.leading, 29)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows.prefix(Self.maxRows)) { row in
                    WikiBatchRow(row: row).deskTapRow { open(row) }
                }
            }
            .padding(.top, 6)
            if rows.count > Self.maxRows {
                Text("还有 \(rows.count - Self.maxRows) 份")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeskInk.secondary)
                    .padding(.leading, 17)
                    .padding(.top, 2)
            }
        }
        // 卡片一出现就把投稿缓存读好,点开时不用等
        .onAppear { WikiSubmissionStore.shared.ensureLoaded() }
    }
}

/// 投稿卡里的一份:状态点(收进绿、没纳入灰、处理中蓝色呼吸、这次没成功红),一句话,下面是时刻
private struct WikiBatchRow: View {
    let row: TimelineEntry

    var body: some View {
        let status = WikiEventText.cardLineStatus(row.title)
        let quiet = status == .declined || status == .withdrawn
        HStack(alignment: .top, spacing: 10) {
            Group {
                if status == .processing {
                    StatusPulseDot(color: WaiInk.running, size: 7)
                } else {
                    Circle().fill(Self.color(status)).frame(width: 7, height: 7)
                }
            }
            .frame(width: 7, height: 17)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(quiet ? DeskInk.secondary : DeskInk.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let time = row.time {
                    Text(HomeClock.time(time))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.4))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private static func color(_ status: WikiEventText.CardLineStatus) -> Color {
        switch status {
        case .processing: return WaiInk.running
        case .failed: return Color(red: 0xF2 / 255, green: 0x5C / 255, blue: 0x54 / 255)
        case .held: return WaiInk.waiting
        case .merged: return WaiInk.done
        case .declined, .withdrawn: return .white.opacity(0.3)
        }
    }
}

/// 自进化跑完当天「关于你」的变化:加号是新记住,波浪号是改了说法(旧说法划掉),减号是忘掉。
/// 最多列四条,多出来的说一句还有几条。
struct ProfileChangesTimelineCard: View {
    let title: String
    let changes: [ProfileChanges.Line]
    let open: () -> Void

    static let maxLines = 4

    var body: some View {
        TimelineCard(action: open) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DeskInk.primary)
                .frame(height: TimelineCardMetrics.headerHeight)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(changes.prefix(Self.maxLines).enumerated()), id: \.offset) { _, change in
                    line(change)
                }
                if changes.count > Self.maxLines {
                    Text("还有 \(changes.count - Self.maxLines) 条变化")
                        .font(.system(size: 11))
                        .foregroundStyle(DeskInk.secondary)
                        .padding(.leading, 20)
                }
            }
            .padding(.top, 5)
        }
    }

    private func line(_ change: ProfileChanges.Line) -> some View {
        let (mark, color): (String, Color) = {
            switch change.op {
            case .added: return ("+", Color(red: 0.25, green: 0.75, blue: 0.5))
            case .updated: return ("~", Color(red: 0.85, green: 0.64, blue: 0.25))
            case .removed: return ("−", Color(red: 0.88, green: 0.45, blue: 0.42))
            }
        }()
        let text: Text = {
            switch change.op {
            case .added:
                return Text(change.value).foregroundColor(Color.white.opacity(0.8))
            case .updated:
                guard let previous = change.previous, !previous.isEmpty, previous != change.value else {
                    return Text(change.value).foregroundColor(Color.white.opacity(0.8))
                }
                return Text(previous).strikethrough().foregroundColor(Color.white.opacity(0.38))
                    + Text("　") + Text(change.value).foregroundColor(Color.white.opacity(0.8))
            case .removed:
                return Text(change.value).strikethrough().foregroundColor(Color.white.opacity(0.45))
            }
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(mark)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .frame(width: 12, alignment: .center)
            text
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}
