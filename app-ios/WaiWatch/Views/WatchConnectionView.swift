import SwiftUI
import WaiMobileCore

/// 表端连接状态与方案 A 免输入直连配置页（方案 B · OLED 纯黑呼吸态）。
struct WatchConnectionView: View {
    @Bindable var model: WatchBridgeModel
    @State private var confirmUnpair = false

    private var ambientAccent: Color {
        if model.isIslandOnline { return WaiWatchInk.done }
        if model.directProfile != nil { return WaiWatchInk.running }
        return WaiWatchInk.mute
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("当前通道")
                        .font(.caption2)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(model.isIslandOnline ? WaiWatchInk.done : WaiWatchInk.waiting)
                            .frame(width: 7, height: 7)
                        Text(model.statusLabel)
                            .font(.system(.footnote, design: .rounded).weight(.semibold))
                            .foregroundStyle(WaiWatchInk.primaryText)
                    }
                    if let fp = model.directProfile?.islandFingerprint ?? model.companionFingerprint {
                        Text("指纹：\(fp)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(WaiWatchInk.tertiaryText)
                    }
                    if let ms = model.lastConnectDurationMs, model.isIslandOnline {
                        Text(String(format: "本次首包：%.2fs", Double(ms) / 1000.0))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(WaiWatchInk.done.opacity(0.9))
                    }
                    if let err = model.directTransportError, !model.isIslandOnline {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(WaiWatchInk.danger)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))

                VStack(alignment: .leading, spacing: 7) {
                    Text("手表独立直连")
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .foregroundStyle(WaiWatchInk.primaryText)
                    Text(
                        model.directProfile != nil
                            ? "抬腕前台经 HTTPS 自动直连 Mac（手机代理、Wi-Fi 或蜂窝均可），无需打开 iPhone 端；退回后台自动断开省电。"
                            : "完成一次引导后，手表即可独立直连 Mac，之后无需再保持 iPhone 端在前台。"
                    )
                    .font(.caption2)
                    .foregroundStyle(WaiWatchInk.secondaryText)

                    if let status = model.bootstrapStatusMessage {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(
                                model.bootstrapFailed
                                    ? WaiWatchInk.danger
                                    : (model.directProfile != nil && !model.isBootstrappingDirect ? WaiWatchInk.done : WaiWatchInk.running)
                            )
                    }

                    if model.isBootstrappingDirect {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.75)
                            Text("正在建立直连…")
                                .font(.caption2)
                                .foregroundStyle(WaiWatchInk.secondaryText)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    } else {
                        WaiWatchActionPill(
                            title: model.directProfile != nil ? "重新引导直连" : "从 iPhone 免输入引导",
                            tone: model.directProfile != nil ? .softRun : .run,
                            compact: true
                        ) {
                            model.requestBootstrapFromPhone()
                        }
                    }

                    if model.directProfile != nil {
                        Toggle(isOn: $model.preferDirectWhenForeground) {
                            Text("前台自动直连")
                                .font(.caption2)
                        }
                        .tint(WaiWatchInk.done)
                        .padding(.top, 2)

                        WaiWatchActionPill(title: "解除手表直连", tone: .deny, compact: true) {
                            confirmUnpair = true
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 10)
        }
        .containerBackground(for: .navigation) {
            WaiWatchAmbientBackground(accent: ambientAccent)
        }
        .navigationTitle("连接")
        .confirmationDialog("解除手表独立直连？", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("解除直连", role: .destructive) { model.clearDirectPairing() }
            Button("取消", role: .cancel) {}
        }
    }
}
