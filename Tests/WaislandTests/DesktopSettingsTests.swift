import XCTest
import AppKit
import Carbon.HIToolbox
@testable import Waisland

/// 各处「打开设置」都汇到主窗口的设置弹窗;Esc 只在弹窗所在窗口生效。测试里不开真窗口。
@MainActor
final class DesktopSettingsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
        suite = "DesktopSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeController(island: IslandViewModel,
                                presented: @escaping () -> Void) -> (MainWindowController, ActivationPolicyCoordinator) {
        let policy = ActivationPolicyCoordinator(defaults: defaults, initial: .accessory) { _ in }
        let controller = MainWindowController(center: island.center, island: island, policy: policy) { _ in
            presented()
        }
        return (controller, policy)
    }

    func testIslandOpenSettingsShowsMainWindowAtThatSection() {
        let island = IslandViewModel()
        var presented = 0
        let (controller, policy) = makeController(island: island) { presented += 1 }
        island.expand()

        island.openSettings(section: .agents)

        XCTAssertEqual(controller.navigation.settings, .agents)
        XCTAssertEqual(presented, 1, "要求打开主窗口")
        XCTAssertEqual(island.mode, .collapsed, "岛先收起让位")
        XCTAssertTrue(controller.surface.isOpen)
        XCTAssertEqual(policy.policy, .regular)
    }

    func testOpenWithoutSectionReturnsToLastSection() {
        let island = IslandViewModel()
        var presented = 0
        let (controller, _) = makeController(island: island) { presented += 1 }

        controller.surface.openSettings()
        XCTAssertEqual(controller.navigation.settings, .general, "第一次打开停在通用")

        controller.navigation.settings = .agents   // 在导航里点到「智能体」
        controller.navigation.closeSettings()
        XCTAssertNil(controller.navigation.settings)

        controller.surface.openSettings()
        XCTAssertEqual(controller.navigation.settings, .agents, "不指定分区时回到上次那页")

        island.openSettings(section: .model)   // composer 的「管理模型提供商…」
        XCTAssertEqual(controller.navigation.settings, .model)
        XCTAssertEqual(presented, 3)
    }

    func testEscapeClosesOnlyForItsOwnWindow() {
        let navigation = DesktopNavigation()
        navigation.settings = .agents
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                            styleMask: [.borderless], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                             styleMask: [.borderless], backing: .buffered, defer: true)
        let catcher = SettingsEscapeView()
        catcher.onEscape = { navigation.closeSettings() }
        host.contentView = catcher
        defer { catcher.stop() }
        let esc = SettingsEscapeView.escapeKeyCode

        XCTAssertFalse(catcher.handle(keyCode: 0, modifiers: [], eventWindow: host), "别的键不管")
        XCTAssertFalse(catcher.handle(keyCode: esc, modifiers: [], eventWindow: other), "别的窗口的 Esc 不管")
        XCTAssertFalse(catcher.handle(keyCode: esc, modifiers: .command, eventWindow: host))
        ActiveShortcutRecorder.current = (UUID(), {})
        XCTAssertFalse(catcher.handle(keyCode: esc, modifiers: [], eventWindow: host), "录快捷键时 Esc 归录制")
        ActiveShortcutRecorder.current = nil
        XCTAssertEqual(navigation.settings, .agents)

        XCTAssertTrue(catcher.handle(keyCode: esc, modifiers: [], eventWindow: host))
        XCTAssertNil(navigation.settings, "Esc 关掉设置")
    }

    func testPanelArrowShortcutMatching() {
        let manager = ShortcutManager.shared
        let arrowCmd: NSEvent.ModifierFlags = [.command, .numericPad, .function]

        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_UpArrow), modifiers: .command), .collapseLeft)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_DownArrow), modifiers: .command), .expandLeft)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_LeftArrow), modifiers: .command), .expandRight)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_RightArrow), modifiers: .command), .collapseRight)

        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_UpArrow), modifiers: arrowCmd), .collapseLeft)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_DownArrow), modifiers: arrowCmd), .expandLeft)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_LeftArrow), modifiers: arrowCmd), .expandRight)
        XCTAssertEqual(manager.panelDirection(keyCode: UInt16(kVK_RightArrow), modifiers: arrowCmd), .collapseRight)

        XCTAssertNil(manager.panelDirection(keyCode: UInt16(kVK_UpArrow), modifiers: [.command, .shift]))
        XCTAssertNil(manager.panelDirection(keyCode: UInt16(kVK_DownArrow), modifiers: [.command, .option]))
        XCTAssertNil(manager.panelDirection(keyCode: UInt16(kVK_LeftArrow), modifiers: [.command, .control]))
        XCTAssertNil(manager.panelDirection(keyCode: UInt16(kVK_RightArrow), modifiers: []))
        XCTAssertNil(manager.panelDirection(keyCode: UInt16(kVK_Space), modifiers: .command))
    }

    func testPanelArrowShortcutsControlLeftAndRightPanels() {
        let priorSidebar = UserDefaults.standard.object(forKey: MainWindowController.sidebarCollapsedKey)
        defer {
            if let priorSidebar {
                UserDefaults.standard.set(priorSidebar, forKey: MainWindowController.sidebarCollapsedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: MainWindowController.sidebarCollapsedKey)
            }
        }

        let island = IslandViewModel()
        let (controller, _) = makeController(island: island) {}
        controller.navigation.sidebarCollapsed = false
        controller.navigation.rightPanel.isCollapsed = true

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_UpArrow), modifiers: .command))
        XCTAssertTrue(controller.navigation.sidebarCollapsed)

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_DownArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.sidebarCollapsed)

        // 右侧面板三态逐档切换：收缩 ↔ 展开 ↔ 最大
        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_LeftArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.rightPanel.isCollapsed)
        XCTAssertFalse(controller.navigation.rightPanel.isMaximized)

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_LeftArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.rightPanel.isCollapsed)
        XCTAssertTrue(controller.navigation.rightPanel.isMaximized)

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_LeftArrow), modifiers: .command))
        XCTAssertTrue(controller.navigation.rightPanel.isMaximized)

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_RightArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.rightPanel.isCollapsed)
        XCTAssertFalse(controller.navigation.rightPanel.isMaximized, "最大时按 ⌘→ 先切回展开")

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_RightArrow), modifiers: .command))
        XCTAssertTrue(controller.navigation.rightPanel.isCollapsed, "展开后再按 ⌘→ 才收缩")
        XCTAssertFalse(controller.navigation.rightPanel.isMaximized)

        XCTAssertTrue(controller.applyPanelShortcut(keyCode: UInt16(kVK_RightArrow), modifiers: .command))
        XCTAssertTrue(controller.navigation.rightPanel.isCollapsed)

        controller.navigation.settings = .shortcuts
        XCTAssertFalse(controller.applyPanelShortcut(keyCode: UInt16(kVK_UpArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.sidebarCollapsed)
        controller.navigation.closeSettings()

        controller.surface.composerOverlay = .sessionPicker
        XCTAssertFalse(controller.applyPanelShortcut(keyCode: UInt16(kVK_LeftArrow), modifiers: .command))
        XCTAssertTrue(controller.navigation.rightPanel.isCollapsed)
        controller.surface.composerOverlay = .none

        ActiveShortcutRecorder.current = (UUID(), {})
        defer { ActiveShortcutRecorder.current = nil }
        XCTAssertFalse(controller.applyPanelShortcut(keyCode: UInt16(kVK_UpArrow), modifiers: .command))
        XCTAssertFalse(controller.navigation.sidebarCollapsed)
    }
}
