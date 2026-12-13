import Foundation

/// 统一正文里的检索引用角标为 `[[N]](<url>)`，并产出按 URL 去重编号的来源列表。
public enum CitationNormalizer {
    public struct Reference: Equatable, Sendable {
        public let number: Int
        public let label: String
        public let host: String
        public let url: String

        public init(number: Int, label: String, host: String, url: String) {
            self.number = number
            self.label = label
            self.host = host
            self.url = url
        }
    }

    public struct Result: Sendable {
        public let text: String
        public let references: [Reference]

        public init(text: String, references: [Reference]) {
            self.text = text
            self.references = references
        }
    }

    public static func normalize(_ raw: String, titleLookup: (String) -> String? = { _ in nil }) -> Result {
        guard raw.contains("](") else { return Result(text: raw, references: []) }

        var out = String()
        out.reserveCapacity(raw.count)
        var numbers: [String: Int] = [:]
        var refs: [Reference] = []
        let scalars = Array(raw)
        let fenceKinds = CodeFences.classify(raw.components(separatedBy: "\n"))
        var lineAtStart: [Int: Int] = [0: 0]
        var line = 0
        for (k, ch) in scalars.enumerated() where ch == "\n" {
            line += 1
            lineAtStart[k + 1] = line
        }
        var i = 0
        var atLineStart = true

        while i < scalars.count {
            let ch = scalars[i]

            if atLineStart, let lineNo = lineAtStart[i], lineNo < fenceKinds.count, fenceKinds[lineNo] != .text {
                var end = i
                while end < scalars.count, scalars[end] != "\n" { end += 1 }
                out.append(contentsOf: scalars[i..<end])
                i = end
                atLineStart = false
                continue
            }
            if ch == "`" {
                let end = skipInlineCode(scalars, from: i)
                out.append(contentsOf: scalars[i..<end])
                i = end
                atLineStart = false
                continue
            }
            if ch != "[" {
                out.append(ch)
                atLineStart = (ch == "\n")
                i += 1
                continue
            }

            guard let link = parseLink(scalars, from: i) else {
                out.append(ch); atLineStart = false; i += 1; continue
            }
            guard isCitation(label: link.label, url: link.url) else {
                out.append(contentsOf: scalars[i..<link.end]); atLineStart = false; i = link.end; continue
            }

            let key = normalizedKey(link.url)
            let number: Int
            if let existing = numbers[key] {
                number = existing
            } else {
                number = numbers.count + 1
                numbers[key] = number
                refs.append(Reference(
                    number: number,
                    label: displayLabel(for: link, titleLookup: titleLookup),
                    host: host(of: link.url),
                    url: link.url
                ))
            }
            var next = link.end
            if let last = out.last, last == "(" || last == "（",
               next < scalars.count, scalars[next] == ")" || scalars[next] == "）" {
                out.removeLast()
                next += 1
            }
            out += "[[\(number)]](<\(link.url)>)"
            atLineStart = false
            i = next
        }

        return Result(text: out, references: refs)
    }

    public static func isBadgeLabel(_ label: String) -> Bool {
        guard label.hasPrefix("["), label.hasSuffix("]"), label.count >= 3 else { return false }
        return label.dropFirst().dropLast().allSatisfy(\.isNumber)
    }

    private struct Link {
        let label: String
        let url: String
        let end: Int
    }

    private static func isCitation(label: String, url: String) -> Bool {
        if isBadgeLabel(label) { return true }
        guard !url.isEmpty, url.hasPrefix("http") else { return false }
        let text = label.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= 80,
              !text.contains(where: { $0 == " " || $0 == "\n" }), text.contains(".") else { return false }
        let bare = stripScheme(text)
        return stripScheme(url).hasPrefix(bare)
    }

    private static func displayLabel(for link: Link, titleLookup: (String) -> String?) -> String {
        if let title = titleLookup(link.url), !title.isEmpty {
            return title
        }
        if !isBadgeLabel(link.label), !link.label.isEmpty { return link.label }
        return host(of: link.url)
    }

    private static func host(of url: String) -> String {
        let host = URL(string: url)?.host ?? stripScheme(url)
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func stripScheme(_ s: String) -> String {
        var t = s.lowercased()
        for prefix in ["https://", "http://"] where t.hasPrefix(prefix) { t.removeFirst(prefix.count) }
        if t.hasPrefix("www.") { t.removeFirst(4) }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    private static func normalizedKey(_ url: String) -> String {
        var s = url
        if let hash = s.firstIndex(of: "#") { s = String(s[s.startIndex..<hash]) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func parseLink(_ chars: [Character], from start: Int) -> Link? {
        var i = start + 1
        var depth = 1
        var label = ""
        while i < chars.count {
            let c = chars[i]
            if c == "[" { depth += 1 }
            if c == "]" {
                depth -= 1
                if depth == 0 { break }
            }
            if c == "\n" { return nil }
            label.append(c)
            i += 1
        }
        guard i < chars.count, chars[i] == "]", i + 1 < chars.count, chars[i + 1] == "(" else { return nil }
        var j = i + 2
        var dest = ""
        var angled = false
        if j < chars.count, chars[j] == "<" { angled = true; j += 1 }
        while j < chars.count {
            let c = chars[j]
            if c == "\n" { return nil }
            if angled, c == ">" { j += 1; break }
            if !angled, c == ")" { break }
            dest.append(c)
            j += 1
        }
        guard j < chars.count, chars[j] == ")" else { return nil }
        let url = dest.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return nil }
        return Link(label: label, url: url, end: j + 1)
    }

    private static func skipInlineCode(_ chars: [Character], from start: Int) -> Int {
        var ticks = 0
        var i = start
        while i < chars.count, chars[i] == "`" { ticks += 1; i += 1 }
        var run = 0
        while i < chars.count {
            if chars[i] == "\n", ticks == 1 { return i }
            if chars[i] == "`" {
                run += 1
                if run == ticks { return i + 1 }
            } else {
                run = 0
            }
            i += 1
        }
        return chars.count
    }
}
