import Foundation
import Observation
import UIKit
@preconcurrency import UserNotifications
import WaiMobileCore

/// 从系统通知回调提取的可跨隔离域传递动作载荷。
struct NotificationResponseAction: Sendable {
    let actionIdentifier: String
    let notificationIdentifier: String
    let categoryIdentifier: String?
    let targetId: String?
    let entityId: String?
    let replyText: String?
}

/// iOS 本地通知与 Apple Watch 镜像协调器：负责权限、交互动作分类、去重落盘、自动撤回与角标同步。
@MainActor
@Observable
final class LocalNotificationCoordinator: NSObject {
    static let shared = LocalNotificationCoordinator()

    enum ActionID {
        static let approvalAllow = "WAI_APPROVAL_ALLOW"
        static let approvalDeny = "WAI_APPROVAL_DENY"
        static let wikiApprove = "WAI_WIKI_APPROVE"
        static let wikiReject = "WAI_WIKI_REJECT"
        static let credentialDefer = "WAI_CREDENTIAL_DEFER"
        static let quickReply = "WAI_QUICK_REPLY"
    }

    private enum DefaultsKey {
        static let enabled = "wai.mobile.notifications.enabled"
        static let approvals = "wai.mobile.notifications.approvals"
        static let replies = "wai.mobile.notifications.replies"
        static let notifiedIDs = "wai.mobile.notifications.notifiedIDs"
    }

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var lastStatusNote: String?

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.enabled)
            if isEnabled {
                Task { await requestAuthorizationIfNeeded() }
            } else {
                clearAllDeliveredAndBadge()
            }
        }
    }

    var notifyApprovalsAndInputs: Bool {
        didSet { UserDefaults.standard.set(notifyApprovalsAndInputs, forKey: DefaultsKey.approvals) }
    }

    var notifyRepliesAndRuns: Bool {
        didSet { UserDefaults.standard.set(notifyRepliesAndRuns, forKey: DefaultsKey.replies) }
    }

    var onAction: ((NotificationResponseAction) async -> Void)? {
        didSet {
            if let pending = pendingAction, let handler = onAction {
                pendingAction = nil
                Task { @MainActor in await handler(pending) }
            }
        }
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional
    }

    private var planner: WaiNotificationPlanner
    private var lastBadgeCount: Int?
    private var pendingAction: NotificationResponseAction?

    private override init() {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.object(forKey: DefaultsKey.enabled) == nil
            ? true : defaults.bool(forKey: DefaultsKey.enabled)
        self.notifyApprovalsAndInputs = defaults.object(forKey: DefaultsKey.approvals) == nil
            ? true : defaults.bool(forKey: DefaultsKey.approvals)
        self.notifyRepliesAndRuns = defaults.object(forKey: DefaultsKey.replies) == nil
            ? true : defaults.bool(forKey: DefaultsKey.replies)
        let persisted = defaults.stringArray(forKey: DefaultsKey.notifiedIDs) ?? []
        self.planner = WaiNotificationPlanner(persistedNotifiedIDs: persisted)
        super.init()
    }

    /// 必须在 didFinishLaunchingWithOptions 返回前调用，确保冷启动与 Watch 通知按钮回调不丢失。
    func configureAtLaunch() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerCategories(on: center)
        Task { await refreshAuthorizationStatus() }
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    @discardableResult
    func requestAuthorizationIfNeeded() async -> Bool {
        await refreshAuthorizationStatus()
        switch authorizationStatus {
        case .authorized, .provisional:
            return true
        case .denied:
            lastStatusNote = "系统通知未开启，请前往 iOS 设置 ▸ WAI 允许通知"
            return false
        case .notDetermined, .ephemeral:
            do {
                let granted = try await UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert, .sound, .badge])
                await refreshAuthorizationStatus()
                if !granted {
                    lastStatusNote = "未授予通知权限，锁屏与手表镜像提醒已暂停"
                } else {
                    lastStatusNote = nil
                }
                return granted
            } catch {
                lastStatusNote = "请求通知权限失败：\(error.localizedDescription)"
                return false
            }
        @unknown default:
            return false
        }
    }

    func process(
        event: IslandEvent,
        inbox: BridgeInboxState,
        transcripts: BridgeTranscriptReducer,
        isBackgroundWake: Bool,
        nowMs: Int64
    ) {
        let prefs = WaiNotificationPreferences(
            isEnabled: isEnabled,
            notifyApprovalsAndInputs: notifyApprovalsAndInputs,
            notifyRepliesAndRuns: notifyRepliesAndRuns
        )
        let plan = planner.plan(
            event: event,
            inbox: inbox,
            transcripts: transcripts,
            preferences: prefs,
            isBackgroundWake: isBackgroundWake,
            nowMs: nowMs
        )
        persistNotifiedIDs()

        if !plan.removeIdentifiers.isEmpty {
            removeNotifications(identifiers: plan.removeIdentifiers)
        }

        if isEnabled, isAuthorized {
            // 仅在 App 不处于前台活跃态（锁屏或切到后台）时发本地通知，避免遮挡当前对话并确保镜像至 Apple Watch。
            let isAppActive = UIApplication.shared.applicationState == .active
            if !isAppActive || isBackgroundWake {
                for draft in plan.post {
                    post(draft: draft)
                }
            }
        }

        updateBadge(count: inbox.pendingCount)
    }

    func removeNotification(identifier: String) {
        removeNotifications(identifiers: [identifier])
    }

    func removeNotifications(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func updateBadge(count: Int) {
        guard isAuthorized else { return }
        let clamped = max(0, isEnabled ? count : 0)
        guard lastBadgeCount != clamped else { return }
        lastBadgeCount = clamped
        Task {
            try? await UNUserNotificationCenter.current().setBadgeCount(clamped)
        }
    }

    func clearAllDeliveredAndBadge() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        lastBadgeCount = 0
        Task { try? await center.setBadgeCount(0) }
    }

    func resetOnUnpair() {
        planner.reset()
        UserDefaults.standard.removeObject(forKey: DefaultsKey.notifiedIDs)
        clearAllDeliveredAndBadge()
    }

    /// 延迟 5 秒发送测试通知，留出按下锁屏键的时间以便直接验证 Apple Watch 震动镜像与回复按钮。
    func scheduleMirrorTestNotification() {
        Task {
            let granted = await requestAuthorizationIfNeeded()
            guard granted else { return }

            let content = UNMutableNotificationContent()
            content.title = "WAI · 手表镜像测试"
            content.body = "锁屏时本通知会自动镜像到 Apple Watch 并震动提醒，可下拉或抬腕直接测试回复。"
            content.sound = .default
            content.interruptionLevel = .active
            content.categoryIdentifier = WaiNotificationCategory.reply.rawValue
            content.threadIdentifier = "wai.test"
            content.userInfo = [
                "category": WaiNotificationCategory.reply.rawValue,
                "isTest": true,
            ]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
            let req = UNNotificationRequest(
                identifier: "wai.test.\(UUID().uuidString)",
                content: content,
                trigger: trigger
            )
            do {
                try await UNUserNotificationCenter.current().add(req)
                lastStatusNote = "已安排 5 秒后推送，现在锁屏即可在 Apple Watch 收到震动提醒"
            } catch {
                lastStatusNote = "发送测试通知失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 内部实现

    private func registerCategories(on center: UNUserNotificationCenter) {
        let allowAction = UNNotificationAction(
            identifier: ActionID.approvalAllow,
            title: "允许",
            options: [.authenticationRequired]
        )
        let denyAction = UNNotificationAction(
            identifier: ActionID.approvalDeny,
            title: "拒绝",
            options: [.destructive, .authenticationRequired]
        )
        let approvalCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.approval.rawValue,
            actions: [allowAction, denyAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let wikiApprove = UNNotificationAction(
            identifier: ActionID.wikiApprove,
            title: "收录",
            options: [.authenticationRequired]
        )
        let wikiReject = UNNotificationAction(
            identifier: ActionID.wikiReject,
            title: "拒绝",
            options: [.destructive, .authenticationRequired]
        )
        let wikiCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.wikiHeld.rawValue,
            actions: [wikiApprove, wikiReject],
            intentIdentifiers: [],
            options: []
        )

        let credDefer = UNNotificationAction(
            identifier: ActionID.credentialDefer,
            title: "稍后回 Mac 处理",
            options: []
        )
        let credCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.restrictedCredential.rawValue,
            actions: [credDefer],
            intentIdentifiers: [],
            options: []
        )

        let quickReply = UNTextInputNotificationAction(
            identifier: ActionID.quickReply,
            title: "回复",
            options: [],
            textInputButtonTitle: "发送",
            textInputPlaceholder: "回复 WAI…"
        )
        let replyCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.reply.rawValue,
            actions: [quickReply],
            intentIdentifiers: [],
            options: []
        )

        let questionCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.question.rawValue,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        let ticketCategory = UNNotificationCategory(
            identifier: WaiNotificationCategory.ticket.rawValue,
            actions: [],
            intentIdentifiers: [],
            options: []
        )

        center.setNotificationCategories([
            approvalCategory,
            wikiCategory,
            credCategory,
            replyCategory,
            questionCategory,
            ticketCategory,
        ])
    }

    private func post(draft: WaiNotificationDraft) {
        let content = UNMutableNotificationContent()
        content.title = draft.title
        if let subtitle = draft.subtitle {
            content.subtitle = subtitle
        }
        content.body = draft.body
        content.sound = .default
        content.interruptionLevel = .active
        content.categoryIdentifier = draft.category.rawValue
        content.threadIdentifier = draft.threadIdentifier

        var info: [String: Any] = ["category": draft.category.rawValue]
        if let targetId = draft.targetId { info["targetId"] = targetId }
        if let entityId = draft.entityId { info["entityId"] = entityId }
        content.userInfo = info

        let request = UNNotificationRequest(identifier: draft.identifier, content: content, trigger: nil)
        Task {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func persistNotifiedIDs() {
        UserDefaults.standard.set(planner.notifiedIDs, forKey: DefaultsKey.notifiedIDs)
    }

    private func handleNotificationResponse(_ action: NotificationResponseAction) async {
        if action.notificationIdentifier.hasPrefix("wai.test.") {
            if let text = action.replyText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                lastStatusNote = "测试回复已回传 iPhone：\(text)"
            } else {
                lastStatusNote = "测试通知交互正常"
            }
            return
        }
        if let handler = onAction {
            await handler(action)
        } else {
            pendingAction = action
        }
    }
}

extension LocalNotificationCoordinator: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let isTest = notification.request.identifier.hasPrefix("wai.test.")
        return isTest ? [.banner, .sound, .list] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let action = NotificationResponseAction(
            actionIdentifier: response.actionIdentifier,
            notificationIdentifier: response.notification.request.identifier,
            categoryIdentifier: content.userInfo["category"] as? String ?? content.categoryIdentifier,
            targetId: content.userInfo["targetId"] as? String,
            entityId: content.userInfo["entityId"] as? String,
            replyText: (response as? UNTextInputNotificationResponse)?.userText
        )
        await handleNotificationResponse(action)
    }
}
