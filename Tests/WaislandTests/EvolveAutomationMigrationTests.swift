import XCTest
@testable import Waisland

final class EvolveAutomationMigrationTests: XCTestCase {
    /// 已明确保存的关闭状态不能被旧 LaunchAgent 覆盖。
    func testSavedDisabledPreferenceWinsOverLegacyAgent() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: SettingsKeys.evolveEnabled)
        defaults.set(false, forKey: SettingsKeys.evolveAutomationEnabled)

        EvolveAutomationScheduler.migrateLegacyPreference(
            in: defaults,
            legacyInstalled: true
        )

        XCTAssertFalse(defaults.bool(forKey: SettingsKeys.evolveAutomationEnabled))
        XCTAssertTrue(defaults.bool(forKey: SettingsKeys.evolveAutomationMigrated))
    }

    /// 首次升级且旧任务存在时，未保存的新开关继承原来的总闸状态。
    func testUnsavedPreferenceInheritsLegacyEnabledStateOnce() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: SettingsKeys.evolveEnabled)

        EvolveAutomationScheduler.migrateLegacyPreference(
            in: defaults,
            legacyInstalled: true
        )

        XCTAssertTrue(defaults.bool(forKey: SettingsKeys.evolveAutomationEnabled))
        XCTAssertTrue(defaults.bool(forKey: SettingsKeys.evolveAutomationMigrated))
    }

    /// 首次升级没有旧任务也应关闭迁移窗口，后续残留 plist 不得再继承状态。
    func testAbsentLegacyAgentClosesMigrationWindow() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: SettingsKeys.evolveEnabled)

        EvolveAutomationScheduler.migrateLegacyPreference(
            in: defaults,
            legacyInstalled: false
        )
        EvolveAutomationScheduler.migrateLegacyPreference(
            in: defaults,
            legacyInstalled: true
        )

        XCTAssertNil(defaults.object(forKey: SettingsKeys.evolveAutomationEnabled))
        XCTAssertTrue(defaults.bool(forKey: SettingsKeys.evolveAutomationMigrated))
    }

    /// 为每个测试创建隔离的 UserDefaults 域，避免污染应用和其他测试。
    private func makeDefaults() -> UserDefaults {
        let suite = "EvolveAutomationMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
