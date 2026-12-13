import Foundation

/// 行内 Markdown → AttributedString 共享渲染器，带缓存与中文标点粗体侧翼修补。
public enum MarkdownInline {
    private final class AttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, AttributedBox> = {
        let c = NSCache<NSString, AttributedBox>()
        c.countLimit = 1024
        return c
    }()

    // 避开 MathInline 占位码位（U+E000/E001），防止同段含粗体与公式时误剥定界符。
    private static let strongOpen: Character = "\u{E020}"
    private static let strongClose: Character = "\u{E021}"
    private static let strongPattern = try! NSRegularExpression(
        pattern: #"(`+[^`\n]*`+)|\*\*(?=\S)((?:(?!\*\*)[^\n])+?)(?<=\S)\*\*"#
    )

    public static func attributed(_ s: String) -> AttributedString {
        let key = s as NSString
        if let box = cache.object(forKey: key) { return box.value }
        var opts = AttributedString.MarkdownParsingOptions()
        opts.interpretedSyntax = .inlineOnlyPreservingWhitespace
        opts.failurePolicy = .returnPartiallyParsedIfPossible
        let (prepared, hoisted) = hoistStrong(s)
        var attributed = (try? AttributedString(markdown: prepared, options: opts)) ?? AttributedString(prepared)
        if hoisted { applyHoistedStrong(&attributed) }
        cache.setObject(AttributedBox(attributed), forKey: key)
        return attributed
    }

    private static func hoistStrong(_ s: String) -> (String, Bool) {
        guard s.contains("**") else { return (s, false) }
        let ns = s as NSString
        var out = ""
        var cursor = 0
        var hoisted = false
        for m in strongPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            if m.range(at: 1).location != NSNotFound {
                out += ns.substring(with: m.range)
            } else {
                out += String(strongOpen) + ns.substring(with: m.range(at: 2)) + String(strongClose)
                hoisted = true
            }
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return (out, hoisted)
    }

    private static func applyHoistedStrong(_ a: inout AttributedString) {
        while let open = a.characters.firstIndex(of: strongOpen) {
            guard let close = a.characters[open...].firstIndex(of: strongClose) else {
                a.characters.remove(at: open)
                continue
            }
            let inner = a.characters.index(after: open)..<close
            for run in a[inner].runs {
                var intent = run.inlinePresentationIntent ?? []
                intent.insert(.stronglyEmphasized)
                a[run.range].inlinePresentationIntent = intent
            }
            a.characters.remove(at: close)
            a.characters.remove(at: open)
        }
    }
}
