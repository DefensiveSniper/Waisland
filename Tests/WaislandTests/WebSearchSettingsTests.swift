import XCTest
@testable import Waisland

/// 联网搜索设置 → 内核环境变量的下发契约。
///
/// 这层一旦断掉，症状是「内核以为没配 provider」——而按反幻觉设计，工具此时会明确回报
/// 不可用，用户只会看到搜索用不了，很难联想到是下发链路的问题，故用测试钉住。
final class WebSearchSettingsTests: XCTestCase {
    private let keys = [
        SettingsKeys.webSearchEnabled,
        SettingsKeys.webSearchProviders,
        SettingsKeys.webSearchGoogleURL,
        SettingsKeys.webSearchGoogleModel,
        SettingsKeys.webSearchBraveURL,
        SettingsKeys.webSearchDoubaoURL,
        SettingsKeys.webSearchHostedModels,
    ]

    override func setUp() {
        super.setUp()
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() {
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        super.tearDown()
    }

    func testDisabledSwitchInjectsNothing() {
        UserDefaults.standard.set(false, forKey: SettingsKeys.webSearchEnabled)
        var env: [String: String] = [:]
        WebSearchSettings.apply(to: &env)
        XCTAssertTrue(env.isEmpty, "总开关关闭时不应下发任何搜索环境变量")
    }

    func testProviderOrderFallsBackToDefault() {
        UserDefaults.standard.set(true, forKey: SettingsKeys.webSearchEnabled)
        var env: [String: String] = [:]
        WebSearchSettings.apply(to: &env)
        XCTAssertEqual(env["WAI_WEB_SEARCH_PROVIDERS"], SettingsKeys.defaultWebSearchProviders)
    }

    func testCustomOrderAndOverridesAreForwarded() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: SettingsKeys.webSearchEnabled)
        defaults.set("doubao,brave", forKey: SettingsKeys.webSearchProviders)
        defaults.set("https://brave.example/ctx", forKey: SettingsKeys.webSearchBraveURL)
        defaults.set("gpt-5.,claude-opus-5", forKey: SettingsKeys.webSearchHostedModels)

        var env: [String: String] = [:]
        WebSearchSettings.apply(to: &env)

        XCTAssertEqual(env["WAI_WEB_SEARCH_PROVIDERS"], "doubao,brave")
        XCTAssertEqual(env["WAI_WEB_SEARCH_BRAVE_ENDPOINT"], "https://brave.example/ctx")
        XCTAssertEqual(env["WAI_WEB_SEARCH_HOSTED_MODELS"], "gpt-5.,claude-opus-5")
        // 未设置的端点不应下发空串——内核据「有没有该变量」决定是否覆盖官方默认。
        XCTAssertNil(env["WAI_WEB_SEARCH_DOUBAO_ENDPOINT"])
    }

    /// Key 只能走环境变量。若哪天有人改成 `-c` 参数，`ps` 就能看到明文。
    func testFeatureOverrideIsAConfigFlagNotAKey() {
        XCTAssertEqual(WebSearchSettings.featureOverride, "features.standalone_web_search")
    }

    func testDefaultProviderOrderPutsGoogleFirst() {
        XCTAssertEqual(SettingsKeys.defaultWebSearchProviders, "google,brave,doubao")
        XCTAssertEqual(WebSearchSettings.normalizedOrder(nil), ["google", "brave", "doubao"])
        XCTAssertEqual(WebSearchSettings.normalizedOrder("brave,doubao"), ["google", "brave", "doubao"])
        XCTAssertEqual(WebSearchSettings.normalizedOrder("doubao,brave"), ["google", "doubao", "brave"])
        XCTAssertEqual(WebSearchSettings.normalizedOrder("brave,google,doubao"), ["brave", "google", "doubao"])
        XCTAssertEqual(WebSearchSettings.normalizedOrder("doubao,brave,google"), ["doubao", "brave", "google"])
    }

    func testGoogleOverridesAndProviderLabel() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: SettingsKeys.webSearchEnabled)
        defaults.set("https://google-proxy.example", forKey: SettingsKeys.webSearchGoogleURL)
        defaults.set("gemini-3.5-flash-lite", forKey: SettingsKeys.webSearchGoogleModel)

        var env: [String: String] = [:]
        WebSearchSettings.apply(to: &env)

        XCTAssertEqual(env["WAI_WEB_SEARCH_GOOGLE_ENDPOINT"], "https://google-proxy.example")
        XCTAssertEqual(env["WAI_WEB_SEARCH_GOOGLE_MODEL"], "gemini-3.5-flash-lite")
        XCTAssertEqual(AppServerBridge.webSearchProviderLabel("google"), "Google")
    }
}
