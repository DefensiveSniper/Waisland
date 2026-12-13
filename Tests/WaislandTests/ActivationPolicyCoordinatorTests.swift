import XCTest
import AppKit
@testable import Waisland

/// 激活策略只由协调器切换:主窗口开着是普通 app,关了按开关决定回不回纯岛。
@MainActor
final class ActivationPolicyCoordinatorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var applied: [NSApplication.ActivationPolicy] = []

    override func setUp() {
        super.setUp()
        suite = "ActivationPolicyCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        applied = []
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeCoordinator() -> ActivationPolicyCoordinator {
        ActivationPolicyCoordinator(defaults: defaults, initial: .accessory) { [unowned self] in
            self.applied.append($0)
        }
    }

    func testMainWindowOpenIsRegularAndClosingReturnsToIsland() {
        let coordinator = makeCoordinator()
        coordinator.windowDidOpen(.main)
        XCTAssertEqual(coordinator.policy, .regular)
        coordinator.windowDidClose(.main)
        XCTAssertEqual(coordinator.policy, .accessory, "开关默认开:关掉主窗口回到纯岛")
        XCTAssertEqual(applied, [.regular, .accessory])
    }

    func testReopeningDoesNotReapplyTheSamePolicy() {
        let coordinator = makeCoordinator()
        coordinator.windowDidOpen(.main)
        coordinator.windowDidOpen(.main)
        XCTAssertEqual(coordinator.policy, .regular)
        coordinator.windowDidClose(.main)
        XCTAssertEqual(coordinator.policy, .accessory)
        XCTAssertEqual(applied, [.regular, .accessory], "策略没变时不重复设置")
    }

    func testSwitchOffKeepsRegularAfterClosing() {
        defaults.set(false, forKey: ActivationPolicyCoordinator.returnToIslandKey)
        let coordinator = makeCoordinator()
        coordinator.windowDidOpen(.main)
        coordinator.windowDidClose(.main)
        XCTAssertEqual(coordinator.policy, .regular)

        defaults.set(true, forKey: ActivationPolicyCoordinator.returnToIslandKey)
        coordinator.update()
        XCTAssertEqual(coordinator.policy, .accessory, "开关打开后重算立即回到纯岛")
    }

    func testClosingAWindowThatWasNeverOpenedChangesNothing() {
        let coordinator = makeCoordinator()
        coordinator.windowDidClose(.main)
        XCTAssertEqual(coordinator.policy, .accessory)
        XCTAssertTrue(applied.isEmpty)
    }
}
