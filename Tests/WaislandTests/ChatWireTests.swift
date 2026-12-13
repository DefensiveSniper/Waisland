import XCTest
@testable import Waisland

/// Chat Completions 协议（wire_api = "chat"）在设置层的行为，以及 Gemini 原生协议下线后的旧值迁移。
final class ChatWireTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "wai.tests.\(UUID().uuidString)")
        KeychainStore.bypass = true
    }

    override func tearDown() {
        KeychainStore.bypass = false
        super.tearDown()
    }

    /// 选中 chat 提供商的模型作对话模型 → 回写给内核的旧键协议是 chat、地址原样。
    func testChatProviderSyncsWireForKernel() {
        let p = ModelProvider(name: "deepseek", baseURL: "https://api.deepseek.com/v1", wireApi: "chat",
                              models: ["deepseek-chat"], enabled: ["deepseek-chat"])
        ModelProviderStore.save([p], defaults: defaults)
        ModelRoles.select(.chat, providerID: p.id, model: "deepseek-chat", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "chat")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.baseURL), "https://api.deepseek.com/v1")
    }

    /// 已存的 gemini 协议改成 chat：网关的 /v1beta 回到 /v1，Google 官方换到 /v1beta/openai；
    /// 没有旧值时什么都不改。
    func testGeminiWireRetirement() {
        defaults.set("gemini", forKey: SettingsKeys.wireApi)
        defaults.set("https://cpa.example/v1beta", forKey: SettingsKeys.baseURL)
        let gateway = ModelProvider(name: "cpa", baseURL: "https://cpa.example/v1", wireApi: "gemini")
        let google = ModelProvider(name: "google", baseURL: "https://generativelanguage.googleapis.com/v1",
                                   wireApi: ModelProvider.autoWire)
        let other = ModelProvider(name: "ds", baseURL: "https://api.deepseek.com/v1", wireApi: "chat")
        ModelProviderStore.save([gateway, google, other], defaults: defaults)

        GeminiWireRetirement.run(defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "chat")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.baseURL), "https://cpa.example/v1")
        let saved = ModelProviderStore.load(defaults: defaults)
        XCTAssertEqual(saved[0].wireApi, "chat")
        XCTAssertEqual(saved[0].baseURL, "https://cpa.example/v1")
        XCTAssertEqual(saved[1].wireApi, ModelProvider.autoWire)
        XCTAssertEqual(saved[1].baseURL, "https://generativelanguage.googleapis.com/v1beta/openai")
        XCTAssertEqual(saved[2], other)

        let before = defaults.data(forKey: ModelProviderStore.storeKey)
        GeminiWireRetirement.run(defaults: defaults)
        XCTAssertEqual(defaults.data(forKey: ModelProviderStore.storeKey), before, "再跑一次不再改动")
    }

    /// 旧预设里同一网关的 /v1beta 写法与 /v1 合成一家，不在迁移时多出重复提供商。
    func testLegacyV1BetaBaseMergesWithV1() {
        XCTAssertEqual(ModelProvider.normalizedBase("https://cpa.example/v1beta/"),
                       ModelProvider.normalizedBase("https://CPA.example/v1"))
        XCTAssertEqual(GeminiWireRetirement.chatBase("https://generativelanguage.googleapis.com/v1beta"),
                       "https://generativelanguage.googleapis.com/v1beta/openai")
    }
}
