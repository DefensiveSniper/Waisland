@preconcurrency import ActivityKit
import Foundation
import Observation
import WaiMobileCore

/// 全局单实例 Live Activity 协调器：节流同步状态到锁屏与灵动岛，终态滞留 120 秒后自动撤下。
@MainActor
@Observable
final class LiveActivityCoordinator {
    private static let enabledKey = "wai.mobile.liveActivity.enabled"
    private static let throttleIntervalNs: UInt64 = 400_000_000

    private(set) var systemActivitiesEnabled: Bool = ActivityAuthorizationInfo().areActivitiesEnabled
    private(set) var isActivityActive = false
    private(set) var lastStatusNote: String?

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled {
                endImmediately()
            }
        }
    }

    private var currentActivity: Activity<WaiActivityAttributes>?
    private var lastPublished: WaiLiveActivitySnapshot?
    private var lastActiveCaption: String = "WAI"
    private var activeStartedAt: Date?
    private var isShowingTerminal = false
    private var isShowingPreview = false
    private var lastUpdateSentAt: Date = .distantPast
    private var throttleTask: Task<Void, Never>?
    private var terminalDismissTask: Task<Void, Never>?
    private var pendingSnapshot: WaiLiveActivitySnapshot?

    init() {
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        hydrateAndPruneDuplicates()
    }

    func refreshSystemAuthorization() {
        systemActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func sync(
        inbox: BridgeInboxState,
        transcripts: BridgeTranscriptReducer,
        isOnline: Bool,
        lastTurnError: String? = nil
    ) {
        refreshSystemAuthorization()
        guard isEnabled, systemActivitiesEnabled else { return }

        let derived = WaiLiveActivitySnapshot.derive(
            inbox: inbox,
            transcripts: transcripts,
            now: Date(),
            existingStartedAt: activeStartedAt
        )

        if let snapshot = derived {
            isShowingPreview = false
            isShowingTerminal = false
            terminalDismissTask?.cancel()
            terminalDismissTask = nil
            lastActiveCaption = snapshot.caption
            if activeStartedAt == nil {
                activeStartedAt = snapshot.startedAt
            }
            let urgent = shouldPushImmediately(from: lastPublished, to: snapshot)
            schedulePublish(snapshot, urgent: urgent)
            return
        }

        // 无活跃任务且未处于预览态：若此前有实时活动运行，切入 120 秒终态滞留再自动结束。
        guard !isShowingPreview, currentActivity != nil, !isShowingTerminal else { return }
        guard isOnline || lastTurnError != nil else {
            endImmediately()
            return
        }
        let terminal = WaiLiveActivitySnapshot.terminal(
            caption: lastActiveCaption,
            failed: lastTurnError != nil,
            startedAt: activeStartedAt ?? Date()
        )
        transitionToTerminal(terminal)
    }

    /// 供用户在设置页一键验收锁屏与灵动岛排版（不影响真实 Mac 状态）。
    func startPreviewActivity() {
        refreshSystemAuthorization()
        guard systemActivitiesEnabled else {
            lastStatusNote = "请在 iOS 设置 ▸ WAI 中开启「实时活动」权限"
            return
        }
        isEnabled = true
        isShowingPreview = true
        isShowingTerminal = false
        terminalDismissTask?.cancel()
        terminalDismissTask = nil
        activeStartedAt = Date()
        let preview = WaiLiveActivitySnapshot(
            phase: .running,
            caption: "WAI 主会话",
            lockLine: "第 2 步：运行环境检查",
            pendingCount: 0,
            runningCount: 1,
            startedAt: Date(),
            quickAction: .none
        )
        publishNow(preview, staleAfter: 300)
        lastStatusNote = "已发送锁屏实时活动，可锁屏查看"
    }

    func endImmediately() {
        throttleTask?.cancel()
        throttleTask = nil
        terminalDismissTask?.cancel()
        terminalDismissTask = nil
        pendingSnapshot = nil
        isShowingTerminal = false
        isShowingPreview = false
        activeStartedAt = nil
        lastPublished = nil

        let activity = currentActivity
        currentActivity = nil
        isActivityActive = false
        guard let activity else { return }
        Task {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    // MARK: - 内部单实例调度与 120 秒终态滞留

    private func hydrateAndPruneDuplicates() {
        let existing = Activity<WaiActivityAttributes>.activities
        guard let keep = existing.first else {
            currentActivity = nil
            isActivityActive = false
            return
        }
        currentActivity = keep
        isActivityActive = true
        lastPublished = keep.content.state.snapshot
        activeStartedAt = keep.content.state.snapshot.startedAt

        for duplicate in existing.dropFirst() {
            Task { await duplicate.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func shouldPushImmediately(
        from previous: WaiLiveActivitySnapshot?,
        to next: WaiLiveActivitySnapshot
    ) -> Bool {
        guard let previous else { return true }
        if previous.phase != next.phase { return true }
        if previous.quickAction != next.quickAction { return true }
        if previous.pendingCount != next.pendingCount { return true }
        return false
    }

    private func schedulePublish(_ snapshot: WaiLiveActivitySnapshot, urgent: Bool) {
        if snapshot == lastPublished, currentActivity != nil { return }
        let elapsed = Date().timeIntervalSince(lastUpdateSentAt)
        if urgent || elapsed >= 0.4 {
            throttleTask?.cancel()
            throttleTask = nil
            pendingSnapshot = nil
            publishNow(snapshot, staleAfter: 300)
            return
        }
        pendingSnapshot = snapshot
        guard throttleTask == nil else { return }
        throttleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.throttleIntervalNs)
            guard let self, !Task.isCancelled else { return }
            self.throttleTask = nil
            guard let next = self.pendingSnapshot else { return }
            self.pendingSnapshot = nil
            self.publishNow(next, staleAfter: 300)
        }
    }

    private func publishNow(_ snapshot: WaiLiveActivitySnapshot, staleAfter: TimeInterval) {
        lastPublished = snapshot
        lastUpdateSentAt = Date()
        let content = ActivityContent(
            state: WaiActivityAttributes.ContentState(snapshot: snapshot),
            staleDate: Date().addingTimeInterval(staleAfter)
        )

        if let activity = currentActivity {
            Task { await activity.update(content) }
            isActivityActive = true
            return
        }

        do {
            let activity = try Activity<WaiActivityAttributes>.request(
                attributes: WaiActivityAttributes(),
                content: content,
                pushType: nil
            )
            currentActivity = activity
            isActivityActive = true
            lastStatusNote = nil
        } catch {
            isActivityActive = false
            lastStatusNote = "启动实时活动失败：\(error.localizedDescription)"
        }
    }

    private func transitionToTerminal(_ snapshot: WaiLiveActivitySnapshot) {
        throttleTask?.cancel()
        throttleTask = nil
        pendingSnapshot = nil
        isShowingTerminal = true
        lastPublished = snapshot
        lastUpdateSentAt = Date()

        guard let activity = currentActivity else { return }
        let dismissAt = Date().addingTimeInterval(WaiLiveActivitySnapshot.terminalLingerSeconds)
        let content = ActivityContent(
            state: WaiActivityAttributes.ContentState(snapshot: snapshot),
            staleDate: dismissAt
        )
        Task {
            await activity.end(content, dismissalPolicy: .after(dismissAt))
        }

        terminalDismissTask?.cancel()
        terminalDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(WaiLiveActivitySnapshot.terminalLingerSeconds) * 1_000_000_000)
            guard let self, !Task.isCancelled, self.isShowingTerminal else { return }
            self.currentActivity = nil
            self.isActivityActive = false
            self.isShowingTerminal = false
            self.activeStartedAt = nil
            self.lastPublished = nil
        }
    }
}
