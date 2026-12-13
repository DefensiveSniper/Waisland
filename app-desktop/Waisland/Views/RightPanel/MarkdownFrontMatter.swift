import Foundation

/// Markdown 文首 `---` 包起来的 YAML 头（知识库页面与投稿都有）：拆成「键: 值」列表与正文。
enum MarkdownFrontMatter {
    struct Field: Equatable {
        let key: String
        var value: String
    }

    /// 没有成对的 `---` 时返回 nil；续行并到上一项，值去掉成对引号。
    static func split(_ text: String) -> (fields: [Field], body: String)? {
        let lines = (text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text).components(separatedBy: "\n")
        func bare(_ line: String) -> String { line.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = lines.first, bare(first) == "---",
              let close = lines.indices.dropFirst().first(where: { ["---", "..."].contains(bare(lines[$0])) }) else {
            return nil
        }
        var fields: [Field] = []
        for raw in lines[1..<close] {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            let indented = line.hasPrefix(" ") || line.hasPrefix("\t") || line.hasPrefix("-")
            if !indented, let colon = line.firstIndex(of: ":") {
                let key = bare(String(line[..<colon]))
                let value = unquote(bare(String(line[line.index(after: colon)...])))
                if !key.isEmpty { fields.append(Field(key: key, value: value)) }
            } else if !fields.isEmpty, !bare(line).isEmpty {
                let last = fields.count - 1
                fields[last].value += (fields[last].value.isEmpty ? "" : " ") + bare(line)
            }
        }
        let body = lines[(close + 1)...].joined(separator: "\n")
        return (fields, String(body.drop { $0.isNewline }))
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, let head = value.first, head == value.last, head == "\"" || head == "'" else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}
