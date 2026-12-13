import AppKit
import UserNotifications

/// System notifications for WAI status. WAI runs in the notch as an accessory app;
/// when a turn finishes (or fails, or needs approval) while you're looking at
/// another window, a macOS notification taps you on the shoulder. Gated by the
/// 通知 settings page. Safe to call from anywhere — no-ops without a bundle id
/// (e.g. `swift run`) where UNUserNotificationCenter is unavailable.
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private let defaults = UserDefaults.standard

    /// 点击通知跳转到对应会话用（AppDelegate 启动时注入，与 EventKitHTTPServer.island 同款模式）。
    @MainActor weak var island: IslandViewModel?

    /// 系统通知中心的唯一安全入口：进程有真实 app bundle 时返回 `.current()`，
    /// 否则返回 nil。裸二进制（swift run / WAI_SNAPSHOT_DIR 快照 / 自检）没有
    /// bundle id，直接碰 `.current()` 会抛 NSInternalInconsistencyException
    /// （bundleProxyForCurrentProcess is nil）当场崩溃——所有触点（本管理器、
    /// 设置 ▸ 权限 的 CapabilityChecker 等）都必须经由这里。
    static var safeCenter: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier != nil ? .current() : nil
    }

    private var center: UNUserNotificationCenter? { Self.safeCenter }

    /// Wire up the delegate (so banners show while the app is active) and, if
    /// notifications are already enabled, make sure we hold authorization.
    func configure() {
        guard let center else { return }
        center.delegate = self
        if defaults.bool(forKey: SettingsKeys.notifEnabled) { requestAuthorization() }
    }

    func requestAuthorization(_ completion: ((Bool) -> Void)? = nil) {
        guard let center else { completion?(false); return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { completion?(granted) }
        }
    }

    // MARK: - Event hooks (called from the view model)
    // 多会话：`sessionTitle` 非空时标题带会话名（「查竞品」已完成）分清是谁的事；
    // `threadID` 进 userInfo（点击跳转定位）+ threadIdentifier（同会话的通知在通知中心堆叠）；
    // `sessionIsBackground` = 该事件所属会话此刻不在任何界面上可见（`SessionCenter.isOnScreen` 为假），参与「仅在后台时提醒」判定（见 `gate`）。
    // 单会话时前两参传 nil、第三参恒 false，标题与行为同单会话时代。

    func notifyDone(summary: String, sessionTitle: String? = nil, threadID: String? = nil,
                    sessionIsBackground: Bool = false) {
        guard gate(SettingsKeys.notifOnDone, sessionIsBackground) else { return }
        post(title: titled("已完成", sessionTitle),
             body: oneLine(summary, fallback: "回复已就绪"), threadID: threadID,
             chimeKey: SettingsKeys.soundDone)
    }

    func notifyError(message: String, sessionTitle: String? = nil, threadID: String? = nil,
                     sessionIsBackground: Bool = false) {
        guard gate(SettingsKeys.notifOnError, sessionIsBackground) else { return }
        post(title: titled("出错了", sessionTitle),
             body: oneLine(message, fallback: "出现异常"), threadID: threadID,
             chimeKey: SettingsKeys.soundError)
    }

    func notifyApproval(command: String, sessionTitle: String? = nil, threadID: String? = nil,
                        sessionIsBackground: Bool = false) {
        guard gate(SettingsKeys.notifOnApproval, sessionIsBackground) else { return }
        post(title: titled("需要批准", sessionTitle),
             body: oneLine(command, fallback: "有一个操作等待你确认"), threadID: threadID,
             chimeKey: "")   // approval 芯片音无分开关,仅随声音总开关
    }

    /// agent 用 request_user_input 工具向你提问时（计划模式常见）——你可能切到别处了，提醒一下。
    func notifyUserInput(question: String, sessionTitle: String? = nil, threadID: String? = nil,
                         sessionIsBackground: Bool = false) {
        guard gate(SettingsKeys.notifOnUserInput, sessionIsBackground) else { return }
        post(title: titled("想了解一些信息", sessionTitle),
             body: oneLine(question, fallback: "有问题等待你回答"), threadID: threadID,
             chimeKey: "")   // 问答卡与 approval 共用芯片音,同上
    }

    /// 知识库投稿等你确认:批准/拒绝在设置页做,点通知回到主会话。与审批同一个分开关。
    func notifyWikiHeld(body: String, threadID: String? = nil, sessionIsBackground: Bool = false) {
        guard gate(SettingsKeys.notifOnApproval, sessionIsBackground) else { return }
        post(title: "知识库有投稿等你确认", body: oneLine(body, fallback: "有一条投稿等你确认"),
             threadID: threadID, chimeKey: "")
    }

    /// 标题组装：多会话带会话名「查竞品」已完成；单会话保持 WAI 已完成。
    private func titled(_ base: String, _ sessionTitle: String?) -> String {
        if let sessionTitle, !sessionTitle.isEmpty { return "「\(sessionTitle)」\(base)" }
        return "WAI \(base)"
    }

    /// The 发送测试通知 button — bypasses event/background gating, still requests
    /// permission if needed so the user sees something.
    func sendTest() {
        requestAuthorization { [weak self] _ in
            self?.post(title: "WAI", body: "这是一条测试通知 — 通知工作正常 ✅", force: true)
        }
    }

    // MARK: - Gating

    /// Master switch + per-event toggle + "only when backgrounded" all pass?
    /// 打扰不会翻倍成「双响」：同刻的芯片音与通知声由 `chime(for:)` 去重，此处只放行横幅。
    private func gate(_ eventKey: String, _ sessionIsBackground: Bool) -> Bool {
        Self.shouldNotify(enabled: defaults.bool(forKey: SettingsKeys.notifEnabled),
                          eventEnabled: defaults.bool(forKey: eventKey),
                          onlyWhenBackground: defaults.bool(forKey: SettingsKeys.notifOnlyWhenBackground),
                          sessionOnScreen: !sessionIsBackground)
    }

    /// 「仅在后台时提醒」只看会话此刻是否在某个界面上可见(岛展开着显示它,或主窗口开着、未被挡住且选中它)。
    /// 不看 app 是否前台:岛唤起不激活 app,用 `NSApp.isActive` 会让正看着的岛也弹横幅。
    static func shouldNotify(enabled: Bool, eventEnabled: Bool, onlyWhenBackground: Bool,
                             sessionOnScreen: Bool) -> Bool {
        guard enabled, eventEnabled else { return false }
        return !onlyWhenBackground || !sessionOnScreen
    }

    /// 通知声音与岛内芯片音的去重:同一事件 ViewModel 会同刻播芯片音(SoundPlayer)并发本通知,
    /// 两边都带声就是用户听到的「双响」。chimeKey 描述该事件的芯片音开关:传 sound* 分开关键 =
    /// 总开关+分开关都开时芯片音会响 → 通知静音(仅横幅);传 "" = 该芯片音只随总开关;传 nil
    /// (如测试通知)= 无对应芯片音,通知恒带系统提示音。芯片音被关掉时保留系统音兜底,通知仍有声。
    /// 注:后台会话且「后台会话提示音」关时芯片音也不响,此处不再兜系统音——用户关它就是要静。
    private func chime(for chimeKey: String?) -> UNNotificationSound? {
        guard let chimeKey else { return .default }
        guard defaults.bool(forKey: SettingsKeys.soundEnabled) else { return .default }
        if !chimeKey.isEmpty, !defaults.bool(forKey: chimeKey) { return .default }
        return nil
    }

    private func post(title: String, body: String, force: Bool = false, threadID: String? = nil,
                      chimeKey: String? = nil) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = chime(for: chimeKey)
        if let threadID, !threadID.isEmpty {
            content.userInfo = ["waiThreadID": threadID]   // 点击跳转的定位锚
            content.threadIdentifier = threadID            // 同会话的通知在通知中心堆叠
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request)
    }

    private func oneLine(_ text: String, fallback: String) -> String {
        let flat = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = flat.isEmpty ? fallback : flat
        return stripped.count > 120 ? String(stripped.prefix(120)) + "…" : stripped
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Show the banner even when Waisland is the active app (otherwise foreground
    /// notifications are silently suppressed by macOS).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// 点击通知 → 激活 app、展开岛并切到对应会话（已回收的按线程 id 从磁盘恢复）。
    /// 回调在系统线程，跳转逻辑整体 hop 到主 actor。
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let threadID = response.notification.request.content.userInfo["waiThreadID"] as? String
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            if let threadID, let island = self.island {
                island.revealSession(threadID: threadID)
            } else {
                self.island?.expand()
            }
        }
        completionHandler()
    }
}
