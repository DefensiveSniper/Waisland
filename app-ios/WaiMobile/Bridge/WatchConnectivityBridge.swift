import Foundation
import Observation
import WaiMobileCore
import WatchConnectivity

/// iPhone 侧 WatchConnectivity 桥接层：同步收件箱/最近对话/墓碑，并透传方案 A Watch 免输入引导。
@MainActor
@Observable
final class WatchConnectivityBridge: NSObject {
    private(set) var isSupported = WCSession.isSupported()
    private(set) var isActivated = false
    private(set) var isPaired = false
    private(set) var isWatchAppInstalled = false
    private(set) var isReachable = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastBootstrapDeliveredAt: Date?

    var onAction: ((WatchActionEnvelope) -> Void)?
    var onWatchBecameReachable: (() -> Void)?

    private var seenActionIDs: [UUID] = []
    private var throttleTask: Task<Void, Never>?
    private var pendingPayload: WatchSyncPayload?
    private var lastContextPushAt: Date = .distantPast

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        refreshSessionFlags(from: session)
    }

    /// 下发最新状态到 Apple Watch：常规状态 250ms 合并防抖，紧急审批与方案 A 引导立即双通道送达。
    func push(_ payload: WatchSyncPayload, urgent: Bool) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }

        if urgent || payload.bootstrap != nil {
            throttleTask?.cancel()
            throttleTask = nil
            pendingPayload = nil
            deliverNow(payload, on: session, reliableTransfer: true)
            return
        }

        let elapsed = Date().timeIntervalSince(lastContextPushAt)
        if elapsed >= 0.25 {
            throttleTask?.cancel()
            throttleTask = nil
            pendingPayload = nil
            deliverNow(payload, on: session, reliableTransfer: false)
            return
        }

        pendingPayload = payload
        guard throttleTask == nil else { return }
        let wait = max(0.05, 0.25 - elapsed)
        throttleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.throttleTask = nil
            guard let latest = self.pendingPayload else { return }
            self.pendingPayload = nil
            let currentSession = WCSession.default
            guard currentSession.activationState == .activated,
                  currentSession.isPaired,
                  currentSession.isWatchAppInstalled
            else { return }
            self.deliverNow(latest, on: currentSession, reliableTransfer: false)
        }
    }

    private func deliverNow(_ payload: WatchSyncPayload, on session: WCSession, reliableTransfer: Bool) {
        guard let dict = payload.encodedDictionary() else { return }
        let now = Date()
        lastContextPushAt = now
        try? session.updateApplicationContext(dict)

        if session.isReachable {
            session.sendMessage(dict, replyHandler: nil, errorHandler: nil)
        }
        if reliableTransfer {
            session.transferUserInfo(dict)
        }
        lastSyncedAt = now
        if payload.bootstrap != nil {
            lastBootstrapDeliveredAt = now
        }
    }

    private func refreshSessionFlags(from session: WCSession) {
        let wasReachable = isReachable
        isActivated = (session.activationState == .activated)
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
        if !wasReachable && isReachable {
            onWatchBecameReachable?()
        }
    }

    private func acceptAction(_ envelope: WatchActionEnvelope) {
        guard !seenActionIDs.contains(envelope.id) else { return }
        seenActionIDs.append(envelope.id)
        if seenActionIDs.count > 128 {
            seenActionIDs.removeFirst(seenActionIDs.count - 128)
        }
        onAction?(envelope)
    }
}

extension WatchConnectivityBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let activated = (activationState == .activated)
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        Task { @MainActor in
            self.isActivated = activated
            self.isPaired = paired
            self.isWatchAppInstalled = installed
            let becameReachable = !self.isReachable && reachable
            self.isReachable = reachable
            if becameReachable || (activated && paired && installed) {
                self.onWatchBecameReachable?()
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let paired = session.isPaired
        let installed = session.isWatchAppInstalled
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPaired = paired
            self.isWatchAppInstalled = installed
            let becameReachable = !self.isReachable && reachable
            self.isReachable = reachable
            if becameReachable {
                self.onWatchBecameReachable?()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            let becameReachable = !self.isReachable && reachable
            self.isReachable = reachable
            if becameReachable {
                self.onWatchBecameReachable?()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let action = WatchActionEnvelope.decode(from: message) else { return }
        Task { @MainActor in
            self.acceptAction(action)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let action = WatchActionEnvelope.decode(from: message) else {
            replyHandler(["ok": false])
            return
        }
        replyHandler(["ok": true])
        Task { @MainActor in
            self.acceptAction(action)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let action = WatchActionEnvelope.decode(from: userInfo) else { return }
        Task { @MainActor in
            self.acceptAction(action)
        }
    }
}
