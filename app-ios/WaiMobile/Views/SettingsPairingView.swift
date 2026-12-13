import SwiftUI
import UIKit
@preconcurrency import UserNotifications
import WaiMobileCore

/// 设置与配对页：扫码或手输配对 Mac、核对本机指纹、查看连接态与发起方案 A Watch 直连引导。
struct SettingsPairingView: View {
    @Bindable var model: MobileBridgeModel

    @State private var relayURLInput = ""
    @State private var pairingCodeInput = ""
    @State private var fingerprintInput = ""
    @State private var showScanner = false
    @State private var confirmUnpair = false

    var body: some View {
        Form {
            if let profile = model.profile {
                connectedSections(profile)
            } else {
                pairingSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(WaiMobileInk.window)
        .navigationTitle("设置")
        .sheet(isPresented: $showScanner) {
            QRCodeScannerView { uri in
                Task { _ = await model.pairFromURI(uri) }
            }
        }
        .confirmationDialog("解除与 Mac 的配对？", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("解除配对", role: .destructive) { model.unpair() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机钥匙串中的加密会话密钥将被销毁，后续需要重新扫码配对。")
        }
    }

    @ViewBuilder
    private func connectedSections(_ profile: PairedIslandProfile) -> some View {
        Section("已连接的 Mac") {
            HStack {
                Text("连接状态")
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isIslandOnline ? WaiMobileInk.done : WaiMobileInk.waiting)
                        .frame(width: 8, height: 8)
                    Text(model.statusLabel)
                        .foregroundStyle(WaiMobileInk.secondaryText)
                }
            }
            LabeledContent("Mac 指纹") {
                Text(profile.islandFingerprint)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            }
            LabeledContent("中转地址") {
                Text(profile.relayURL)
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 0) {
                Button("重新连接") {
                    model.reconnectIfPaired()
                }
                .frame(maxWidth: .infinity)
                Divider()
                Button("解除配对", role: .destructive) {
                    confirmUnpair = true
                }
                .foregroundStyle(WaiMobileInk.danger)
                .frame(maxWidth: .infinity)
            }
            // 同一行放两个按钮时要 borderless，否则整行只认一个点击
            .buttonStyle(.borderless)
        }
        .listRowBackground(WaiMobileInk.card)

        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(watchStatusColor)
                        .frame(width: 8, height: 8)
                    Text(watchStatusLabel)
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    if model.watchBridge.isReachable {
                        Text("近场在线")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(WaiMobileInk.done)
                    }
                }
                Text("通过 WatchConnectivity 下发给 Apple Watch 实现离身蜂窝独立直连。")
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)

                if let bootstrap = model.latestWatchBootstrap {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(WaiMobileInk.done)
                        Text("已下发引导码：\(MobileBridgeCrypto.formatPairingCode(bootstrap.code))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(WaiMobileInk.primaryText)
                    }
                    .padding(.top, 2)
                }

                if let err = model.watchBootstrapError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(WaiMobileInk.danger)
                }

                Button {
                    model.requestWatchBootstrap()
                } label: {
                    HStack(spacing: 8) {
                        if model.isRequestingWatchBootstrap {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.isRequestingWatchBootstrap ? "正在下发…" : "一键下发 Watch 直连引导")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.running)
                .disabled(model.isRequestingWatchBootstrap || !model.isIslandOnline)
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Apple Watch 联动与离身直连")
        }
        .listRowBackground(WaiMobileInk.card)

        Section {
            Toggle("启用通知与 Watch 镜像提醒", isOn: Binding(
                get: { model.notifications.isEnabled },
                set: { model.notifications.isEnabled = $0 }
            ))
            .tint(WaiMobileInk.running)

            LabeledContent("系统权限") {
                Text(notificationAuthLabel)
                    .foregroundStyle(notificationAuthColor)
            }

            if model.notifications.authorizationStatus == .denied {
                Button("前往系统设置开启通知") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } else if model.notifications.authorizationStatus == .notDetermined {
                Button("授权系统通知") {
                    Task { _ = await model.notifications.requestAuthorizationIfNeeded() }
                }
            }

            if model.notifications.isEnabled {
                Toggle("审批、提问与待收录", isOn: Binding(
                    get: { model.notifications.notifyApprovalsAndInputs },
                    set: { model.notifications.notifyApprovalsAndInputs = $0 }
                ))
                .tint(WaiMobileInk.running)

                Toggle("WAI 新回复与任务完成", isOn: Binding(
                    get: { model.notifications.notifyRepliesAndRuns },
                    set: { model.notifications.notifyRepliesAndRuns = $0 }
                ))
                .tint(WaiMobileInk.running)
            }

            if let note = model.notifications.lastStatusNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }

            Button("5 秒后发测试通知（锁屏测手表）") {
                model.notifications.scheduleMirrorTestNotification()
            }
            .disabled(!model.notifications.isEnabled || model.notifications.authorizationStatus == .denied)
        } header: {
            Text("通知与 Watch 镜像提醒")
        } footer: {
            Text("将本地通知镜像到手表并震动提醒。")
        }
        .listRowBackground(WaiMobileInk.card)

        Section {
            Toggle("启用锁屏与灵动岛实时活动", isOn: Binding(
                get: { model.liveActivity.isEnabled },
                set: { model.liveActivity.isEnabled = $0 }
            ))
            .tint(WaiMobileInk.running)

            LabeledContent("系统权限") {
                Text(model.liveActivity.systemActivitiesEnabled ? "已开启" : "未开启")
                    .foregroundStyle(model.liveActivity.systemActivitiesEnabled ? WaiMobileInk.done : WaiMobileInk.waiting)
            }

            if let note = model.liveActivity.lastStatusNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }

            if model.liveActivity.isActivityActive {
                Button("立即结束当前实时活动", role: .destructive) {
                    model.liveActivity.endImmediately()
                }
            } else {
                Button("发送一条预览实时活动") {
                    model.liveActivity.startPreviewActivity()
                }
                .disabled(!model.liveActivity.systemActivitiesEnabled)
            }
        } header: {
            Text("锁屏与灵动岛实时活动")
        } footer: {
            Text("锁屏显示脱敏后的进度摘要，支持审批卡一键处理。")
        }
        .listRowBackground(WaiMobileInk.card)

        Section("本机信息") {
            LabeledContent("设备 ID") {
                Text(model.deviceId)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }
        }
        .listRowBackground(WaiMobileInk.card)
    }

    private var pairingSection: some View {
        Group {
            Section {
                Button {
                    showScanner = true
                } label: {
                    Label("扫描 Mac 二维码配对", systemImage: "qrcode.viewfinder")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.running)
                .disabled(model.isPairingInFlight)
            } header: {
                Text("快速配对")
            } footer: {
                Text("在 Mac 上打开 WAI「设置 ▸ 移动设备」点击「开始配对」，扫码即可自动填入地址、配对码并核验指纹。")
            }
            .listRowBackground(WaiMobileInk.card)

            Section("手动输入配对") {
                TextField("中转地址 (wss://...)", text: $relayURLInput)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("20 位配对码 (XXXXX-XXXXX-...)", text: $pairingCodeInput)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                TextField("Mac 本机指纹（可选核验）", text: $fingerprintInput)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()

                if let err = model.pairingError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(WaiMobileInk.danger)
                }

                Button {
                    Task {
                        _ = await model.pair(
                            relayURL: relayURLInput,
                            code: pairingCodeInput,
                            expectedFingerprint: fingerprintInput
                        )
                    }
                } label: {
                    HStack(spacing: 8) {
                        if model.isPairingInFlight {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.isPairingInFlight ? "正在配对…" : "连接并配对")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.done)
                .disabled(model.isPairingInFlight || relayURLInput.isEmpty || pairingCodeInput.isEmpty)
            }
            .listRowBackground(WaiMobileInk.card)
        }
    }

    private var watchStatusColor: Color {
        if model.watchBridge.isReachable { return WaiMobileInk.done }
        if model.watchBridge.isPaired && model.watchBridge.isWatchAppInstalled { return WaiMobileInk.running }
        return WaiMobileInk.mute
    }

    private var watchStatusLabel: String {
        if !model.watchBridge.isPaired { return "未检测到配对的 Apple Watch" }
        if !model.watchBridge.isWatchAppInstalled { return "Watch 尚未安装 WAI" }
        if model.watchBridge.isReachable { return "Apple Watch 已就绪" }
        return "Apple Watch 已安装（后台或离身）"
    }

    private var notificationAuthLabel: String {
        switch model.notifications.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return "已开启"
        case .denied: return "已在系统关闭"
        case .notDetermined: return "未授权"
        @unknown default: return "未知"
        }
    }

    private var notificationAuthColor: Color {
        switch model.notifications.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return WaiMobileInk.done
        case .denied: return WaiMobileInk.danger
        case .notDetermined: return WaiMobileInk.waiting
        @unknown default: return WaiMobileInk.mute
        }
    }
}
