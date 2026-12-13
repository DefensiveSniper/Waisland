import Combine
import Foundation
import WaiMobileCore

/// 移动端桥接生命周期与状态发布者：已配对时随岛启动连入 relay，未配对时零网络连接。
@MainActor
final class MobileBridgeService: ObservableObject {
    static let shared = MobileBridgeService()

    @Published private(set) var isConnected = false
    @Published private(set) var onlineDeviceIDs: Set<String> = []
    @Published private(set) var devices: [PairedDevice] = []
    @Published private(set) var activePairingCode: String?
    @Published private(set) var activePairingURI: String?
    @Published private(set) var pairingRemainingSeconds = 0

    private var transport: MobileBridgeWebSocketTransport?
    private var pairingTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        devices = MobileBridgeIdentity.shared.devices()
    }

    var fingerprint: String { MobileBridgeIdentity.shared.fingerprint }

    func attach(center: SessionCenter, services: DesktopServices, runTracker: RunTracker) {
        MobileBridgeHub.shared.bind(center: center, services: services, runTracker: runTracker)
        cancellables.removeAll()

        // @Published 在 willSet 发射，需切到下一次主队列周期读取变更后的最新值。
        center.botCluster.$revision
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in MobileBridgeHub.shared.publishSessionList() }
            .store(in: &cancellables)

        // 任一端看过会话都会改 unread（含 Mac 本机），变了就把列表推给手机与手表
        center.$chatSessions
            .map { chats in Publishers.MergeMany(chats.map { $0.$unread.removeDuplicates().dropFirst() }) }
            .switchToLatest()
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { _ in MobileBridgeHub.shared.publishSessionList() }
            .store(in: &cancellables)

        // 侧聊开关、改名、归档都会改动手机的历史列表
        Publishers.Merge3(
            services.sideChats.$closed.map { _ in () },
            center.$chatSessions.map { _ in () },
            SideChatArchive.shared.$ids.map { _ in () }
        )
        .dropFirst(3)
        .receive(on: DispatchQueue.main)
        .sink { _ in MobileBridgeHub.shared.scheduleHistoryRefresh() }
        .store(in: &cancellables)

        services.wikiHeld.$items
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in MobileBridgeHub.shared.publishWikiHeld() }
            .store(in: &cancellables)

        services.liveAgents.$sessions
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in MobileBridgeHub.shared.publishExternalAgents() }
            .store(in: &cancellables)

        runTracker.$live
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in MobileBridgeHub.shared.publishLiveRuns() }
            .store(in: &cancellables)

        startIfPaired()
    }

    func startIfPaired() {
        refreshDevices()
        guard !devices.isEmpty else { return }
        let url = UserDefaults.standard.string(forKey: SettingsKeys.mobileRelayURL) ?? SettingsKeys.defaultRelayURL
        guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        connect(relayURL: url)
    }

    func connect(relayURL: String) {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stop()
            return
        }
        transport?.stop()
        guard let next = MobileBridgeWebSocketTransport(
            relayBaseURL: trimmed,
            identity: .shared,
            pairing: .shared,
            hub: .shared
        ) else {
            isConnected = false
            return
        }
        next.onStatusChange = { [weak self, weak next] in
            guard let self, let next else { return }
            // 每次连上中转都重放一份缓存：中转重启后内存缓存会清空
            if next.isConnected && !self.isConnected { MobileBridgeHub.shared.scheduleHistoryRefresh(force: true) }
            self.isConnected = next.isConnected
            self.onlineDeviceIDs = next.onlineDeviceIDs
        }
        next.onDevicesChange = { [weak self] in
            self?.refreshDevices()
            if !MobileBridgePairing.shared.isInteractivePairing() {
                self?.clearPairingUI()
            }
        }
        transport = next
        MobileBridgeHub.shared.transport = next
        next.connect()
    }

    func stop() {
        transport?.stop()
        transport = nil
        MobileBridgeHub.shared.transport = nil
        isConnected = false
        onlineDeviceIDs.removeAll()
    }

    func beginInteractivePairing(relayURL: String) {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: SettingsKeys.mobileRelayURL)
        connect(relayURL: trimmed)

        let code = MobileBridgePairing.shared.beginInteractive()
        activePairingCode = code
        activePairingURI = MobileBridgeCrypto.pairingURIString(
            relayURL: trimmed, code: code, fingerprint: fingerprint
        )
        pairingRemainingSeconds = Int(MobileBridgePairing.interactiveWindow)

        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pairingRemainingSeconds = max(0, self.pairingRemainingSeconds - 1)
                if self.pairingRemainingSeconds == 0 || !MobileBridgePairing.shared.isInteractivePairing() {
                    self.endInteractivePairing()
                    self.refreshDevices()
                }
            }
        }
    }

    func endInteractivePairing() {
        MobileBridgePairing.shared.cancelInteractive()
        clearPairingUI()
    }

    func revokeDevice(id: String) {
        transport?.putHistoryCache("", for: id)
        MobileBridgeIdentity.shared.revoke(id: id)
        transport?.disconnectDevice(id)
        refreshDevices()
        if devices.isEmpty && !MobileBridgePairing.shared.isInteractivePairing() {
            stop()
        }
    }

    func refreshDevices() {
        devices = MobileBridgeIdentity.shared.devices().sorted { $0.pairedAt > $1.pairedAt }
    }

    private func clearPairingUI() {
        pairingTimer?.invalidate()
        pairingTimer = nil
        activePairingCode = nil
        activePairingURI = nil
        pairingRemainingSeconds = 0
    }

    /// 无头双端 E2E 自检入口（仅由 WAI_MOBILE_BRIDGE_E2E 环境变量显式触发）。
    static func runHeadlessE2E(relayURL: String, pairingCode: String, timeout: TimeInterval = 25) async -> Bool {
        let store = InMemoryMobileBridgeSecretStore()
        let identity = MobileBridgeIdentity(storage: store)
        let pairing = MobileBridgePairing(identity: identity)
        let hub = MobileBridgeHub(identity: identity, pairing: pairing)
        hub.relayURLProvider = { relayURL }

        let code = pairing.beginInteractive(code: pairingCode)
        guard let transport = MobileBridgeWebSocketTransport(
            relayBaseURL: relayURL,
            identity: identity,
            pairing: pairing,
            hub: hub
        ) else {
            print("E2E_FAIL invalid relay URL")
            return false
        }
        hub.transport = transport
        transport.connect()

        guard await waitUntil(seconds: timeout, condition: { transport.isConnected }) else {
            print("E2E_FAIL island failed to connect relay")
            transport.stop()
            return false
        }
        print("E2E_READY code=\(code) fp=\(identity.fingerprint)")
        fflush(stdout)

        // 等两台设备（iPhone + 方案 A 引导后的 Watch）全部建立 live 会话。
        guard await waitUntil(seconds: timeout, condition: { transport.liveDeviceIDs.count >= 2 }) else {
            print("E2E_FAIL live devices=\(transport.liveDeviceIDs.count) expected>=2")
            transport.stop()
            return false
        }
        print("E2E_BOTH_LIVE count=\(transport.liveDeviceIDs.count)")
        fflush(stdout)

        var approvedResult: Bool?
        let approval = ApprovalRequest(
            kind: .command,
            command: "swift test --package-path app-ios/WaiMobileCore",
            cwd: "/tmp",
            reason: "双端 E2E 联调审批"
        ) { approve in
            approvedResult = approve
        }
        hub.publishApproval(approval, targetId: BridgeTargetID.ticket("t-e2e001").rawValue, sourceName: "工单「双端联调」")

        var credentialDeclined = false
        let credPrompt = CredentialPrompt(kind: .request, purpose: "登录测试账号", site: "example.com")
        let credInput = UserInputRequest(questions: [credPrompt.placeholderQuestion], credential: credPrompt) { answers in
            credentialDeclined = (CredentialDecision(answers: answers) == .decline)
        }
        hub.publishUserInput(credInput, targetId: BridgeTargetID.chat(UUID()).rawValue, sourceName: "主会话")

        let settled = await waitUntil(seconds: timeout, condition: { approvedResult != nil && credentialDeclined })
        // 留出广播帧落网时间。
        try? await Task.sleep(nanoseconds: 500_000_000)
        transport.stop()

        guard settled, let approvedResult else {
            print("E2E_FAIL timeout approved=\(String(describing: approvedResult)) credDeclined=\(credentialDeclined)")
            return false
        }
        print("E2E_PASS approved=\(approvedResult) credDeclined=\(credentialDeclined)")
        fflush(stdout)
        return true
    }

    private static func waitUntil(seconds: TimeInterval, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return condition()
    }
}
