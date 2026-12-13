import SwiftUI
import WaiMobileCore

/// 首页标题旁的连接状态胶囊：点按弹出连接详情（中转、上次同步、重新连接）。
struct ConnectionStatusPill: View {
    @Bindable var model: MobileBridgeModel
    let openPairing: () -> Void
    @State private var showDetail = false

    var body: some View {
        Button {
            showDetail = true
        } label: {
            HStack(spacing: 6) {
                ConnectionStatusDot(model: model)
                Text(model.statusLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $showDetail, arrowEdge: .top) {
            ConnectionDetailPanel(model: model) {
                showDetail = false
                openPairing()
            }
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// 连接详情小面板：状态说明、中转主机、上次同步时间与重新连接。
private struct ConnectionDetailPanel: View {
    @Bindable var model: MobileBridgeModel
    let openPairing: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ConnectionStatusDot(model: model)
                Text(model.statusLabel)
                    .font(.headline)
                    .foregroundStyle(WaiMobileInk.primaryText)
            }
            Text(stateDetail)
                .font(.footnote)
                .foregroundStyle(WaiMobileInk.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            if let profile = model.profile {
                VStack(spacing: 10) {
                    detailRow("中转", value: Self.host(of: profile.relayURL))
                    detailRow("上次同步") { lastSyncText }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WaiMobileInk.surface))

                Button {
                    model.reconnectIfPaired()
                } label: {
                    HStack(spacing: 6) {
                        if model.isConnecting {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.isConnecting ? "正在重新连接" : "重新连接")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(WaiMobileInk.onAccent)
                .background(Capsule().fill(WaiMobileInk.running))
                .opacity(model.isConnecting ? 0.5 : 1)
                .disabled(model.isConnecting)
            } else {
                Button("前往配对", action: openPairing)
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .buttonStyle(.plain)
                    .foregroundStyle(WaiMobileInk.onAccent)
                    .background(Capsule().fill(WaiMobileInk.running))
            }
        }
        .padding(18)
        .frame(width: 280)
    }

    private var stateDetail: String {
        guard model.isPaired else { return "还没有配对 Mac。配对后可以在手机上审批、回答提问和查看会话。" }
        switch model.connectionState {
        case .live(true): return "已连上中转，Mac 端在线，新事项会实时同步到手机。"
        case .live(false): return "已连上中转，但 Mac 端不在线。Mac 上线后会自动同步。"
        case .connecting: return "正在连接中转服务器。"
        case .pairing: return "正在和 Mac 配对。"
        case .handshaking: return "已连上中转，正在和 Mac 协商加密密钥。"
        case .disconnected: return "已和中转断开。点下面的按钮重新连接。"
        }
    }

    // 相对时间按 30 秒刷新，面板开着时「刚刚」会自然变成「1 分钟前」
    @ViewBuilder
    private var lastSyncText: some View {
        if let date = model.lastEventAt {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(Self.relative(date, now: context.date))
            }
        } else {
            Text("还没有同步")
        }
    }

    private func detailRow(_ title: String, value: String) -> some View {
        detailRow(title) { Text(value) }
    }

    private func detailRow(_ title: String, @ViewBuilder value: () -> some View) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(WaiMobileInk.tertiaryText)
            Spacer(minLength: 12)
            value()
                .foregroundStyle(WaiMobileInk.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.footnote)
    }

    private static func host(of relayURL: String) -> String {
        URL(string: relayURL)?.host() ?? relayURL
    }

    private static func relative(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "刚刚" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

/// 连接状态圆点：在线带同色光晕，连接中呼吸，其余静止。
struct ConnectionStatusDot: View {
    @Bindable var model: MobileBridgeModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // 呼吸用 TimelineView 驱动且非连接中即暂停，避免 repeatForever 常驻整树重绘
    var body: some View {
        let breathing = model.isConnecting && !reduceMotion
        TimelineView(.animation(paused: !breathing)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 2 * .pi / 1.6
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .opacity(breathing ? 0.4 + 0.6 * (sin(phase) + 1) / 2 : 1)
                .shadow(color: model.isIslandOnline ? color.opacity(0.8) : .clear, radius: 3)
        }
    }

    private var color: Color {
        guard model.isPaired else { return WaiMobileInk.mute }
        switch model.connectionState {
        case .live(true): return WaiMobileInk.done
        case .live(false): return WaiMobileInk.waiting
        case .connecting, .handshaking, .pairing: return WaiMobileInk.running
        case .disconnected: return WaiMobileInk.mute
        }
    }
}
