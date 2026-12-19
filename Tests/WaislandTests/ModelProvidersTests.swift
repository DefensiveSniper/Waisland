import XCTest
@testable import Waisland

/// 模型提供商：旧配置迁移、用途回写旧键、会话按自己的提供商取地址。
final class ModelProvidersTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "wai.tests.\(UUID().uuidString)")
        KeychainStore.bypass = true   // 测试进程不碰钥匙串
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: ModelProviderStore.storeKey)
        UserDefaults.standard.removeObject(forKey: SettingsKeys.chatProviderID)
        KeychainStore.bypass = false
        super.tearDown()
    }

    /// 三个用途都指向同一网关（摘要是旧的 gemini 协议 + /v1beta）、Key 相同 → 下线 gemini 后合成一家，
    /// 协议推断为「自动」。
    func testMigrationMergesSameGatewayIntoOneAutoProvider() {
        defaults.set("https://cpa.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("responses", forKey: SettingsKeys.wireApi)
        defaults.set("gpt-6-luna", forKey: SettingsKeys.model)
        defaults.set("gpt-6-luna\ngpt-5.5", forKey: SettingsKeys.fetchedModels)
        defaults.set("https://cpa.example/v1beta", forKey: SettingsKeys.skysightBaseURL)
        defaults.set("gemini", forKey: SettingsKeys.skysightWireApi)
        defaults.set("gemini-3.8-flash", forKey: SettingsKeys.skysightModel)
        defaults.set("https://cpa.example/v1", forKey: SettingsKeys.distillBaseURL)
        defaults.set("anthropic", forKey: SettingsKeys.distillWireApi)
        defaults.set("claude-sonnet-5-5", forKey: SettingsKeys.distillModel)

        GeminiWireRetirement.run(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.skysightWireApi), "chat")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.skysightBaseURL), "https://cpa.example/v1")
        let r = ModelProviderMigration.build(defaults: defaults, chatKey: "k", summaryKey: "k",
                                             distillKey: "k", presets: [])
        XCTAssertEqual(r.providers.count, 1)
        let p = r.providers[0]
        XCTAssertEqual(p.name, "cpa.example")
        XCTAssertEqual(p.baseURL, "https://cpa.example/v1")
        XCTAssertEqual(p.wireApi, ModelProvider.autoWire)
        XCTAssertEqual(Set(p.models), ["gpt-6-luna", "gpt-5.5", "gemini-3.8-flash", "claude-sonnet-5-5"])
        XCTAssertEqual(p.enabledModels, p.models, "迁移后全部勾选，菜单与原来一致")
        XCTAssertEqual(r.roles[.chat], p.id)
        XCTAssertEqual(r.roles[.summary], p.id)
        XCTAssertEqual(r.roles[.distill], p.id)
    }

    /// Key 不同就是两家；协议与模型名不符的预设保留固定协议；后台用途没填地址 = 跟随对话模型。
    func testMigrationKeepsDifferentKeysApartAndPresetWire() {
        defaults.set("https://gw.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("gpt-5.5", forKey: SettingsKeys.model)
        defaults.set("https://gw.example/v1", forKey: SettingsKeys.distillBaseURL)
        defaults.set("gpt-5.5", forKey: SettingsKeys.distillModel)
        let preset = ModelProviderMigration.Source(
            baseURL: "https://uni.example/v1", wireApi: "anthropic", apiKey: "p",
            anthropicBeta: nil, models: ["deepseek-v4-flash"], model: "deepseek-v4-flash")

        let r = ModelProviderMigration.build(defaults: defaults, chatKey: "a", summaryKey: "",
                                             distillKey: "b", presets: [preset])
        XCTAssertEqual(r.providers.count, 3)
        XCTAssertNotEqual(r.roles[.chat], r.roles[.distill])
        XCTAssertNil(r.roles[.summary], "摘要没填地址 → 跟随对话模型")
        XCTAssertEqual(r.providers.last?.wireApi, "anthropic")
    }

    func testResolvedWireFollowsModelUnderAuto() {
        let p = ModelProvider(name: "cpa", baseURL: "https://cpa.example/v1", wireApi: ModelProvider.autoWire)
        XCTAssertEqual(p.resolvedWire(for: "claude-opus-4-8"), "anthropic")
        XCTAssertEqual(p.resolvedWire(for: "gemini-3.7-pro"), "chat")
        XCTAssertEqual(p.resolvedWire(for: "gpt-5.5"), "responses")
    }

    /// 后台用途选了提供商 → 写全套旧键；改回跟随 → 清空，读取方回落到对话模型。
    func testSyncProjectsAndClearsBackgroundRole() {
        let p = ModelProvider(name: "cpa", baseURL: "https://cpa.example/v1", wireApi: ModelProvider.autoWire,
                              models: ["gemini-3.7-pro"], enabled: ["gemini-3.7-pro"])
        ModelProviderStore.save([p], defaults: defaults)
        ModelRoles.select(.summary, providerID: p.id, model: "gemini-3.7-pro", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.skysightBaseURL), "https://cpa.example/v1")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.skysightWireApi), "chat")

        ModelRoles.select(.summary, providerID: nil, model: "", defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SettingsKeys.skysightBaseURL))
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.skysightModel), "")
    }

    /// 改提供商或后台用途不冲掉对话模型的协议；换对话模型时协议跟着新模型走。
    func testChatWireSurvivesUnrelatedEdits() {
        var p = ModelProvider(name: "cpa", baseURL: "https://cpa.example/v1", wireApi: ModelProvider.autoWire,
                              models: ["gpt-5.5", "claude-opus-4-8"], enabled: ["gpt-5.5", "claude-opus-4-8"])
        ModelProviderStore.save([p], defaults: defaults)
        ModelRoles.select(.chat, providerID: p.id, model: "gpt-5.5", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "responses")

        defaults.set("anthropic", forKey: SettingsKeys.wireApi)   // 岛上手动改了协议
        p.name = "cpa 网关"
        ModelProviderStore.update(p, defaults: defaults)
        ModelRoles.select(.summary, providerID: p.id, model: "claude-opus-4-8", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "anthropic")

        ModelRoles.select(.chat, providerID: p.id, model: "claude-opus-4-8", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "anthropic")
        ModelRoles.select(.chat, providerID: p.id, model: "gpt-5.5", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.wireApi), "responses")
    }

    func testBackgroundSummaryFollowsConversationWhenUnset() {
        defaults.set("gpt-5.5", forKey: SettingsKeys.model)
        defaults.set("https://conv.example/v1", forKey: SettingsKeys.baseURL)
        defaults.set("responses", forKey: SettingsKeys.wireApi)
        var env: [String: String] = [:]
        ToolModelEnvironment.applyBackgroundSummary(to: &env, defaults: defaults)
        XCTAssertEqual(env["WAI_SKYSIGHT_MODEL"], "gpt-5.5")
        XCTAssertEqual(env["WAI_SKYSIGHT_BASE_URL"], "https://conv.example/v1")
        XCTAssertEqual(env["WAI_SKYSIGHT_WIRE_API"], "responses")
    }

    /// 会话记着自己的提供商：内核配置取那一家的地址与会话自己的协议。
    func testSessionConfigUsesPostureProvider() {
        let p = ModelProvider(name: "other", baseURL: "https://other.example/v1", wireApi: ModelProvider.autoWire)
        ModelProviderStore.save([p])
        var cfg = AppServerBridge.Config.devDefault()
        cfg.apply(ModelPosture(model: "gemini-3.7-pro", effort: "high", wireApi: "chat", providerID: p.id))
        XCTAssertEqual(cfg.baseURL, "https://other.example/v1")
        XCTAssertEqual(cfg.wireApi, "chat")
        XCTAssertEqual(cfg.model, "gemini-3.7-pro")
    }

    func testImageRoleProjectsAndAppliesEnv() {
        let p = ModelProvider(
            name: "Google",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            wireApi: "chat",
            models: ["gemini-nano-banana-2.1"],
            enabled: ["gemini-nano-banana-2.1"]
        )
        ModelProviderStore.save([p], defaults: defaults)
        ModelRoles.select(.image, providerID: p.id, model: "gemini-nano-banana-2.1", defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: SettingsKeys.imageBaseURL),
                       "https://generativelanguage.googleapis.com/v1beta/openai")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.imageModel), "gemini-nano-banana-2.1")

        var env: [String: String] = ["WAI_IMAGE_GEN_MODEL": "stale"]
        ImageGenSettings.apply(to: &env, defaults: defaults)
        XCTAssertEqual(env[ImageGenSettings.envModel], "gemini-nano-banana-2.1")
        XCTAssertEqual(env[ImageGenSettings.envBaseURL],
                       "https://generativelanguage.googleapis.com/v1beta/openai")

        ModelRoles.select(.image, providerID: nil, model: "", defaults: defaults)
        ImageGenSettings.apply(to: &env, defaults: defaults)
        XCTAssertNil(env[ImageGenSettings.envModel])
        XCTAssertNil(env[ImageGenSettings.envBaseURL])
    }

    func testGoogleURLNormalizationAndNativeModelListParsing() {
        XCTAssertEqual(
            ModelProvider.trimmedBase("https://generativelanguage.googleapis.com/v1beta/interactions/"),
            "https://generativelanguage.googleapis.com/v1beta/openai"
        )
        XCTAssertEqual(
            ModelProvider.trimmedBase("https://generativelanguage.googleapis.com/v1beta"),
            "https://generativelanguage.googleapis.com/v1beta/openai"
        )
        XCTAssertEqual(
            ModelProvider.trimmedBase("https://cpa.example/v1beta"),
            "https://cpa.example/v1"
        )

        let googlePayload = Data(#"{"models":[{"name":"models/gemini-nano-banana-2.1"},{"name":"models/gemini-4-hydrogen"}]}"#.utf8)
        XCTAssertEqual(
            ModelFetcher.parseModelIDs(from: googlePayload),
            ["gemini-4-hydrogen", "gemini-nano-banana-2.1"]
        )
        XCTAssertEqual(
            AddProviderWizard.testCandidates(["gemini-nano-banana-2.1", "gpt-image-2", "gemini-4-hydrogen"]),
            ["gemini-4-hydrogen"]
        )
        XCTAssertTrue(ProviderTester.isImageOnlyModel("gemini-nano-banana-2.1"))
        XCTAssertTrue(ProviderTester.isImageOnlyModel("gpt-image-2"))
        XCTAssertFalse(ProviderTester.isImageOnlyModel("gemini-4-hydrogen"))
    }
}

final class ProviderNetworkPolicyTests: XCTestCase {
    func testProviderLoopbackPolicy() throws {
        for host in ["localhost", "LOCALHOST", "127.0.0.1"] {
            let url = try XCTUnwrap(URL(string: "http://\(host):8080/v1"))
            XCTAssertTrue(NetworkPolicy.isLoopback(url))
            XCTAssertNil(NetworkPolicy.insecureKeyTransport(baseURL: url.absoluteString))
        }
        for host in ["example.com", "localhost.example.com", "127.0.0.1.example.com"] {
            let url = try XCTUnwrap(URL(string: "http://\(host)/v1"))
            XCTAssertFalse(NetworkPolicy.isLoopback(url))
            XCTAssertNotNil(NetworkPolicy.insecureKeyTransport(baseURL: url.absoluteString))
            XCTAssertNil(NetworkPolicy.insecureKeyTransport(baseURL: "https://\(host)/v1"))
        }
    }

    func testProviderConfigurationsKeepSeparateProxyAndTimeoutSettings() {
        let local = NetworkPolicy.providerConfiguration(direct: true, requestTimeout: 15, resourceTimeout: 20)
        let remote = NetworkPolicy.providerConfiguration(direct: false, requestTimeout: 60)
        XCTAssertEqual(local.timeoutIntervalForRequest, 15)
        XCTAssertEqual(local.timeoutIntervalForResource, 20)
        XCTAssertEqual(local.connectionProxyDictionary?[kCFNetworkProxiesHTTPEnable as String] as? Bool, false)
        XCTAssertEqual(local.connectionProxyDictionary?[kCFNetworkProxiesHTTPSEnable as String] as? Bool, false)
        XCTAssertEqual(remote.timeoutIntervalForRequest, 60)
        XCTAssertEqual(remote.timeoutIntervalForResource, URLSessionConfiguration.ephemeral.timeoutIntervalForResource)
        XCTAssertNil(remote.connectionProxyDictionary?[kCFNetworkProxiesHTTPEnable as String])
        XCTAssertNil(remote.connectionProxyDictionary?[kCFNetworkProxiesHTTPSEnable as String])
    }
}
