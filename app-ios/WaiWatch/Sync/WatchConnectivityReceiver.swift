import Foundation
import Observation
import WaiMobileCore
import WatchConnectivity

/// watchOS 侧 WatchConnectivity 接收与上行通道：近场直发 iPhone，离线时自动排队投递。
@MainActor
@Observable
final class WatchConnectivityReceiver: NSObject {
    private(set) var isActivated = false
    private(set) var isCompanionReachable = false

    var onSyncPayload: ((WatchSyncPayload) -> Void)?
    var onReachabilityChanged: ((Bool) -> Void)?

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        applyContextIfPresent(session.receivedApplicationContext)
    }

    /// 优先即时 sendMessage（毫秒级送达），不可达时落入 transferUserInfo 队列。
    @discardableResult
    func sendAction(_ action: WatchActionEnvelope) -> Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        guard session.activationState == .activated,
              let dict = action.encodedDictionary()
        else { return false }

        if session.isReachable {
            session.sendMessage(dict, replyHandler: nil) { _ in
                session.transferUserInfo(dict)
            }
            return true
        }
        session.transferUserInfo(dict)
        return true
    }

    private func applyContextIfPresent(_ context: [String: Any]) {
        guard let payload = WatchSyncPayload.decode(from: context) else { return }
        onSyncPayload?(payload)
    }
}

extension WatchConnectivityReceiver: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let activated = (activationState == .activated)
        let reachable = session.isReachable
        let payload = WatchSyncPayload.decode(from: session.receivedApplicationContext)
        Task { @MainActor in
            self.isActivated = activated
            self.isCompanionReachable = reachable
            if let payload {
                self.onSyncPayload?(payload)
            }
            self.onReachabilityChanged?(reachable)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isCompanionReachable = reachable
            self.onReachabilityChanged?(reachable)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let payload = WatchSyncPayload.decode(from: applicationContext) else { return }
        Task { @MainActor in
            self.onSyncPayload?(payload)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let payload = WatchSyncPayload.decode(from: message) else { return }
        Task { @MainActor in
            self.onSyncPayload?(payload)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let payload = WatchSyncPayload.decode(from: message) else {
            replyHandler(["ok": false])
            return
        }
        replyHandler(["ok": true])
        Task { @MainActor in
            self.onSyncPayload?(payload)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let payload = WatchSyncPayload.decode(from: userInfo) else { return }
        Task { @MainActor in
            self.onSyncPayload?(payload)
        }
    }
}
