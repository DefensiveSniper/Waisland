import Foundation
import UIKit
#if ENABLE_APNS
import UserNotifications
#endif

/// 可选 APNs 远程唤醒桥接：默认由 ENABLE_APNS 编译条件关闭，不阻塞免费个人签名构建。
@MainActor
final class APNsPushCoordinator {
    static let shared = APNsPushCoordinator()

    #if ENABLE_APNS
    static let isCompiledEnabled = true
    #else
    static let isCompiledEnabled = false
    #endif

    private(set) var deviceTokenHex: String?
    var onTokenReady: ((String) -> Void)?

    private init() {}

    func registerIfEnabled() {
        #if ENABLE_APNS
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            guard granted else { return }
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }

    func didRegisterDeviceToken(_ tokenData: Data) {
        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        deviceTokenHex = hex
        onTokenReady?(hex)
    }
}
