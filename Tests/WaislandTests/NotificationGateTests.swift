import XCTest
@testable import Waisland

/// 「仅在后台时提醒」:会话此刻在任一界面上看得见就不发系统横幅。
@MainActor
final class NotificationGateTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    func testNotificationGateMatrix() {
        typealias N = NotificationManager
        for onScreen in [false, true] {
            XCTAssertFalse(N.shouldNotify(enabled: false, eventEnabled: true, onlyWhenBackground: true,
                                          sessionOnScreen: onScreen), "总开关关")
            XCTAssertFalse(N.shouldNotify(enabled: true, eventEnabled: false, onlyWhenBackground: true,
                                          sessionOnScreen: onScreen), "事件开关关")
            XCTAssertTrue(N.shouldNotify(enabled: true, eventEnabled: true, onlyWhenBackground: false,
                                         sessionOnScreen: onScreen), "不限后台时一律提醒")
        }
        XCTAssertTrue(N.shouldNotify(enabled: true, eventEnabled: true, onlyWhenBackground: true,
                                     sessionOnScreen: false))
        XCTAssertFalse(N.shouldNotify(enabled: true, eventEnabled: true, onlyWhenBackground: true,
                                      sessionOnScreen: true))
    }

    /// 「仅在后台时提醒」开着时,各界面状态下一轮结束发不发横幅。
    func testBannerFollowsWhatIsOnScreen() {
        let island = IslandViewModel()
        let window = SurfaceState(center: island.center)
        let center = island.center
        let main = center.mainChat
        func banner(_ chat: ChatSession) -> Bool {
            NotificationManager.shouldNotify(enabled: true, eventEnabled: true, onlyWhenBackground: true,
                                             sessionOnScreen: center.isOnScreen(chat))
        }
        window.isOpen = false   // 主窗口还没开

        island.mode = .expanded
        XCTAssertFalse(banner(main), "岛展开正显示它:⌥Space 不激活 app 也不该弹横幅")
        island.mode = .collapsed
        XCTAssertTrue(banner(main), "岛收着,虽仍选中它也看不见")

        window.newConversation()
        let side = window.selectedChat
        island.mode = .expanded
        XCTAssertTrue(banner(side), "岛展开但显示的是别的会话")

        window.isOpen = true
        window.isFocused = true
        XCTAssertFalse(banner(side), "主窗口开着、聚焦且选中它")
        window.isOpen = false   // 最小化或被完全挡住
        XCTAssertTrue(banner(side), "主窗口最小化或被挡住")
    }
}
