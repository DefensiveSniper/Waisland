import Foundation

/// 清理模型输出中只供宿主引用系统消费、但当前协议没有 URL 映射的内部标记。
enum AssistantTextSanitizer {
    private static let citationStart: Unicode.Scalar = "\u{E200}"
    private static let citationEnd: Unicode.Scalar = "\u{E201}"
    private static let citationPrefix = Array("cite".unicodeScalars)

    /// 返回可展示、可复制的助手正文；流式中尚未闭合的 cite 标记也会被隐藏，避免闪现乱码。
    static func displayText(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(citationStart) else { return raw }

        var output = String.UnicodeScalarView()
        var candidate: [Unicode.Scalar] = []
        var matchedPrefixCount = 0
        var insideCitation = false

        for scalar in raw.unicodeScalars {
            if insideCitation {
                if scalar == citationEnd { insideCitation = false }
                continue
            }

            if !candidate.isEmpty {
                candidate.append(scalar)
                if matchedPrefixCount < citationPrefix.count,
                   scalar == citationPrefix[matchedPrefixCount] {
                    matchedPrefixCount += 1
                    if matchedPrefixCount == citationPrefix.count {
                        candidate.removeAll(keepingCapacity: true)
                        insideCitation = true
                    }
                } else {
                    output.append(contentsOf: candidate)
                    candidate.removeAll(keepingCapacity: true)
                    matchedPrefixCount = 0
                }
                continue
            }

            if scalar == citationStart {
                candidate.append(scalar)
                matchedPrefixCount = 0
            } else {
                output.append(scalar)
            }
        }

        // candidate 是流式中的 `\u{E200}ci…` 半截前缀，insideCitation 是尚未收到
        // `\u{E201}` 的半截引用；两者都不能进入 UI。非 cite 的私有区字符已在失配时原样写回。
        return String(output)
    }
}
