import Foundation

/// 模型可用性测试（设置 ▸ 模型 ▸「测试」按钮的执行核心）。
///
/// 按所选协议向上游发送一条**最小真实生成请求**——只有真正跑一次推理，才能把
/// Base URL / API Key / 模型 id / 协议四件套一次性验证到位（/models 列表通了
/// 不代表对话通道可用，中转站常见"列表在、通道挂"）。
///
/// - responses 协议 → `POST {base}/responses`，`Authorization: Bearer`
/// - anthropic 协议 → `POST {base}/messages`，`x-api-key` + `anthropic-version`
/// - chat 协议     → `POST {base}/chat/completions`，`Authorization: Bearer`
///
/// 不发送任何 anthropic-beta 头：官方文档明确当代模型 1M 上下文是默认行为，
/// beta 头只用于官方实验功能；个别网关的自定义门槛会以"上游报错"原文呈现。
enum ProviderTester {

    /// 测试结论：成功时带耗时与模型回复摘要，失败时带可读的失败原因。
    struct Outcome {
        let ok: Bool
        let detail: String
    }

    /// 双协议探测结论：胜出协议 + 对应测试结论。
    /// `wireApi` 为 nil 表示两个协议都不可用（结论里带两边错误原文）。
    /// `anthropicBeta` 非 nil 表示该上游需要此 anthropic-beta 头才能通
    /// （探测自动发现的网关兼容头，调用方应随协议一起写入配置）。
    struct Detection {
        let wireApi: String?
        let anthropicBeta: String?
        let outcome: Outcome
    }

    /// 网关兼容头：部分中转网关（new-api 系）要求客户端显式声明 1M 上下文
    /// 才放行 Claude 请求。官方 API 的 1M 是默认行为、不需要它——所以只在
    /// 裸请求被拒后作为第二次尝试自动补发，探测通过才写入配置。
    private static let gatewayCompatBeta = "context-1m-2025-08-07"

    /// 协议自动探测：并发对 Responses、Anthropic、Chat Completions 三个协议各发一次
    /// 最小生成请求，自动裁决该上游应使用的协议——
    /// - Responses / Anthropic 仅一个出有效回复 → 选它；
    /// - 两个都通（不少网关双端点并开）→ 按模型家族选**原生协议**：
    ///   claude 系走 Anthropic，其余走 Responses（原生路径转换层最少，
    ///   thinking / 工具语义最完整）；
    /// - 两个都不通、Chat Completions 通（DeepSeek / Kimi / Ollama 这类只开 chat 端点的上游）
    ///   → 选 Chat；
    /// - 都不通 → 不指定协议，各协议错误原文一起呈现（key 错、站挂这类
    ///   故障各协议都会失败，不做无依据的归因）。
    ///
    /// 探测是一次性动作：调用方把胜出协议写入配置，运行时内核仍走显式
    /// wire_api，不在请求路径上做运行时猜测。
    static func detect(baseURL: String, apiKey: String, model: String) async -> Detection {
        async let responsesRun = test(baseURL: baseURL, apiKey: apiKey, model: model, wireApi: "responses")
        async let anthropicRun = testAnthropicWithCompatRetry(
            baseURL: baseURL, apiKey: apiKey, model: model)
        async let chatRun = test(baseURL: baseURL, apiKey: apiKey, model: model, wireApi: "chat")
        let (responses, (anthropic, usedBeta), chat) = await (responsesRun, anthropicRun, chatRun)

        switch (responses.ok, anthropic.ok) {
        case (true, true):
            // 双通：按模型家族选原生协议
            let preferAnthropic = model.lowercased().contains("claude")
            let chosen = preferAnthropic ? "anthropic" : "responses"
            let outcome = preferAnthropic ? anthropic : responses
            return Detection(
                wireApi: chosen,
                anthropicBeta: preferAnthropic ? usedBeta : nil,
                outcome: Outcome(
                    ok: true, detail: "两种协议都可用，按模型选用\(label(chosen))。\(outcome.detail)"))
        case (true, false):
            return Detection(wireApi: "responses", anthropicBeta: nil, outcome: Outcome(
                ok: true, detail: "\(label("responses")) 可用。\(responses.detail)"))
        case (false, true):
            return Detection(wireApi: "anthropic", anthropicBeta: usedBeta, outcome: Outcome(
                ok: true, detail: "\(label("anthropic")) 可用。\(anthropic.detail)"))
        case (false, false) where chat.ok:
            return Detection(wireApi: "chat", anthropicBeta: nil, outcome: Outcome(
                ok: true, detail: "\(label("chat")) 可用。\(chat.detail)"))
        case (false, false):
            return Detection(wireApi: nil, anthropicBeta: nil, outcome: Outcome(
                ok: false,
                detail: "三种协议均不可用——Responses：\(responses.detail)；Anthropic：\(anthropic.detail)；Chat Completions：\(chat.detail)"))
        }
    }

    /// Anthropic 协议探测（含网关兼容重试）：
    /// 1. 先按官方规则裸测（不带任何 beta 头）；
    /// 2. 被拒则补 `context-1m-2025-08-07` 再试一次——专治 new-api 系网关的
    ///    "请启用 1m 上下文"门槛；
    /// 3. 重试通过 → 返回所用 beta（写入配置，运行时一并注入）；
    ///    仍失败 → 返回第二次的错误（代表"尽力之后"的状态，对门槛型网关
    ///    比第一次的门文案更接近真实原因）。
    static func testAnthropicWithCompatRetry(
        baseURL: String, apiKey: String, model: String
    ) async -> (Outcome, String?) {
        let bare = await test(baseURL: baseURL, apiKey: apiKey, model: model, wireApi: "anthropic")
        if bare.ok { return (bare, nil) }
        let retried = await test(
            baseURL: baseURL, apiKey: apiKey, model: model,
            wireApi: "anthropic", anthropicBeta: gatewayCompatBeta)
        if retried.ok {
            return (Outcome(ok: true, detail: "\(retried.detail)，已自动启用网关兼容头"),
                    gatewayCompatBeta)
        }
        return (retried, nil)
    }

    /// 协议的用户可读名称。
    private static func label(_ wireApi: String) -> String {
        switch wireApi {
        case "anthropic": return "Anthropic Messages"
        case "chat":      return "Chat Completions"
        default:          return "Responses API"
        }
    }

    /// 回环地址绕过系统代理，远程提供商跟随系统代理，与 ModelFetcher 保持一致。
    private static let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
        ]
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    private static let proxiedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    private static func session(for url: URL) -> URLSession {
        let host = (url.host ?? "").lowercased()
        let loopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        return loopback ? directSession : proxiedSession
    }

    /// 发起一次最小生成请求并归纳结论。任何异常都收敛为 Outcome，不向上抛。
    /// `anthropicBeta` 仅由兼容重试路径传入；默认不发任何 beta 头（官方规则）。
    static func test(
        baseURL: String,
        apiKey: String,
        model: String,
        wireApi: String,
        anthropicBeta: String? = nil
    ) async -> Outcome {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("/") { base.removeLast() }
        let isAnthropic = wireApi == "anthropic"
        let isChat = wireApi == "chat"
        let path = isAnthropic ? "/messages" : (isChat ? "/chat/completions" : "/responses")
        guard let url = URL(string: base + path) else {
            return Outcome(ok: false, detail: "Base URL 无效")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, let reason = NetworkPolicy.insecureKeyTransport(baseURL: base) {
            return Outcome(ok: false, detail: reason)   // 拒绝把 Key 明文发往非本地 http
        }
        if isAnthropic {
            // Anthropic 规范鉴权；官方 API 在 Authorization 与 x-api-key 并存时会 401
            if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-api-key") }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let beta = anthropicBeta, !beta.isEmpty {
                request.setValue(beta, forHTTPHeaderField: "anthropic-beta")
            }
        } else if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        // 最小请求体：一条只需一两个 token 的指令，非流式，便于直接解析
        let body: [String: Any]
        if isAnthropic {
            body = [
                "model": model,
                "max_tokens": 64,
                "messages": [["role": "user", "content": "用一个词回复：ok"]],
            ]
        } else if isChat {
            // 不带输出上限：推理模型（o 系 / gpt-5）只认 max_completion_tokens、拒收 max_tokens，
            // 其余端点又只认 max_tokens；一个词的回复本来就短
            body = [
                "model": model,
                "messages": [["role": "user", "content": "用一个词回复：ok"]],
                "stream": false,
            ]
        } else {
            // new-api 系 codex 网关对 responses 请求做「真 Codex 客户端」指纹校验，实测三处硬门槛，
            // 缺任一即 invalid codex request（官方/宽松反代不校验，故最小 body 也能通，但严网关会拒）：
            //   1) include 必须含 reasoning.encrypted_content（空数组也拒）；
            //   2) 必须带 prompt_cache_key（UUID 即可，探测无需命中缓存）；
            //   3) input 必须是结构化 message 数组，纯字符串会被拒。
            // 补齐后探测才与运行时会话同形，避免「测试红但实际能跑」或反之的误判。
            body = [
                "model": model,
                "input": [[
                    "type": "message", "role": "user",
                    "content": [["type": "input_text", "text": "用一个词回复：ok"]],
                ]],
                "max_output_tokens": 64,
                "stream": false,
                "include": ["reasoning.encrypted_content"],
                "prompt_cache_key": UUID().uuidString,
            ]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let started = Date()
        do {
            let (data, response) = try await session(for: url).data(for: request)
            let elapsed = String(format: "%.1fs", Date().timeIntervalSince(started))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

            // 上游错误优先用它自己的 message，比裸 HTTP 状态码更可诊断
            if let message = upstreamError(json) {
                return Outcome(ok: false, detail: "上游报错：\(message)")
            }
            guard (200..<300).contains(status) else {
                let snippet = String(data: data.prefix(160), encoding: .utf8) ?? ""
                return Outcome(ok: false, detail: "HTTP \(status) \(snippet)")
            }
            if let reply = extractReply(json, wireApi: wireApi) {
                return Outcome(ok: true, detail: "模型可用，耗时 \(elapsed)，回复「\(reply.prefix(24))」")
            }
            // 200 但没解析出文本：通道是通的，回包形状不认识也算可用
            return Outcome(ok: true, detail: "通道可用，耗时 \(elapsed)，但没解析出回复文本")
        } catch {
            return Outcome(ok: false, detail: "连接失败：\(error.localizedDescription)")
        }
    }

    /// 兼容两种上游错误形状：
    /// `{"error":{"message":…}}`（标准）与 `{"error":"…","type":"error"}`（new-api 网关）。
    private static func upstreamError(_ json: [String: Any]?) -> String? {
        guard let json else { return nil }
        if let error = json["error"] as? [String: Any] {
            return (error["message"] as? String) ?? String(describing: error)
        }
        if let error = json["error"] as? String { return error }
        return nil
    }

    /// 从成功回包里挖出第一段文本，用于在 UI 上给用户"模型真的说话了"的实感。
    private static func extractReply(_ json: [String: Any]?, wireApi: String) -> String? {
        guard let json else { return nil }
        switch wireApi {
        case "anthropic":
            // Anthropic: {"content":[{"type":"text","text":…}]}
            let blocks = json["content"] as? [[String: Any]] ?? []
            return blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String
        case "chat":
            // Chat Completions: {"choices":[{"message":{"content":…}}]}
            let choices = json["choices"] as? [[String: Any]] ?? []
            let message = choices.first?["message"] as? [String: Any]
            return (message?["content"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        default:
            // Responses: {"output":[{"type":"message","content":[{"type":"output_text","text":…}]}]}
            let output = json["output"] as? [[String: Any]] ?? []
            for item in output where item["type"] as? String == "message" {
                let content = item["content"] as? [[String: Any]] ?? []
                if let text = content.first(where: { $0["type"] as? String == "output_text" })?["text"] as? String {
                    return text
                }
            }
            return nil
        }
    }
}

// MARK: - 按提供商测试

extension ProviderTester {
    struct ProviderProbe {
        let outcome: Outcome
        /// 固定协议下探测出的更合适的协议;nil = 不改
        let wireApi: String?
        /// 测过 Anthropic 时才有意义:探出的兼容头(nil 表示不需要)
        let anthropicBeta: String?
        let testedAnthropic: Bool
    }

    /// 测一家提供商。「自动」协议下每种协议挑一个模型各测一次,全通才算通过;固定协议沿用双协议探测。
    static func probe(_ provider: ModelProvider, apiKey: String, models: [String]) async -> ProviderProbe {
        guard let first = models.first else {
            return ProviderProbe(outcome: Outcome(ok: false, detail: "先获取或添加模型再测试。"),
                                 wireApi: nil, anthropicBeta: nil, testedAnthropic: false)
        }
        // 纯生图模型不走聊天端点，用只读模型元数据探测避免误报或额外生图扣费。
        if models.count == 1, isImageOnlyModel(first) {
            let o = await testImageModel(baseURL: provider.baseURL, apiKey: apiKey, model: first)
            return ProviderProbe(outcome: o, wireApi: nil, anthropicBeta: nil, testedAnthropic: false)
        }
        // Chat 是用户明确选的协议：直接测它，不走 Responses/Anthropic 探测改写协议
        if provider.wireApi == "chat" {
            let o = await test(baseURL: provider.baseURL, apiKey: apiKey, model: first, wireApi: "chat")
            return ProviderProbe(outcome: o, wireApi: nil, anthropicBeta: nil, testedAnthropic: false)
        }
        guard provider.wireApi == ModelProvider.autoWire else {
            let d = await detect(baseURL: provider.baseURL, apiKey: apiKey, model: first)
            return ProviderProbe(outcome: d.outcome, wireApi: d.wireApi, anthropicBeta: d.anthropicBeta,
                                 testedAnthropic: d.wireApi == "anthropic")
        }

        var picks: [(wire: String, model: String)] = []
        for m in models {
            let w = provider.resolvedWire(for: m)
            if !picks.contains(where: { $0.wire == w }) { picks.append((w, m)) }
        }
        let results = await withTaskGroup(of: (String, Outcome, String?).self) { group in
            for pick in picks {
                group.addTask {
                    let base = provider.baseURL
                    if pick.wire == "anthropic" {
                        let (o, beta) = await testAnthropicWithCompatRetry(baseURL: base, apiKey: apiKey, model: pick.model)
                        return (pick.wire, o, beta)
                    }
                    return (pick.wire, await test(baseURL: base, apiKey: apiKey, model: pick.model, wireApi: pick.wire), nil)
                }
            }
            var out: [String: (Outcome, String?)] = [:]
            for await (w, o, beta) in group { out[w] = (o, beta) }
            return picks.compactMap { p in out[p.wire].map { (p.wire, $0.0, $0.1) } }
        }
        let anthropic = results.first { $0.0 == "anthropic" }
        let failed = results.filter { !$0.1.ok }
        let outcome: Outcome
        if failed.isEmpty {
            let names = results.map { WireRouting.label($0.0) }
            outcome = Outcome(ok: true, detail: names.count > 1
                ? "测试通过，\(names.dropLast().joined(separator: "、")) 和 \(names.last!) 都能连通。"
                : "测试通过，\(names[0]) 能连通。")
        } else {
            outcome = Outcome(ok: false, detail: failed
                .map { "\(WireRouting.label($0.0)) 不通：\($0.1.detail)" }.joined(separator: "；"))
        }
        return ProviderProbe(outcome: outcome, wireApi: nil,
                             anthropicBeta: anthropic?.1.ok == true ? anthropic?.2 : nil,
                             testedAnthropic: anthropic?.1.ok == true)
    }

    static func isImageOnlyModel(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.contains("nano-banana") || lower.contains("gpt-image")
            || lower.contains("dall-e") || lower.contains("imagen")
            || lower.contains("-image")
    }

    /// 校验生图模型可用性：Google 官方查 `GET /v1beta/models/{model}`（x-goog-api-key），其余核对 `/models`。
    private static func testImageModel(baseURL: String, apiKey: String, model: String) async -> Outcome {
        let base = ModelProvider.trimmedBase(baseURL)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, let reason = NetworkPolicy.insecureKeyTransport(baseURL: base) {
            return Outcome(ok: false, detail: reason)
        }
        let started = Date()
        if ModelProvider.isGoogleOfficialHost(base) {
            let clean = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
            guard let encoded = clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let url = URL(string: "https://\(ModelProvider.googleOfficialHost)/v1beta/models/\(encoded)") else {
                return Outcome(ok: false, detail: "模型名或 Base URL 无效")
            }
            var request = URLRequest(url: url)
            if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-goog-api-key") }
            do {
                let (data, response) = try await session(for: url).data(for: request)
                let elapsed = String(format: "%.1fs", Date().timeIntervalSince(started))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if let message = upstreamError(json) {
                    return Outcome(ok: false, detail: "上游报错：\(message)")
                }
                guard (200..<300).contains(status) else {
                    return Outcome(ok: false, detail: "HTTP \(status)")
                }
                return Outcome(ok: true, detail: "生图模型可用，耗时 \(elapsed)")
            } catch {
                return Outcome(ok: false, detail: "连接失败：\(error.localizedDescription)")
            }
        }
        do {
            let list = try await ModelFetcher.fetch(baseURL: base, apiKey: key)
            let elapsed = String(format: "%.1fs", Date().timeIntervalSince(started))
            if list.contains(model) {
                return Outcome(ok: true, detail: "生图模型已确认可用，耗时 \(elapsed)")
            }
            return Outcome(ok: false, detail: "上游模型列表未包含 \(model)")
        } catch {
            return Outcome(ok: false, detail: error.localizedDescription)
        }
    }
}
