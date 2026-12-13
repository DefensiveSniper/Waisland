import Foundation
import ServiceManagement

/// Launch-at-login for the main app, via `SMAppService` (macOS 13+). The status is
/// owned by the system (not UserDefaults), so the 通用 → 登录时打开 toggle reads/writes
/// it directly. Registration targets the running bundle, so it works from `build/`
/// during development too.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func setEnabled(_ on: Bool) -> Bool {
        do {
            if on {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
            return true
        } catch {
            NSLog("[WAI] login item \(on ? "register" : "unregister") failed: \(error)")
            return false
        }
    }
}
