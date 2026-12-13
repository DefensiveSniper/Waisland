import Foundation

/// 一组可传给后台 Python 工具的模型 Provider 配置。
struct ToolModelConfiguration {
    let model: String?
    let baseURL: String?
    let apiKey: String?
    let wireAPI: String
    let anthropicBeta: String?
    /// 推理强度。空 = 不覆盖(用模型自带默认);Provider 未配置时也照发,因为它是模型级设置。
    var effort: String? = nil

    /// 按指定环境变量前缀写入模型配置；Provider 留空时只允许覆盖模型名与强度。
    func apply(to environment: inout [String: String], prefix: String) {
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            environment["\(prefix)_MODEL"] = model
        }
        if let effort, !effort.isEmpty { environment["\(prefix)_EFFORT"] = effort }
        // 继承来的同名变量一律先清掉，免得这次没配的那一项沿用别处的旧值。
        for suffix in ["BASE_URL", "WIRE_API", "API_KEY", "ANTHROPIC_BETA"] {
            environment.removeValue(forKey: "\(prefix)_\(suffix)")
        }
        guard let baseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !baseURL.isEmpty else { return }
        environment["\(prefix)_BASE_URL"] = baseURL
        environment["\(prefix)_WIRE_API"] = wireAPI
        if let apiKey, !apiKey.isEmpty { environment["\(prefix)_API_KEY"] = apiKey }
        if let anthropicBeta, !anthropicBeta.isEmpty {
            environment["\(prefix)_ANTHROPIC_BETA"] = anthropicBeta
        }
    }
}

/// 从设置与钥匙串生成后台工具使用的两类模型环境。
enum ToolModelEnvironment {
    /// 解析“后台摘要模型”配置;未单独选提供商时整块跟随对话模型。
    static func backgroundSummaryConfig(defaults: UserDefaults = .standard) -> ToolModelConfiguration {
        defaults.nonEmpty(SettingsKeys.skysightBaseURL).map { base in
            ToolModelConfiguration(
                model: defaults.nonEmpty(SettingsKeys.skysightModel),
                baseURL: base,
                apiKey: ModelRoles.ownKey(.summary, defaults: defaults),
                wireAPI: defaults.nonEmpty(SettingsKeys.skysightWireApi) ?? SettingsKeys.defaultWireApi,
                anthropicBeta: defaults.nonEmpty(SettingsKeys.skysightAnthropicBeta),
                effort: defaults.nonEmpty(SettingsKeys.skysightEffort))
        } ?? conversation(defaults: defaults, effort: defaults.nonEmpty(SettingsKeys.skysightEffort))
    }

    /// 将“后台摘要模型”完整同步给 SkySight 与画像固结;未单独选提供商时整块跟随对话模型。
    static func applyBackgroundSummary(to environment: inout [String: String],
                                       defaults: UserDefaults = .standard) {
        backgroundSummaryConfig(defaults: defaults).apply(to: &environment, prefix: "WAI_SKYSIGHT")
    }

    /// 对话模型那一整套,供后台用途「跟随对话模型」时使用。
    private static func conversation(defaults: UserDefaults, effort: String?) -> ToolModelConfiguration {
        ToolModelConfiguration(
            model: defaults.nonEmpty(SettingsKeys.model) ?? SettingsKeys.defaultModel,
            baseURL: defaults.nonEmpty(SettingsKeys.baseURL) ?? SettingsKeys.defaultBaseURL,
            apiKey: ModelRoles.chatKey(defaults: defaults),
            wireAPI: defaults.nonEmpty(SettingsKeys.wireApi) ?? SettingsKeys.defaultWireApi,
            anthropicBeta: defaults.nonEmpty(SettingsKeys.anthropicBeta),
            effort: effort)
    }

    /// 同步“蒸馏模型”给技能蒸馏、知识库维护与会话记忆抽取(需要强推理与长窗口)。
    ///
    /// 蒸馏 Provider **整块要么全用、要么全不用**:只要填了 Base URL 就按它那套走(模型、
    /// 协议、Key 都取蒸馏那份),否则整块回落到对话模型。不做逐字段混搭——半套配置会拼出
    /// 一个 Key 与端点不匹配的 Provider,失败还很难查。
    static func applyDistill(to environment: inout [String: String],
                             defaults: UserDefaults = .standard) {
        let distillBase = defaults.nonEmpty(SettingsKeys.distillBaseURL)
        let config: ToolModelConfiguration = distillBase.map { base in
            ToolModelConfiguration(
                model: defaults.nonEmpty(SettingsKeys.distillModel),
                baseURL: base,
                apiKey: ModelRoles.ownKey(.distill, defaults: defaults),
                wireAPI: defaults.nonEmpty(SettingsKeys.distillWireApi) ?? SettingsKeys.defaultWireApi,
                anthropicBeta: defaults.nonEmpty(SettingsKeys.distillAnthropicBeta),
                effort: defaults.nonEmpty(SettingsKeys.distillEffort))
        } ?? conversation(
            // 跟随对话模型:主会话上切模型会回写 SettingsKeys.model,故用的是主会话当前的模型;
            // effort 也跟对话模型那份(岛上选的档),与「整块跟随」语义一致。
            defaults: defaults,
            effort: defaults.nonEmpty(SettingsKeys.distillEffort) ?? defaults.nonEmpty(SettingsKeys.effort))
        config.apply(to: &environment, prefix: "WAI_EVOLVE_REFINE")
    }
}
