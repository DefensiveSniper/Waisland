import XCTest
@testable import Waisland

/// 锁定「蒸馏模型」的取舍:整块要么全用要么全不用,不逐字段混搭。
/// 半套配置会拼出 Key 与端点不匹配的 Provider,失败还很难查。
final class ToolModelEnvironmentTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "wai.tests.\(UUID().uuidString)")
        KeychainStore.bypass = true   // 测试进程不碰钥匙串(否则弹授权框)
    }

    override func tearDown() {
        KeychainStore.bypass = false
        super.tearDown()
    }

    /// 未配置蒸馏 Provider → 整块回落到对话模型(保持本功能上线前的行为)。
    func testFallsBackToConversationWhenUnconfigured() {
        defaults.set("claude-opus-5", forKey: SettingsKeys.model)
        defaults.set("https://conv.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("anthropic", forKey: SettingsKeys.wireApi)

        var env: [String: String] = [:]
        ToolModelEnvironment.applyDistill(to: &env, defaults: defaults)

        XCTAssertEqual(env["WAI_EVOLVE_REFINE_MODEL"], "claude-opus-5")
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_BASE_URL"], "https://conv.example/v1")
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_WIRE_API"], "anthropic")
    }

    /// 填了蒸馏 Base URL → 整块用蒸馏那份,不再受对话模型(以及岛上切会话模型)影响。
    func testDistillProviderOverridesConversationEntirely() {
        defaults.set("grok-3-mini", forKey: SettingsKeys.model)          // 会话临时切到便宜模型
        defaults.set("https://conv.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("responses", forKey: SettingsKeys.wireApi)
        defaults.set("https://distill.example/v1", forKey: SettingsKeys.distillBaseURL)
        defaults.set("claude-opus-5", forKey: SettingsKeys.distillModel)
        defaults.set("anthropic", forKey: SettingsKeys.distillWireApi)

        var env: [String: String] = [:]
        ToolModelEnvironment.applyDistill(to: &env, defaults: defaults)

        XCTAssertEqual(env["WAI_EVOLVE_REFINE_MODEL"], "claude-opus-5")
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_BASE_URL"], "https://distill.example/v1")
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_WIRE_API"], "anthropic")
    }

    /// 只填 Base URL 不填模型 → 走蒸馏端点 + 该 Provider 默认模型,**不回捡对话模型名**
    /// (对话模型名多半在另一个网关上不存在)。
    func testDistillBaseWithoutModelDoesNotBorrowConversationModel() {
        defaults.set("gpt-5.5", forKey: SettingsKeys.model)
        defaults.set("https://distill.example/v1", forKey: SettingsKeys.distillBaseURL)

        var env: [String: String] = [:]
        ToolModelEnvironment.applyDistill(to: &env, defaults: defaults)

        XCTAssertNil(env["WAI_EVOLVE_REFINE_MODEL"])
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_BASE_URL"], "https://distill.example/v1")
    }

    /// 只填模型名不填 Base URL:视为未配置整块 → 仍回落对话模型。语义是「要么全用要么
    /// 全不用」,不允许出现模型来自蒸馏、端点来自对话的混搭。
    func testDistillModelWithoutBaseURLIsIgnored() {
        defaults.set("gpt-5.5", forKey: SettingsKeys.model)
        defaults.set("https://conv.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("claude-opus-5", forKey: SettingsKeys.distillModel)

        var env: [String: String] = [:]
        ToolModelEnvironment.applyDistill(to: &env, defaults: defaults)

        XCTAssertEqual(env["WAI_EVOLVE_REFINE_MODEL"], "gpt-5.5")
        XCTAssertEqual(env["WAI_EVOLVE_REFINE_BASE_URL"], "https://conv.example/v1")
    }
}
