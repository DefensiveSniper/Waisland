import Foundation

/// 地址栏和智能体导航共用的网址与文件解析。
enum BrowserAddress: Equatable {
    case web(URL)
    case file(URL)

    var url: URL {
        switch self {
        case .web(let url), .file(let url): return url
        }
    }

    /// 搜索只从用户地址栏进入，智能体导航继续使用严格解析。
    static func addressBarURL(_ input: String) -> URL? {
        if let address = parse(input) { return address.url }
        return searchURL(input)
    }

    static func searchURL(_ input: String) -> URL? {
        guard let query = encodedQuery(input) else { return nil }
        return URL(string: "https://www.google.com/search?q=\(query)")
    }

    private static func encodedQuery(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !["/", "~", "./", "../"].contains(where: text.hasPrefix),
              URLComponents(string: text)?.scheme == nil, !text.contains("://") else { return nil }
        return text.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    }

    /// 回车前只发送普通关键词。过滤地址片段、邮箱、路径与带参数的输入。
    static func suggestionURL(_ text: String) -> URL? {
        guard text.count <= 128, text.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:@?=&~")) == nil,
              !text.contains("."), !text.hasPrefix("["), parse(text) == nil,
              let query = encodedQuery(text) else { return nil }
        return URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&hl=zh-CN&oe=utf-8&q=\(query)")
    }

    static func parse(_ input: String) -> BrowserAddress? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("~") || text.hasPrefix("/") {
            let path = (text as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { return nil }
            return .file(URL(fileURLWithPath: path).standardizedFileURL)
        }
        guard !text.contains(where: \.isWhitespace) else { return nil }

        if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                guard let host = url.host, !host.isEmpty else { return nil }
                return .web(url)
            case "file":
                guard !url.path.isEmpty else { return nil }
                return .file(url.standardizedFileURL)
            default:
                break   // `localhost:3000`、`example.com:8080` 会被当成 scheme,交给下面的裸域名判断
            }
        }

        guard let host = bareHost(text) else { return nil }
        let scheme = isLocalHost(host) ? "http" : "https"
        return URL(string: "\(scheme)://\(text)").map(BrowserAddress.web)
    }

    /// 地址栏里的显示:本地文件缩写成 `~/…`,网页用完整网址。
    static func displayString(for url: URL) -> String {
        url.isFileURL ? (url.path as NSString).abbreviatingWithTildeInPath : url.absoluteString
    }

    private static let bareDomain = try! NSRegularExpression(pattern:
        #"^(localhost|\[[0-9A-Fa-f:]+\]|(?:\d{1,3}\.){3}\d{1,3}|(?:[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?\.)+\p{L}{2,})(?::\d{1,5})?(?:[/?#].*)?$"#)

    private static func bareHost(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = bareDomain.firstMatch(in: text, range: range),
              let host = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[host]).lowercased()
    }

    // 本机与内网开发服务器大多只开 http
    private static func isLocalHost(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "[::1]"
            || host.allSatisfy { $0.isNumber || $0 == "." }
    }
}
