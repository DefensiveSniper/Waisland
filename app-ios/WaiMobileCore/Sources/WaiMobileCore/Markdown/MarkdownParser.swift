import Foundation

/// GFM 表格列对齐：未写冒号为 `.auto`，由排版层按数字列右对齐、其余左对齐解析。
public enum MarkdownTableAlign: Equatable, Sendable {
    case auto, leading, center, trailing
}

public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list([MarkdownListItem])
    case code(language: String?, code: String)
    case quote([String])
    case table(header: [String], rows: [[String]], aligns: [MarkdownTableAlign])
    case rule
}

public struct MarkdownListItem: Equatable, Sendable {
    public let marker: String
    public var text: String
    public let indent: Int
    public let ordered: Bool

    public init(marker: String, text: String, indent: Int, ordered: Bool) {
        self.marker = marker
        self.text = text
        self.indent = indent
        self.ordered = ordered
    }

    /// 无序圆点直径占正文字号的比例，与 Mac 端 MarkdownListMark.bulletScale 保持一致
    public static let bulletScale: Double = 0.4
}

/// 面向行的 Markdown 块解析器，行内样式交由 `MarkdownInline` 处理。
public enum MarkdownParser {
    private final class BlocksBox: NSObject {
        let value: [MarkdownBlock]
        init(_ value: [MarkdownBlock]) { self.value = value }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, BlocksBox> = {
        let c = NSCache<NSString, BlocksBox>()
        c.countLimit = 512
        return c
    }()

    /// 流式中间态传 `cacheResult: false` 只查不写，避免一次性 key 冲掉历史缓存。
    public static func cachedParse(_ raw: String, cacheResult: Bool = true) -> [MarkdownBlock] {
        let key = raw as NSString
        if let box = cache.object(forKey: key) { return box.value }
        let blocks = parse(raw)
        if cacheResult { cache.setObject(BlocksBox(blocks), forKey: key) }
        return blocks
    }

    public static func parse(_ raw: String) -> [MarkdownBlock] {
        let lines = raw.components(separatedBy: "\n")
        let fenceKinds = CodeFences.classify(lines)
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if fenceKinds[i] == .open, let fence = CodeFences.fence(line) {
                flushParagraph()
                let language = fence.info
                let fenceIndent = indentColumns(line)
                i += 1
                var code: [String] = []
                while i < lines.count, fenceKinds[i] == .code {
                    code.append(stripIndent(lines[i], upTo: fenceIndent))
                    i += 1
                }
                if i < lines.count, fenceKinds[i] == .close { i += 1 }
                blocks.append(.code(language: language.isEmpty ? nil : language,
                                    code: code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            if trimmed.hasPrefix("<!--") {
                flushParagraph()
                if let end = lines[i...].firstIndex(where: { $0.contains("-->") }) {
                    i = end + 1
                } else {
                    i += 1
                }
                continue
            }

            if isHTMLRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                i += 1
                continue
            }

            if let h = htmlHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: h.level, text: h.text))
                i += 1
                continue
            }

            if isHTMLWrapperLine(trimmed) {
                flushParagraph()
                i += 1
                continue
            }

            if isThematicBreak(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                i += 1
                continue
            }

            if !paragraph.isEmpty, let level = setextLevel(trimmed) {
                let title = paragraph.removeLast()
                flushParagraph()
                blocks.append(.heading(level: level, text: title))
                i += 1
                continue
            }

            if let h = heading(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: h.level, text: h.text))
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    quote.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(quote))
                continue
            }

            if line.contains("|"), i + 1 < lines.count {
                let header = tableCells(line)
                if !header.isEmpty,
                   let aligns = tableAlignments(lines[i + 1]),
                   aligns.count == header.count {
                    flushParagraph()
                    i += 2
                    var rows: [[String]] = []
                    while i < lines.count {
                        let l = lines[i]
                        guard !l.trimmingCharacters(in: .whitespaces).isEmpty, l.contains("|") else { break }
                        rows.append(tableCells(l))
                        i += 1
                    }
                    blocks.append(.table(header: header, rows: rows, aligns: aligns))
                    continue
                }
            }

            if listItem(line) != nil {
                flushParagraph()
                var items: [MarkdownListItem] = []
                while i < lines.count {
                    if let item = listItem(lines[i]) {
                        items.append(item)
                        i += 1
                        continue
                    }
                    let raw = lines[i]
                    let t = raw.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty, leadingSpaces(raw) >= 2, !items.isEmpty,
                          CodeFences.fence(t) == nil, heading(t) == nil else { break }
                    items[items.count - 1].text += " " + t
                    i += 1
                }
                blocks.append(.list(items))
                continue
            }

            paragraph.append(trimmed)
            i += 1
        }
        flushParagraph()
        return blocks
    }

    private static func indentColumns(_ line: String) -> Int {
        var cols = 0
        for ch in line {
            if ch == " " { cols += 1 }
            else if ch == "\t" { cols += 4 - (cols % 4) }
            else { break }
        }
        return cols
    }

    private static func stripIndent(_ line: String, upTo columns: Int) -> String {
        guard columns > 0 else { return line }
        var cols = 0
        var idx = line.startIndex
        while idx < line.endIndex, cols < columns {
            let ch = line[idx]
            if ch == " " { cols += 1 }
            else if ch == "\t" { cols += 4 - (cols % 4) }
            else { break }
            idx = line.index(after: idx)
        }
        let overshoot = max(0, cols - columns)
        return String(repeating: " ", count: overshoot) + String(line[idx...])
    }

    private static func isHTMLRule(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return lower == "<hr>" || lower == "<hr/>" || lower == "<hr />"
    }

    private static func htmlHeading(_ trimmed: String) -> (level: Int, text: String)? {
        guard trimmed.hasPrefix("<"), let openEnd = trimmed.firstIndex(of: ">") else { return nil }
        let openTag = String(trimmed[trimmed.index(after: trimmed.startIndex)..<openEnd])
            .trimmingCharacters(in: .whitespaces)
        let lower = openTag.lowercased()
        guard lower.count >= 2, lower.first == "h", let level = Int(String(lower.dropFirst().prefix(1))),
              (1...6).contains(level) else { return nil }
        let rest = lower.dropFirst(2)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        let close = "</h\(level)>"
        let bodyStart = trimmed.index(after: openEnd)
        guard trimmed.lowercased().hasSuffix(close),
              let closeIdx = trimmed.index(trimmed.endIndex, offsetBy: -close.count, limitedBy: bodyStart)
        else { return nil }
        let inner = String(trimmed[bodyStart..<closeIdx]).trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : (level, inner)
    }

    private static func isHTMLWrapperLine(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<a "), lower.hasSuffix("</a>"), let openEnd = lower.firstIndex(of: ">") {
            let inner = lower[lower.index(after: openEnd)..<lower.index(lower.endIndex, offsetBy: -4)]
            if inner.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        }
        let body = lower.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        let closing = body.hasPrefix("/")
        let nameSource = closing ? body.dropFirst().trimmingCharacters(in: .whitespaces) : body
        let tagName = String(nameSource.prefix { $0.isLetter || $0.isNumber })
        guard ["p", "div", "details", "center", "section", "figure", "figcaption"].contains(tagName) else {
            return false
        }
        return !trimmed.dropFirst().dropLast().contains("<")
    }

    private static func heading(_ s: String) -> (level: Int, text: String)? {
        var level = 0
        var idx = s.startIndex
        while idx < s.endIndex, s[idx] == "#", level < 6 {
            level += 1
            idx = s.index(after: idx)
        }
        guard level > 0, idx < s.endIndex, s[idx] == " " else { return nil }
        return (level, String(s[idx...]).trimmingCharacters(in: .whitespaces))
    }

    private static func tableCells(_ line: String) -> [String] {
        let t = line.trimmingCharacters(in: .whitespaces)
        let guarded = t.replacingOccurrences(of: "\\|", with: "\u{0}")
        var cells = guarded.components(separatedBy: "|").map {
            $0.replacingOccurrences(of: "\u{0}", with: "|").trimmingCharacters(in: .whitespaces)
        }
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func tableAlignments(_ line: String) -> [MarkdownTableAlign]? {
        let cells = tableCells(line)
        guard !cells.isEmpty else { return nil }
        var aligns: [MarkdownTableAlign] = []
        for c in cells {
            guard c.contains("-"), c.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            let left = c.hasPrefix(":"), right = c.hasSuffix(":")
            aligns.append(left && right ? .center : right ? .trailing : left ? .leading : .auto)
        }
        return aligns
    }

    private static func setextLevel(_ trimmed: String) -> Int? {
        guard trimmed.count >= 2, let f = trimmed.first, f == "=" || f == "-",
              trimmed.allSatisfy({ $0 == f }) else { return nil }
        return f == "=" ? 1 : 2
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func taskBox(_ text: inout String) -> String? {
        for (prefix, box) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            return box
        }
        for (prefix, box) in [("[ ]", "☐"), ("[x]", "☑"), ("[X]", "☑")] where text == prefix {
            text = ""
            return box
        }
        return nil
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var n = 0
        for ch in line {
            if ch == " " { n += 1 }
            else if ch == "\t" { n += 4 }
            else { break }
        }
        return n
    }

    private static func listItem(_ line: String) -> MarkdownListItem? {
        let t = line.trimmingCharacters(in: .whitespaces)
        let indent = leadingSpaces(line) / 2

        if let first = t.first, first == "-" || first == "*" || first == "+" {
            let afterMarker = t.index(after: t.startIndex)
            if afterMarker < t.endIndex, t[afterMarker] == " " {
                var text = String(t[t.index(after: afterMarker)...]).trimmingCharacters(in: .whitespaces)
                if let box = taskBox(&text) {
                    return MarkdownListItem(marker: box, text: text, indent: indent, ordered: false)
                }
                return MarkdownListItem(marker: "•", text: text, indent: indent, ordered: false)
            }
            return nil
        }

        if let sep = t.firstIndex(where: { $0 == "." || $0 == ")" }) {
            let num = t[t.startIndex..<sep]
            let afterSep = t.index(after: sep)
            if !num.isEmpty, num.allSatisfy(\.isNumber),
               afterSep < t.endIndex, t[afterSep] == " " {
                let text = String(t[afterSep...]).trimmingCharacters(in: .whitespaces)
                return MarkdownListItem(marker: num + ".", text: text, indent: indent, ordered: true)
            }
        }
        return nil
    }
}
