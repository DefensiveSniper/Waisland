import Foundation

/// Fetches the available model ids from an OpenAI-compatible provider —
/// `GET {baseURL}/models` → `{ "data": [ { "id": "…" } ] }`. Used by the 模型
/// settings page's “获取模型” button to populate the model dropdown.
enum ModelFetcher {
    enum FetchError: LocalizedError {
        case badURL
        case insecure
        case http(Int)
        case empty

        var errorDescription: String? {
            switch self {
            case .badURL:        return "Base URL 无效"
            case .insecure:      return "为保护 API Key，非本地地址必须使用 https"
            case .http(let code): return "HTTP \(code)"
            case .empty:         return "未返回模型列表"
            }
        }
    }

    /// 端点来自设置，可能是回环也可能是远程：回环网关必须绕过系统代理（Clash 等
    /// 常把 127.0.0.1 也拦掉），远程 Provider 则跟随系统代理 —— 不预设网关在本地。
    private static let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
        ]
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private static let proxiedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private static func session(for url: URL) -> URLSession {
        let host = (url.host ?? "").lowercased()
        let loopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        return loopback ? directSession : proxiedSession
    }

    /// 拉取模型列表：Google 官方优先原生 `v1beta/models`（`x-goog-api-key`）回退 OpenAI 兼容端点，
    /// Anthropic 先 `x-api-key` 回退 `Bearer`，其余 OpenAI 兼容端点直发 `Bearer`。
    static func fetch(baseURL: String, apiKey: String, wireApi: String = "responses") async throws -> [String] {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, NetworkPolicy.insecureKeyTransport(baseURL: base) != nil {
            throw FetchError.insecure   // 拒绝把 Key 明文发往非本地 http
        }

        if ModelProvider.isGoogleOfficialHost(base) {
            if !key.isEmpty, let nativeURL = URL(string: "https://\(ModelProvider.googleOfficialHost)/v1beta/models?pageSize=1000") {
                do {
                    return try await fetchOnce(url: nativeURL, key: key, authStyle: .googleApiKey)
                } catch FetchError.http(let code) where code == 401 || code == 403 || code == 404 {
                    // 回退到 Google OpenAI 兼容列表端点
                }
            }
            guard let compatURL = URL(string: "https://\(ModelProvider.googleOfficialHost)/v1beta/openai/models") else {
                throw FetchError.badURL
            }
            return try await fetchOnce(url: compatURL, key: key, authStyle: .bearer)
        }

        let normalized = ModelProvider.trimmedBase(base)
        guard let url = URL(string: normalized + "/models") else { throw FetchError.badURL }
        if wireApi == "anthropic", !key.isEmpty {
            do {
                return try await fetchOnce(url: url, key: key, authStyle: .anthropic)
            } catch FetchError.http(let code) where code == 401 || code == 403 {
                // 网关型 /models 不认 x-api-key → 退回 Bearer 再试一次
                return try await fetchOnce(url: url, key: key, authStyle: .bearer)
            }
        }
        return try await fetchOnce(url: url, key: key, authStyle: .bearer)
    }

    private enum AuthStyle { case bearer, anthropic, googleApiKey }

    /// 单次列表请求；兼容 OpenAI `{"data":[{"id":…}]}` 与 Google 原生 `{"models":[{"name":…}]}`。
    private static func fetchOnce(url: URL, key: String, authStyle: AuthStyle) async throws -> [String] {
        var request = URLRequest(url: url)
        if !key.isEmpty {
            switch authStyle {
            case .anthropic:
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            case .googleApiKey:
                request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .bearer:
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        }

        let (data, response) = try await session(for: url).data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FetchError.http(http.statusCode)
        }

        let ids = parseModelIDs(from: data)
        guard !ids.isEmpty else { throw FetchError.empty }
        return ids
    }

    static func parseModelIDs(from data: Data) -> [String] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }
        let openAIRows = (json["data"] as? [[String: Any]]) ?? []
        let googleRows = (json["models"] as? [[String: Any]]) ?? []
        let raw = openAIRows.compactMap { $0["id"] as? String }
            + googleRows.compactMap { $0["name"] as? String }
        // Gemini 端点返回的 id/name 带 `models/` 前缀，实际调用使用裸名。
        let ids = raw
            .map { $0.hasPrefix("models/") ? String($0.dropFirst("models/".count)) : $0 }
            .filter { !$0.isEmpty }
        return Array(Set(ids)).sorted()
    }
}
