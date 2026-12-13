import Foundation

/// 行内数学公式与常见行内 HTML 的占位提取和回填，避免 Markdown 解析破坏公式定界符。
public enum MathInline {
    public struct Span: Sendable {
        public let latex: String
        public let source: String
        public let display: Bool

        public init(latex: String, source: String, display: Bool) {
            self.latex = latex
            self.source = source
            self.display = display
        }
    }

    private static let open = "\u{E000}"
    private static let close = "\u{E001}"
    private static let brMark = "\u{E002}"

    public static func mask(_ s: String) -> (masked: String, spans: [Span]) {
        guard s.contains("$") || s.contains("\\(") || s.contains("\\[") || s.contains("<") else {
            return (s, [])
        }
        var spans: [Span] = []
        var out = ""
        var i = s.startIndex

        func appendSpan(_ latex: String, source: String, display: Bool) {
            out += open + String(spans.count) + close
            spans.append(Span(latex: latex, source: source, display: display))
        }

        while i < s.endIndex {
            let ch = s[i]
            if ch == "`" {
                var ticks = 0
                var j = i
                while j < s.endIndex, s[j] == "`" { ticks += 1; j = s.index(after: j) }
                let fence = String(repeating: "`", count: ticks)
                if let r = s.range(of: fence, range: j..<s.endIndex) {
                    out += s[i..<r.upperBound]
                    i = r.upperBound
                    continue
                }
            }
            if ch == "<", let sc = matchScript(s, at: i) {
                appendSpan(sc.latex, source: sc.source, display: false)
                i = sc.end
                continue
            }
            if ch == "<", let html = rewriteHTML(s, at: i) {
                out += html.replacement
                i = html.end
                continue
            }
            if ch == "\\", let next = s.index(i, offsetBy: 1, limitedBy: s.endIndex), next < s.endIndex {
                if s[next] == "$" { out += "$"; i = s.index(after: next); continue }
                if s[next] == "(" || s[next] == "[" {
                    let closing = s[next] == "(" ? "\\)" : "\\]"
                    let bodyStart = s.index(after: next)
                    if let r = s.range(of: closing, range: bodyStart..<s.endIndex) {
                        appendSpan(
                            String(s[bodyStart..<r.lowerBound]),
                            source: String(s[i..<r.upperBound]),
                            display: s[next] == "["
                        )
                        i = r.upperBound
                        continue
                    }
                }
            }
            // <br> 先落成真换行 + 哨兵，防止 U+2028 破坏 CommonMark 粗体侧翼判定。
            if ch == "<", let br = matchBreak(s, at: i) {
                out += "\n" + brMark
                i = br
                continue
            }
            if ch == "$" {
                let isDisplay = s[i...].hasPrefix("$$")
                let delim = isDisplay ? "$$" : "$"
                let bodyStart = s.index(i, offsetBy: delim.count)
                if bodyStart < s.endIndex,
                   let r = s.range(of: delim, range: bodyStart..<s.endIndex) {
                    let body = String(s[bodyStart..<r.lowerBound])
                    if isMathBody(body, display: isDisplay, after: r.upperBound, in: s) {
                        appendSpan(body, source: String(s[i..<r.upperBound]), display: isDisplay)
                        i = r.upperBound
                        continue
                    }
                }
            }
            out.append(ch)
            i = s.index(after: i)
        }
        return (out, spans)
    }

    public static func restoreLineBreaks(_ target: NSMutableAttributedString) {
        guard target.string.contains(brMark) else { return }
        while let r = target.string.range(of: "\n" + brMark) {
            target.replaceCharacters(in: NSRange(r, in: target.string), with: "\u{2028}")
        }
        while let r = target.string.range(of: brMark) {
            target.replaceCharacters(in: NSRange(r, in: target.string), with: "\u{2028}")
        }
    }

    public static func substitute(
        _ target: NSMutableAttributedString,
        spans: [Span],
        font: WaiPlatformFont,
        color: WaiPlatformColor,
        sourceAttributeKey: NSAttributedString.Key? = nil
    ) {
        guard !spans.isEmpty else { return }
        while let r = target.string.range(of: "\(open)([0-9]+)\(close)", options: .regularExpression) {
            let ns = NSRange(r, in: target.string)
            let digits = target.string[r].dropFirst().dropLast()
            guard let idx = Int(digits), idx < spans.count else {
                target.replaceCharacters(in: ns, with: "")
                continue
            }
            let span = spans[idx]
            let rendered = MathRenderer.attributed(span.latex, font: font, color: color, display: span.display)
            let m = NSMutableAttributedString(attributedString: rendered)
            if let sourceAttributeKey {
                m.addAttribute(sourceAttributeKey, value: span.source as NSString, range: NSRange(location: 0, length: m.length))
            }
            target.replaceCharacters(in: ns, with: m)
        }
    }

    private static let pairedHTMLWrappers: [(String, @Sendable (String) -> String)] = [
        ("b", { "**\($0)**" }), ("strong", { "**\($0)**" }),
        ("i", { "*\($0)*" }), ("em", { "*\($0)*" }),
        ("code", { "`\($0)`" }), ("kbd", { "`\($0)`" }),
        ("del", { "~~\($0)~~" }), ("s", { "~~\($0)~~" }), ("strike", { "~~\($0)~~" }),
        ("u", { $0 }), ("span", { $0 }), ("summary", { "**\($0)**" }),
        ("h1", { "**\($0)**" }), ("h2", { "**\($0)**" }), ("h3", { "**\($0)**" }),
        ("h4", { "**\($0)**" }), ("h5", { "**\($0)**" }), ("h6", { "**\($0)**" }),
    ]

    private static let structuralHTMLTags: Set<String> = [
        "details", "p", "div", "span", "summary", "u", "center", "section",
        "figure", "figcaption", "small", "picture", "source",
    ]

    private static func rewriteHTML(_ s: String, at i: String.Index) -> (replacement: String, end: String.Index)? {
        if s[i...].hasPrefix("<!--"),
           let close = s.range(of: "-->", range: s.index(i, offsetBy: 4)..<s.endIndex) {
            return ("", close.upperBound)
        }
        guard let tag = parseTag(in: s, at: i) else { return nil }
        if tag.isClosing {
            return structuralHTMLTags.contains(tag.name) ? ("", tag.end) : nil
        }
        if tag.name == "hr" { return ("", tag.end) }
        if tag.name == "img" { return (extractAttr("alt", from: tag.attrRaw) ?? "", tag.end) }
        if tag.name == "a" {
            if tag.selfClosing { return ("", tag.end) }
            guard let close = s.range(of: "</a>", options: .caseInsensitive, range: tag.end..<s.endIndex) else {
                return nil
            }
            let inner = rewriteInnerHTML(String(s[tag.end..<close.lowerBound]))
            guard !inner.isEmpty else { return ("", close.upperBound) }
            if let href = extractAttr("href", from: tag.attrRaw), isSafeLink(href) {
                return ("[\(inner)](\(href))", close.upperBound)
            }
            return (inner, close.upperBound)
        }
        for (name, wrap) in pairedHTMLWrappers where tag.name == name {
            if tag.selfClosing { return ("", tag.end) }
            guard let close = s.range(of: "</\(name)>", options: .caseInsensitive, range: tag.end..<s.endIndex) else {
                break
            }
            let inner = rewriteInnerHTML(String(s[tag.end..<close.lowerBound]))
            return (wrap(inner), close.upperBound)
        }
        if structuralHTMLTags.contains(tag.name) { return ("", tag.end) }
        return nil
    }

    private static func rewriteInnerHTML(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "<", let html = rewriteHTML(s, at: i) {
                out += html.replacement
                i = html.end
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }

    private struct HTMLTagToken {
        let name: String
        let isClosing: Bool
        let selfClosing: Bool
        let attrRaw: String
        let end: String.Index
    }

    private static func parseTag(in s: String, at start: String.Index) -> HTMLTagToken? {
        var idx = s.index(after: start)
        var quote: Character?
        var closeBracket: String.Index?
        while idx < s.endIndex {
            let ch = s[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else {
                if ch == "\"" || ch == "'" { quote = ch }
                else if ch == ">" { closeBracket = idx; break }
                else if ch == "\n" { return nil }
            }
            idx = s.index(after: idx)
        }
        guard let closeBracket else { return nil }
        let raw = String(s[s.index(after: start)..<closeBracket]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let isClosing = raw.hasPrefix("/")
        var cursor = isClosing ? raw.index(after: raw.startIndex) : raw.startIndex
        while cursor < raw.endIndex, raw[cursor].isWhitespace { cursor = raw.index(after: cursor) }
        let nameStart = cursor
        while cursor < raw.endIndex, raw[cursor].isLetter || raw[cursor].isNumber {
            cursor = raw.index(after: cursor)
        }
        guard cursor > nameStart else { return nil }
        let name = String(raw[nameStart..<cursor]).lowercased()
        if cursor < raw.endIndex {
            let boundary = raw[cursor]
            guard boundary.isWhitespace || boundary == "/" else { return nil }
        }
        let selfClosing = raw.hasSuffix("/")
        let attrEnd = selfClosing ? raw.index(before: raw.endIndex) : raw.endIndex
        let attrRaw = cursor < attrEnd ? String(raw[cursor..<attrEnd]) : ""
        return HTMLTagToken(
            name: name, isClosing: isClosing, selfClosing: selfClosing,
            attrRaw: attrRaw, end: s.index(after: closeBracket)
        )
    }

    private static func extractAttr(_ target: String, from raw: String) -> String? {
        var i = raw.startIndex
        while i < raw.endIndex {
            while i < raw.endIndex, raw[i].isWhitespace || raw[i] == "/" { i = raw.index(after: i) }
            guard i < raw.endIndex else { break }
            let kStart = i
            while i < raw.endIndex, !raw[i].isWhitespace, raw[i] != "=", raw[i] != "/" {
                i = raw.index(after: i)
            }
            let key = String(raw[kStart..<i]).lowercased()
            while i < raw.endIndex, raw[i].isWhitespace { i = raw.index(after: i) }
            guard i < raw.endIndex, raw[i] == "=" else { continue }
            i = raw.index(after: i)
            while i < raw.endIndex, raw[i].isWhitespace { i = raw.index(after: i) }
            guard i < raw.endIndex else { break }
            let val: String
            if raw[i] == "\"" || raw[i] == "'" {
                let q = raw[i]
                i = raw.index(after: i)
                let vStart = i
                while i < raw.endIndex, raw[i] != q { i = raw.index(after: i) }
                val = String(raw[vStart..<i])
                if i < raw.endIndex { i = raw.index(after: i) }
            } else {
                let vStart = i
                while i < raw.endIndex, !raw[i].isWhitespace { i = raw.index(after: i) }
                val = String(raw[vStart..<i])
            }
            if key == target { return val }
        }
        return nil
    }

    private static func isSafeLink(_ href: String) -> Bool {
        let normalized = String(href.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
        return !normalized.hasPrefix("javascript:") && !normalized.hasPrefix("vbscript:")
    }

    private static func matchScript(_ s: String, at i: String.Index)
        -> (latex: String, source: String, end: String.Index)? {
        for (tag, op) in [("sub", "_"), ("sup", "^")] {
            let open = "<\(tag)>"
            guard s[i...].hasPrefix(open) else { continue }
            let bodyStart = s.index(i, offsetBy: open.count)
            guard let r = s.range(of: "</\(tag)>", range: bodyStart..<s.endIndex) else { continue }
            let body = String(s[bodyStart..<r.lowerBound])
            return ("\(op){\(body)}", String(s[i..<r.upperBound]), r.upperBound)
        }
        return nil
    }

    private static func matchBreak(_ s: String, at i: String.Index) -> String.Index? {
        for tag in ["<br>", "<br/>", "<br />", "<BR>", "<br >"] where s[i...].hasPrefix(tag) {
            return s.index(i, offsetBy: tag.count)
        }
        return nil
    }

    private static func isMathBody(_ body: String, display: Bool, after end: String.Index, in s: String) -> Bool {
        guard !body.isEmpty, body.count <= 400 else { return false }
        if body.first?.isWhitespace == true || body.last?.isWhitespace == true { return false }
        if !display && body.contains("\n") { return false }
        if end < s.endIndex, s[end].isNumber { return false }
        if body.allSatisfy({ $0.isNumber || $0 == "," || $0 == "." }) { return false }
        return true
    }
}
