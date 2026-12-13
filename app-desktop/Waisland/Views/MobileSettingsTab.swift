import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import WaiMobileCore

/// 设置 ▸ 移动设备：配置中转地址、生成配对码与二维码，以及管理已配对的 iPhone 与 Apple Watch。
struct MobileSettingsTab: View {
    struct PreviewState {
        var relayURL: String
        var fingerprint: String
        var isConnected: Bool
        var onlineDeviceIDs: Set<String>
        var devices: [PairedDevice]
        var pairingCode: String?
        var pairingRemaining: Int
    }

    /// 离屏快照用：跳过真实钥匙串与 WebSocket，直接渲染稳定态。
    static var previewState: PreviewState?

    static let snapshotPreview = PreviewState(
        relayURL: "wss://relay.example.com/bridge?token=demo",
        fingerprint: "9F3A 4C18 B20E 77D1",
        isConnected: true,
        onlineDeviceIDs: ["iphone-13pro", "watch-s12"],
        devices: [
            PairedDevice(
                id: "iphone-13pro",
                name: "iPhone 13 Pro",
                kind: .iphone,
                publicKey: "demo-iphone-pk",
                staticKey: "demo-iphone-sk",
                pairedAt: Date(timeIntervalSince1970: 1_796_800_000)
            ),
            PairedDevice(
                id: "watch-s12",
                name: "Apple Watch Series 12",
                kind: .watch,
                publicKey: "demo-watch-pk",
                staticKey: "demo-watch-sk",
                pairedAt: Date(timeIntervalSince1970: 1_796_803_600)
            ),
        ],
        pairingCode: "K7M2P9Q4R8T3V6W5X2Y9",
        pairingRemaining: 48
    )

    @AppStorage(SettingsKeys.mobileRelayURL) private var storedRelayURL = SettingsKeys.defaultRelayURL
    @AppStorage(SettingsKeys.mobilePushEnabled) private var storedPushEnabled = false
    @AppStorage(SettingsKeys.mobilePushURL) private var storedPushURL = ""
    @AppStorage(SettingsKeys.mobilePushOnlyWhenOffline) private var storedPushOnlyOffline = true
    @AppStorage(SettingsKeys.mobilePushNotifyReplies) private var storedPushNotifyReplies = true
    @ObservedObject private var service = MobileBridgeService.shared
    @State private var draftRelayURL = ""
    @State private var draftPushURL = ""
    @State private var copiedFingerprint = false
    @State private var copiedCode = false
    @State private var copiedBarkServer = false
    @State private var isTestingPush = false
    @State private var pushTestStatus: (ok: Bool, message: String)?

    private var preview: PreviewState? { Self.previewState }
    private var displayedFingerprint: String { preview?.fingerprint ?? service.fingerprint }
    private var displayedConnected: Bool { preview?.isConnected ?? service.isConnected }
    private var displayedOnlineIDs: Set<String> { preview?.onlineDeviceIDs ?? service.onlineDeviceIDs }
    private var displayedDevices: [PairedDevice] { preview?.devices ?? service.devices }
    private var displayedCode: String? { preview?.pairingCode ?? service.activePairingCode }
    private var displayedRemaining: Int { preview?.pairingRemaining ?? service.pairingRemainingSeconds }
    private var displayedURI: String? {
        if let preview, let code = preview.pairingCode {
            return MobileBridgeCrypto.pairingURIString(
                relayURL: preview.relayURL, code: code, fingerprint: preview.fingerprint
            )
        }
        return service.activePairingURI
    }

    private var relayDirty: Bool {
        draftRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
            != storedRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pushDirty: Bool {
        draftPushURL.trimmingCharacters(in: .whitespacesAndNewlines)
            != storedPushURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var suggestedBarkServer: String? {
        MobileOfflinePushService.suggestedBarkServerURL(fromRelayURL: preview?.relayURL ?? draftRelayURL)
    }

    private var detectedPushProviderLabel: String? {
        MobileOfflinePushService.parseProvider(from: draftPushURL)?.label
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionHeader("连接与身份")
                SettingsGroupCard {
                    InlineField(
                        "中转地址",
                        text: preview == nil ? $draftRelayURL : .constant(preview?.relayURL ?? ""),
                        prompt: "wss://relay.example.com/bridge?token=..."
                    )
                    .padding(.vertical, 6)

                    hairline

                    HStack(spacing: 10) {
                        Circle()
                            .fill(displayedConnected ? WaiInk.done : WaiInk.mute)
                            .frame(width: 8, height: 8)
                        Text(connectionStatusLabel)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.white.opacity(0.84))
                        Spacer(minLength: 8)
                        if relayDirty && preview == nil {
                            Button("保存并重连") { applyRelayURL() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        } else if !draftRelayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && preview == nil {
                            Button(displayedConnected ? "重连" : "连接") { applyRelayURL() }
                                .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 11)

                    hairline

                    HStack(spacing: 10) {
                        Text("本机指纹")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.white.opacity(0.86))
                        Spacer(minLength: 8)
                        Text(displayedFingerprint)
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .textSelection(.enabled)
                        Button(copiedFingerprint ? "已复制" : "复制") {
                            copyToPasteboard(displayedFingerprint)
                            copiedFingerprint = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedFingerprint = false }
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 11)
                }

                Text("iPhone、Apple Watch 与本机之间全程端到端加密，中转服务器只转发密文。")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsInk.caption)
                    .fixedSize(horizontal: false, vertical: true)

                sectionHeader("配对新设备")
                SettingsGroupCard {
                    if let code = displayedCode {
                        pairingActiveView(code: code)
                    } else {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("配对 iPhone 或 Watch")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("生成 60 秒一次性配对码与二维码；iPhone 配对后可直接向 Apple Watch 下发免输入直连引导。")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SettingsInk.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 10)
                            Button("开始配对") {
                                service.beginInteractivePairing(relayURL: draftRelayURL)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(draftRelayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.vertical, 12)
                    }
                }

                sectionHeader("已配对设备")
                SettingsGroupCard {
                    if displayedDevices.isEmpty {
                        Text("还没有已配对的移动设备")
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsInk.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(Array(displayedDevices.enumerated()), id: \.element.id) { index, device in
                            if index > 0 { hairline }
                            deviceRow(device)
                        }
                    }
                }

                sectionHeader("离线推送（锁屏 / Apple Watch 秒达）")
                SettingsGroupCard {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("启用离线推送")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.9))
                            Text("移动端锁屏或被系统挂起时，经 Bark / Webhook 实时推送脱敏提醒到手机并自动震动镜像到手表。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsInk.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 10)
                        Toggle("", isOn: preview == nil ? $storedPushEnabled : .constant(true))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.vertical, 11)

                    hairline

                    if let serverURL = suggestedBarkServer {
                        HStack(spacing: 10) {
                            Text("自建 Bark 服务器")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.86))
                            Spacer(minLength: 8)
                            Text(serverURL)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.78))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button(copiedBarkServer ? "已复制" : "复制") {
                                copyToPasteboard(serverURL)
                                copiedBarkServer = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedBarkServer = false }
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 10)

                        hairline
                    }

                    InlineField(
                        "推送地址",
                        text: preview == nil ? $draftPushURL : .constant("https://relay.example.com/bark/demo-key"),
                        prompt: suggestedBarkServer.map { "\($0)/<你的设备Key>" } ?? "https://api.day.app/<Key> 或飞书 Webhook"
                    )
                    .padding(.vertical, 6)

                    hairline

                    HStack(spacing: 10) {
                        if let label = detectedPushProviderLabel {
                            Circle().fill(WaiInk.done).frame(width: 7, height: 7)
                            Text("已识别：\(label)")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.white.opacity(0.82))
                        } else {
                            Circle().fill(WaiInk.mute).frame(width: 7, height: 7)
                            Text(draftPushURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "尚未配置推送地址" : "地址格式无法识别")
                                .font(.system(size: 12))
                                .foregroundStyle(SettingsInk.caption)
                        }
                        Spacer(minLength: 8)
                        if pushDirty && preview == nil {
                            Button("保存") { applyPushURL() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                        if preview == nil {
                            Button {
                                testOfflinePush()
                            } label: {
                                HStack(spacing: 5) {
                                    if isTestingPush {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(isTestingPush ? "发送中…" : "发送测试推送")
                                }
                            }
                            .controlSize(.small)
                            .disabled(isTestingPush || detectedPushProviderLabel == nil)
                        }
                    }
                    .padding(.vertical, 10)

                    if let status = pushTestStatus {
                        hairline
                        HStack(spacing: 6) {
                            Image(systemName: status.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(status.ok ? WaiInk.done : WaiInk.waiting)
                            Text(status.message)
                                .font(.system(size: 12))
                                .foregroundStyle(status.ok ? Color.white.opacity(0.88) : WaiInk.waiting)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 9)
                    }

                    hairline

                    HStack(spacing: 10) {
                        Text("仅在移动端不在线时推送（避免前台重复弹窗）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.white.opacity(0.86))
                        Spacer(minLength: 10)
                        Toggle("", isOn: preview == nil ? $storedPushOnlyOffline : .constant(true))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.vertical, 10)

                    hairline

                    HStack(spacing: 10) {
                        Text("同时推送 WAI 新回复与定时任务完成")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.white.opacity(0.86))
                        Spacer(minLength: 10)
                        Toggle("", isOn: preview == nil ? $storedPushNotifyReplies : .constant(true))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.vertical, 10)
                }

                Text("在 iPhone 安装 Bark，填入上方服务器地址 → 复制生成的设备地址填回「推送地址」。")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsInk.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 24)
        }
        .onAppear {
            draftRelayURL = preview?.relayURL ?? storedRelayURL
            draftPushURL = storedPushURL
            if preview == nil { service.refreshDevices() }
        }
    }

    private var connectionStatusLabel: String {
        if displayedConnected {
            let count = displayedOnlineIDs.count
            return count > 0 ? "已连接中转 · \(count) 台设备在线" : "已连接中转 · 等待设备上线"
        }
        let trimmed = (preview?.relayURL ?? draftRelayURL).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "尚未配置中转地址" : "未连接中转"
    }

    @ViewBuilder
    private func pairingActiveView(code: String) -> some View {
        HStack(alignment: .center, spacing: 18) {
            if let uri = displayedURI, let qr = Self.qrImage(from: uri) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 116, height: 116)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(MobileBridgeCrypto.formatPairingCode(code))
                    .font(.system(size: 19, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .textSelection(.enabled)
                HStack(spacing: 6) {
                    Circle().fill(WaiInk.waiting).frame(width: 7, height: 7)
                    Text("用 iPhone 扫码或手动输入，\(displayedRemaining) 秒后失效")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsInk.caption)
                }
                HStack(spacing: 8) {
                    Button(copiedCode ? "已复制配对码" : "复制配对码") {
                        copyToPasteboard(MobileBridgeCrypto.formatPairingCode(code))
                        copiedCode = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCode = false }
                    }
                    .controlSize(.small)
                    Button("取消配对", role: .cancel) {
                        service.endInteractivePairing()
                    }
                    .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func deviceRow(_ device: PairedDevice) -> some View {
        let online = displayedOnlineIDs.contains(device.id)
        HStack(spacing: 12) {
            Image(systemName: device.kind == .watch ? "applewatch" : "iphone")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(online ? WaiInk.running : Color.white.opacity(0.68))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(device.kind == .watch ? "Watch" : "iPhone")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.74))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                    if online {
                        Text("在线")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(WaiInk.done)
                    }
                }
                Text("配对于 \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsInk.caption)
            }
            Spacer(minLength: 8)
            Button("吊销", role: .destructive) {
                service.revokeDevice(id: device.id)
            }
            .controlSize(.small)
            .disabled(preview != nil)
        }
        .padding(.vertical, 11)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(SettingsInk.caption)
            .padding(.top, 2)
    }

    private var hairline: some View {
        Rectangle().fill(SettingsInk.hairline).frame(height: 1)
    }

    private func applyRelayURL() {
        let trimmed = draftRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        storedRelayURL = trimmed
        draftRelayURL = trimmed
        if trimmed.isEmpty {
            service.stop()
        } else {
            service.connect(relayURL: trimmed)
        }
    }

    private func applyPushURL() {
        let trimmed = draftPushURL.trimmingCharacters(in: .whitespacesAndNewlines)
        storedPushURL = trimmed
        draftPushURL = trimmed
        if !trimmed.isEmpty && !storedPushEnabled {
            storedPushEnabled = true
        }
        pushTestStatus = nil
    }

    private func testOfflinePush() {
        applyPushURL()
        let url = draftPushURL
        isTestingPush = true
        pushTestStatus = nil
        Task { @MainActor in
            let result = await MobileOfflinePushService.shared.sendTestPush(rawURL: url)
            isTestingPush = false
            switch result {
            case .success(let msg):
                pushTestStatus = (true, msg)
            case .failure(let err):
                pushTestStatus = (false, err.localizedDescription)
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func qrImage(from text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
