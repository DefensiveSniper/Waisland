import Foundation

/// 内置浏览器地址栏的输入:网址、裸域名或本地路径。认不出的返回 nil,不替用户猜成搜索。
enum BrowserAddress: Equatable {
    case web(URL)
    case file(URL)

    var url: URL {
        switch self {
        case .web(let url), .file(let url): return url
        }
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
