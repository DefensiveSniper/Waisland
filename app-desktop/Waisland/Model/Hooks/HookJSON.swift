import Foundation

/// 保序的 JSON 值:改用户配置时只动 WAI 自己的条目,其余键的顺序、数字写法原样保留。
indirect enum HookJSON: Equatable {
    struct Member: Equatable {
        var key: String
        var value: HookJSON
    }

    case object([Member])
    case array([HookJSON])
    case string(String)
    /// 数字保留原文,避免 1.0 → 1、大整数丢精度这类改写。
    case number(String)
    case bool(Bool)
    case null

    subscript(key: String) -> HookJSON? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.key == key }?.value
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var arrayValue: [HookJSON]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var members: [Member]? {
        if case .object(let m) = self { return m }
        return nil
    }

    /// 有则原位替换,无则追加到末尾;传 nil 删除该键。
    mutating func set(_ key: String, _ value: HookJSON?) {
        guard case .object(var members) = self else { return }
        if let i = members.firstIndex(where: { $0.key == key }) {
            if let value { members[i].value = value } else { members.remove(at: i) }
        } else if let value {
            members.append(Member(key: key, value: value))
        }
        self = .object(members)
    }

    // MARK: - Parse

    struct ParseError: Error, CustomStringConvertible {
        let offset: Int
        let reason: String
        var description: String { "JSON 第 \(offset) 字节:\(reason)" }
    }

    static func parse(_ data: Data) throws -> HookJSON {
        var parser = Parser(bytes: Array(data))
        parser.skipSpace()
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.i == parser.bytes.count else { throw parser.fail("多余的内容") }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { i = 3 }
        }

        func fail(_ reason: String) -> ParseError { ParseError(offset: i, reason: reason) }

        mutating func skipSpace() {
            while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        }

        mutating func value(depth: Int) throws -> HookJSON {
            guard depth < 256 else { throw fail("嵌套过深") }
            guard i < bytes.count else { throw fail("意外结束") }
            switch bytes[i] {
            case UInt8(ascii: "{"): return try object(depth: depth)
            case UInt8(ascii: "["): return try array(depth: depth)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try literal("true"); return .bool(true)
            case UInt8(ascii: "f"): try literal("false"); return .bool(false)
            case UInt8(ascii: "n"): try literal("null"); return .null
            default: return .number(try number())
            }
        }

        mutating func literal(_ word: String) throws {
            let w = Array(word.utf8)
            guard i + w.count <= bytes.count, bytes[i..<(i + w.count)].elementsEqual(w) else {
                throw fail("无法识别的值")
            }
            i += w.count
        }

        mutating func object(depth: Int) throws -> HookJSON {
            i += 1
            var members: [Member] = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(members) }
            while true {
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw fail("缺少键名") }
                let key = try string()
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw fail("缺少冒号") }
                i += 1
                skipSpace()
                members.append(Member(key: key, value: try value(depth: depth + 1)))
                skipSpace()
                guard i < bytes.count else { throw fail("对象未闭合") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(members) }
                throw fail("对象里缺少逗号")
            }
        }

        mutating func array(depth: Int) throws -> HookJSON {
            i += 1
            var items: [HookJSON] = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
            while true {
                skipSpace()
                items.append(try value(depth: depth + 1))
                skipSpace()
                guard i < bytes.count else { throw fail("数组未闭合") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
                throw fail("数组里缺少逗号")
            }
        }

        mutating func string() throws -> String {
            i += 1
            var out: [UInt8] = []
            while i < bytes.count {
                let b = bytes[i]
                if b == UInt8(ascii: "\"") {
                    i += 1
                    guard let s = String(bytes: out, encoding: .utf8) else { throw fail("非法 UTF-8") }
                    return s
                }
                if b < 0x20 { throw fail("字符串里有未转义的控制字符") }
                if b != UInt8(ascii: "\\") { out.append(b); i += 1; continue }
                i += 1
                guard i < bytes.count else { break }
                let e = bytes[i]
                i += 1
                switch e {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar), i + 1 < bytes.count,
                       bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        i += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw fail("代理对不完整") }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    }
                    guard let u = Unicode.Scalar(scalar) else { throw fail("非法 Unicode 转义") }
                    out.append(contentsOf: Array(String(Character(u)).utf8))
                default:
                    throw fail("非法转义")
                }
            }
            throw fail("字符串未闭合")
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= bytes.count,
                  let v = UInt32(String(decoding: bytes[i..<(i + 4)], as: UTF8.self), radix: 16) else {
                throw fail("非法 \\u 转义")
            }
            i += 4
            return v
        }

        mutating func number() throws -> String {
            let start = i
            let allowed = Set("+-0123456789.eE".utf8)
            while i < bytes.count, allowed.contains(bytes[i]) { i += 1 }
            let text = String(decoding: bytes[start..<i], as: UTF8.self)
            guard !text.isEmpty, Double(text) != nil else { throw fail("非法数字") }
            return text
        }
    }

    // MARK: - Serialize

    /// 排版风格,从原文件推断:缩进与冒号两侧的空格(JSON.stringify 为 `": "`,Apple 为 `" : "`)。
    struct Style: Equatable {
        var indent = "  "
        var colon = ": "
        var trailingNewline = true

        static func detect(_ text: String) -> Style {
            var style = Style()
            style.trailingNewline = text.hasSuffix("\n")
            if text.contains("\" : ") { style.colon = " : " }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let lead = line.prefix { $0 == " " || $0 == "\t" }
                if !lead.isEmpty { style.indent = String(lead); break }
            }
            return style
        }
    }

    func pretty(_ style: Style = Style()) -> String {
        var out = ""
        write(pretty: &out, style: style, level: 0)
        if style.trailingNewline { out += "\n" }
        return out
    }

    private func write(pretty out: inout String, style: Style, level: Int) {
        let pad = String(repeating: style.indent, count: level + 1)
        let closePad = String(repeating: style.indent, count: level)
        switch self {
        case .object(let members):
            guard !members.isEmpty else { out += "{}"; return }
            out += "{\n"
            for (n, m) in members.enumerated() {
                out += pad + Self.quote(m.key) + style.colon
                m.value.write(pretty: &out, style: style, level: level + 1)
                out += n == members.count - 1 ? "\n" : ",\n"
            }
            out += closePad + "}"
        case .array(let items):
            guard !items.isEmpty else { out += "[]"; return }
            out += "[\n"
            for (n, item) in items.enumerated() {
                out += pad
                item.write(pretty: &out, style: style, level: level + 1)
                out += n == items.count - 1 ? "\n" : ",\n"
            }
            out += closePad + "]"
        default:
            out += compact(sortKeys: false)
        }
    }

    /// 紧凑输出;sortKeys 按 UTF-8 字节序排键,与 serde_json 的规范化结果一致(Codex 信任哈希用)。
    func compact(sortKeys: Bool) -> String {
        switch self {
        case .object(let members):
            let ordered = sortKeys
                ? members.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
                : members
            return "{" + ordered.map { Self.quote($0.key) + ":" + $0.value.compact(sortKeys: sortKeys) }
                .joined(separator: ",") + "}"
        case .array(let items):
            return "[" + items.map { $0.compact(sortKeys: sortKeys) }.joined(separator: ",") + "]"
        case .string(let s): return Self.quote(s)
        case .number(let n): return n
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        }
    }

    /// 只转义 JSON 必须转义的字符;`/` 与非 ASCII 原样输出(与 serde_json、JSON.stringify 相同)。
    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out + "\""
    }
}
