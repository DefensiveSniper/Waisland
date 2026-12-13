import ActivityKit
import AppIntents
import SwiftUI
import WaiMobileCore
import WidgetKit

/// WAI 锁屏与灵动岛实时活动视图：零网络依赖，纯展示脱敏状态与 requiresAuthentication 快捷按钮。
struct WaiLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WaiActivityAttributes.self) { context in
            WaiLockScreenBanner(snapshot: context.state.snapshot)
                .activityBackgroundTint(WaiActivityInk.bannerBackground)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "waisland://inbox"))
        } dynamicIsland: { context in
            let snap = context.state.snapshot
            let tint = WaiActivityInk.color(for: snap.phase)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    WaiActivityPixelMascot(tint: tint, size: 26)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    expandedTrailing(snap, tint: tint)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snap.caption)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(snap.lockLine)
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.72))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if snap.quickAction != .none {
                        WaiQuickActionRow(action: snap.quickAction, compact: true)
                            .padding(.top, 4)
                    }
                }
            } compactLeading: {
                WaiActivityPixelMascot(tint: tint, size: 15)
                    .padding(.leading, 2)
            } compactTrailing: {
                compactTrailing(snap, tint: tint)
                    .padding(.trailing, 2)
            } minimal: {
                WaiActivityPixelMascot(tint: tint, size: 15)
            }
            .widgetURL(URL(string: "waisland://inbox"))
            .keylineTint(tint)
        }
    }

    @ViewBuilder
    private func expandedTrailing(_ snap: WaiLiveActivitySnapshot, tint: Color) -> some View {
        if snap.pendingCount > 0 {
            Text("\(snap.pendingCount) 待处理")
                .font(.caption2.weight(.bold))
                .foregroundStyle(WaiActivityInk.onAccent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(tint))
        } else if snap.phase == .running {
            Text(snap.startedAt, style: .timer)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
                .frame(maxWidth: 48, alignment: .trailing)
        } else {
            Image(systemName: snap.phase == .failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    @ViewBuilder
    private func compactTrailing(_ snap: WaiLiveActivitySnapshot, tint: Color) -> some View {
        if snap.pendingCount > 0 {
            Text("\(snap.pendingCount)")
                .font(.system(.caption2, design: .rounded).weight(.bold))
                .foregroundStyle(tint)
                .monospacedDigit()
        } else {
            Image(systemName: compactSymbol(for: snap.phase))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func compactSymbol(for phase: WaiLiveActivityPhase) -> String {
        switch phase {
        case .waitingApproval: return "hand.raised.fill"
        case .waitingInput: return "questionmark.circle.fill"
        case .waitingAttention: return "bell.badge.fill"
        case .running: return "waveform"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
}

private struct WaiLockScreenBanner: View {
    let snapshot: WaiLiveActivitySnapshot

    private var tint: Color { WaiActivityInk.color(for: snapshot.phase) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .frame(width: 38, height: 38)
                    WaiActivityPixelMascot(tint: tint, size: 22)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(snapshot.caption)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(statusTag)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(snapshot.phase == .running ? tint : WaiActivityInk.onAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(snapshot.phase == .running ? tint.opacity(0.20) : tint)
                            )
                    }
                    Text(snapshot.lockLine)
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.74))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if snapshot.pendingCount > 1 {
                    Text("\(snapshot.pendingCount)")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundStyle(WaiActivityInk.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(tint))
                } else if snapshot.phase == .running {
                    Text(snapshot.startedAt, style: .timer)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(tint)
                        .monospacedDigit()
                        .frame(maxWidth: 52, alignment: .trailing)
                }
            }

            if snapshot.quickAction != .none {
                WaiQuickActionRow(action: snapshot.quickAction, compact: false)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var statusTag: String {
        switch snapshot.phase {
        case .waitingApproval: return "待审批"
        case .waitingInput: return "等你答"
        case .waitingAttention: return "待处理"
        case .running: return "运行中"
        case .done: return "已完成"
        case .failed: return "异常"
        }
    }
}

private struct WaiQuickActionRow: View {
    let action: WaiLiveActivityQuickAction
    let compact: Bool

    var body: some View {
        switch action {
        case .none:
            EmptyView()

        case .approval(let id, let isResolving):
            if isResolving {
                resolvingPill
            } else {
                HStack(spacing: 8) {
                    Button(intent: WaiApprovalLiveIntent(approvalID: id, approve: false)) {
                        pillLabel("拒绝", fg: WaiActivityInk.denyText, bg: WaiActivityInk.denySurface)
                    }
                    .buttonStyle(.plain)

                    Button(intent: WaiApprovalLiveIntent(approvalID: id, approve: true)) {
                        pillLabel("允许", fg: WaiActivityInk.onAccent, bg: WaiActivityInk.done)
                    }
                    .buttonStyle(.plain)
                }
            }

        case .twoChoice(let requestId, let questionId, let optionA, let optionB):
            HStack(spacing: 8) {
                Button(intent: WaiQuickAnswerLiveIntent(requestID: requestId, questionID: questionId, answer: optionA)) {
                    pillLabel(optionA, fg: .white, bg: WaiActivityInk.cardSurface)
                }
                .buttonStyle(.plain)

                Button(intent: WaiQuickAnswerLiveIntent(requestID: requestId, questionID: questionId, answer: optionB)) {
                    pillLabel(optionB, fg: .white, bg: WaiActivityInk.running)
                }
                .buttonStyle(.plain)
            }

        case .wikiHeld(let id, let isResolving):
            if isResolving {
                resolvingPill
            } else {
                HStack(spacing: 8) {
                    Button(intent: WaiWikiHeldLiveIntent(heldID: id, approve: false)) {
                        pillLabel("不收录", fg: Color.white.opacity(0.84), bg: WaiActivityInk.cardSurface)
                    }
                    .buttonStyle(.plain)

                    Button(intent: WaiWikiHeldLiveIntent(heldID: id, approve: true)) {
                        pillLabel("收录", fg: WaiActivityInk.onAccent, bg: WaiActivityInk.done)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var resolvingPill: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.caption2.weight(.semibold))
            Text("等待 Mac 确认…")
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(Color.white.opacity(0.75))
        .frame(maxWidth: .infinity)
        .padding(.vertical, compact ? 6 : 8)
        .background(Capsule().fill(WaiActivityInk.cardSurface))
    }

    private func pillLabel(_ title: String, fg: Color, bg: Color) -> some View {
        Text(title)
            .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold, design: .rounded))
            .foregroundStyle(fg)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, compact ? 6 : 8)
            .background(Capsule().fill(bg))
    }
}

private enum WaiActivityInk {
    static let bannerBackground = Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255)
    static let cardSurface = Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255)
    static let running = Color(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255)
    static let waiting = Color(red: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255)
    static let done = Color(red: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255)
    static let danger = Color(red: 0xFF / 255, green: 0x5F / 255, blue: 0x57 / 255)
    static let onAccent = Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255)
    static let denySurface = danger.opacity(0.22)
    static let denyText = Color(red: 0xFF / 255, green: 0x83 / 255, blue: 0x7D / 255)

    static func color(for phase: WaiLiveActivityPhase) -> Color {
        switch phase {
        case .waitingApproval, .waitingInput, .waitingAttention: return waiting
        case .running: return running
        case .done: return done
        case .failed: return danger
        }
    }
}

private struct WaiActivityPixelMascot: View {
    let tint: Color
    let size: CGFloat

    private static let art = [
        ".@....@.",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".##..##.",
        "..#..#..",
    ]

    var body: some View {
        Canvas { ctx, canvasSize in
            let cell = min(canvasSize.width / 8, canvasSize.height / 8)
            let ox = (canvasSize.width - cell * 8) / 2
            let oy = (canvasSize.height - cell * 8) / 2
            for (r, row) in Self.art.enumerated() {
                for (c, ch) in row.enumerated() where ch == "#" || ch == "@" {
                    let rect = CGRect(x: ox + CGFloat(c) * cell, y: oy + CGFloat(r) * cell, width: cell, height: cell)
                    ctx.fill(Path(rect), with: .color(ch == "@" ? Color.white : tint))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
