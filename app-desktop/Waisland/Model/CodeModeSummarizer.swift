import Foundation

/// code mode 的 `exec` 输入是 JS 源码而非 shell,过 CommandSummarizer 会把 `//` 当路径
/// 提炼成「运行 /」。这里分两半呈现:标题取模型自报意图(pragma 的 `description`,
/// 内核提示词已要求 5–10 词主动语态),行尾摘要取脚本里第一个真实 `tools.*` 调用 ——
/// 意图读得懂,真实调用可对账,模型措辞漂移时不至于只剩一句自述。
enum CodeModeSummarizer {

    private static let pragmaPrefix = "// @exec:"
    /// `await tools.exec_command(...)` / `tools.mcp__x__y(...)`:JS 专属形态,shell 里不出现。
    private static let toolCallPattern = #"\btools\.([A-Za-z_$][A-Za-z0-9_$]*)\s*\("#

    /// 是否 exec 的 JS 源码。pragma 是可选字段,故再认 `tools.*` 调用形态,兜住不写 pragma 的脚本。
    static func isExecSource(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(pragmaPrefix) { return true }
        return trimmed.range(of: toolCallPattern, options: .regularExpression) != nil
    }

    /// 模型自报意图,原样返回。不在数据层截断:标题的省略号只表示「进行中」,
    /// 塞个截断标记进去两种含义就混了;放不下由视图截。
    static func intent(_ raw: String) -> String? {
        guard let text = pragmaJSON(raw)?["description"] as? String else { return nil }
        let desc = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return desc.isEmpty ? nil : desc
    }

    /// 行尾摘要。**只有一个调用时程序就是那次调用**,直接给它的真实摘要 —— 此时不铺
    /// 子行,行尾再写「tools.exec_command(…)」这一行就什么也没说。多调用给首个 + 计数。
    /// 一个都没有则退回脚本首行原文(认不出就显示原文,不猜)。
    static func callSummary(_ raw: String, limit: Int = 60) -> String? {
        let body = codeBody(raw)
        let found = calls(body)
        if found.count == 1 { return callDetail(found[0], limit: limit) }
        guard let first = found.first else {
            guard let line = body.split(separator: "\n").lazy
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty }) else { return nil }
            return line.count > limit ? String(line.prefix(limit)) + "…" : line
        }
        return "tools.\(first.name)(…) +\(found.count - 1)"
    }

    /// 意图全文 + 每个调用一块(工具名 + 真实参数)。贴 JS 原文读不了:参数里的整段
    /// shell 其 `\n` 是转义字符不是换行,靠 JSON 解码还原。
    /// `includeIntent: false` 供详情窗:标题栏已经写着意图,正文不必再抄一遍。
    static func fullSummary(_ raw: String, limit: Int = 2000,
                            includeIntent: Bool = true) -> String? {
        var blocks: [String] = []
        if includeIntent, let desc = intent(raw) { blocks.append(desc) }
        // 详情窗按 limit=.max 取不删减的一份,每个参数也得跟着放开。
        let perArgument = limit == .max ? Int.max : 800
        let found = calls(codeBody(raw))
        for call in found {
            blocks.append("tools.\(call.name)\n"
                          + renderArgument(call.argument, limit: perArgument))
        }
        // 一个 tools.* 都认不出(纯计算脚本)时退回原文,总比空着强。
        if found.isEmpty {
            let body = codeBody(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { blocks.append(body) }
        }
        guard !blocks.isEmpty else { return nil }
        let text = blocks.joined(separator: "\n\n")
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // MARK: - 解析

    /// 首行 pragma 的 JSON 体;非 pragma 开头或 JSON 不合法都返回 nil。
    private static func pragmaJSON(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(pragmaPrefix) else { return nil }
        let line = trimmed.prefix(while: { $0 != "\n" }).dropFirst(pragmaPrefix.count)
        guard let data = line.trimmingCharacters(in: .whitespaces).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    /// 去掉 pragma 行后的脚本正文。
    private static func codeBody(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(pragmaPrefix),
              let newline = trimmed.firstIndex(of: "\n") else { return trimmed }
        return String(trimmed[trimmed.index(after: newline)...])
    }

    // MARK: - 调用切块

    struct Call { let name: String; let argument: String }

    /// 脚本里的全部 `tools.*` 调用,按出现序。供子行渲染:resume 链的嵌套调用不入
    /// rollout,静态解析是那条链唯一的子行来源。
    static func toolCalls(_ raw: String) -> [Call] { calls(codeBody(raw)) }

    /// 单次调用的参数正文。子行的详情窗/悬停按它铺全文,行内摘要从它取首行。
    static func callBody(_ call: Call, limit: Int = 800) -> String {
        renderArgument(call.argument, limit: limit)
    }

    /// 单次调用还原成调用原文(`tools.NAME(ARG)`)。子行的输入原文就是它,
    /// 详情窗据此与父行走同一条渲染路径,两级不会各写一套。
    static func callSource(_ call: Call) -> String { "tools.\(call.name)(\(call.argument))" }

    /// 行内摘要:主参数里第一条**实质**命令行(壳词行让位,见 CommandSummarizer),
    /// 一条都没有则退回首行原文。实时链与 resume 链共用,防两条链词形漂移。
    /// 次要参数行的开头记号(行内摘要据此跳过它们)。
    static let secondaryArgsPrefix = "参数："

    static func callDetail(_ call: Call, limit: Int = 60) -> String? {
        // 在**全文**里挑行再截:先截会把实质命令行连同壳词一起切掉。
        let lines = callBody(call, limit: .max)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        // 无主参数正文时（首行即「参数：」），合并全部次要参数行以免只露出首个空键。
        let line: String
        if first.hasPrefix(secondaryArgsPrefix) {
            let firstArg = String(first.dropFirst(secondaryArgsPrefix.count))
            line = secondaryArgsPrefix + ([firstArg] + lines.dropFirst()).joined(separator: "，")
        } else {
            line = lines.prefix(while: { !$0.hasPrefix(secondaryArgsPrefix) })
                .first(where: { CommandSummarizer.isSubstantive($0) }) ?? first
        }
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    /// 扫出 `tools.NAME(ARG)`,括号按嵌套配平,引号内(含转义)的括号不算数。
    private static func calls(_ body: String) -> [Call] {
        let chars = Array(body)
        var found: [Call] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == "t", i + 6 <= chars.count,
                  String(chars[i ..< i + 6]) == "tools." else { i += 1; continue }
            var j = i + 6
            var name = ""
            while j < chars.count, chars[j].isLetter || chars[j].isNumber
                    || chars[j] == "_" || chars[j] == "$" {
                name.append(chars[j]); j += 1
            }
            while j < chars.count, chars[j] == " " || chars[j] == "\n" || chars[j] == "\t" { j += 1 }
            guard !name.isEmpty, j < chars.count, chars[j] == "(" else { i = max(j, i + 1); continue }
            let (argument, end) = balancedArgument(chars, from: j)
            found.append(Call(name: name, argument: argument))
            i = end
        }
        return found
    }

    /// 从左括号扫到配对的右括号,返回括号内原文与右括号后的下标。
    private static func balancedArgument(_ chars: [Character], from open: Int) -> (String, Int) {
        var depth = 0, k = open, argument = ""
        var inSingle = false, inDouble = false, inBacktick = false, escaped = false
        while k < chars.count {
            let c = chars[k]
            let inString = inSingle || inDouble || inBacktick
            if escaped { argument.append(c); escaped = false; k += 1; continue }
            if c == "\\", inString { argument.append(c); escaped = true; k += 1; continue }
            if !inDouble, !inBacktick, c == "'" { inSingle.toggle() }
            else if !inSingle, !inBacktick, c == "\"" { inDouble.toggle() }
            else if !inSingle, !inDouble, c == "`" { inBacktick.toggle() }
            else if !inString, c == "(" {
                depth += 1
                k += 1
                if depth == 1 { continue }   // 最外层左括号本身不进参数
                argument.append(c)
                continue
            } else if !inString, c == ")" {
                depth -= 1
                if depth == 0 { return (argument.trimmingCharacters(in: .whitespacesAndNewlines), k + 1) }
            }
            argument.append(c); k += 1
        }
        return (argument.trimmingCharacters(in: .whitespacesAndNewlines), k)
    }

    /// 主参数键:值往往是整段脚本/正文,单独成块显示;其余键压成一行附在后面。
    /// `explanation` 殿后 —— update_plan 只有它是人话,不提上来行内只剩一串 JSON。
    private static let mainKeys = ["cmd", "command", "input", "script", "code",
                                   "content", "text", "path", "query", "explanation"]

    /// 参数正文。能当 JSON 解就走结构化(JSON 解码顺带把 `\n` 还原成真换行);
    /// 解不了(JS 对象字面量、模板串)退回原文并还原常见转义。
    /// `limit == .max` 是详情窗:次要参数各占一行、结构化值铺开,一律不截断。
    private static func renderArgument(_ argument: String, limit: Int = 800) -> String {
        guard let object = objectLiteral(argument)
        else { return clamp(unescape(argument), limit) }

        let unabridged = limit == .max
        var lines: [String] = []
        var usedKey: String?
        if let key = mainKeys.first(where: { object[$0] is String }) {
            lines.append(clamp((object[key] as? String) ?? "", limit))
            usedKey = key
        }
        // 次要参数前面挂「参数：」:压成一行还是各占一行都留着,否则详情窗里
        // 这几行会被读成脚本正文的一部分。
        let rest = object.keys.sorted().filter { $0 != usedKey }.map { key -> String in
            unabridged ? "\(key)=\(scalar(object[key], pretty: true))"
                       : "\(key)=\(clamp(scalar(object[key]), 60))"
        }
        if !rest.isEmpty {
            lines.append(secondaryArgsPrefix + rest.joined(separator: unabridged ? "\n" : "，"))
        }
        return lines.joined(separator: "\n")
    }

    /// 参数对象。先按 JSON 解;解不了再按 JS 对象字面量归一(裸键补引号、单引号转双引号)
    /// 后重试 —— 模型写的实参大多是 `{action:"click"}` 这种裸键形态,不归一子行只能显示
    /// 一整行 JS 原文。模板串/表达式仍解不了,交给调用方回退原文。
    private static func objectLiteral(_ argument: String) -> [String: Any]? {
        if let data = argument.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        guard let data = normalizedLiteral(argument).data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// JS 对象字面量 → JSON 文本。只做两件事:裸键补双引号、单引号串换双引号;
    /// 字符串内部一律原样保留(转义字符不碰)。
    private static func normalizedLiteral(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        var inSingle = false, inDouble = false, inBacktick = false, escaped = false
        // 键位:紧跟 `{` 或 `,` 之后(跳过空白)的标识符才算键,值里的标识符不动。
        var atKeyPosition = false
        while i < chars.count {
            let c = chars[i]
            if escaped { out.append(c); escaped = false; i += 1; continue }
            if c == "\\", inSingle || inDouble || inBacktick {
                out.append(c); escaped = true; i += 1; continue
            }
            if inSingle {
                if c == "'" { inSingle = false; out.append("\"") }
                else if c == "\"" { out.append("\\\"") }
                else { out.append(c) }
                i += 1; continue
            }
            if inDouble || inBacktick {
                if c == "\"" && inDouble { inDouble = false }
                if c == "`" && inBacktick { return text }   // 模板串不可靠,放弃归一
                out.append(c); i += 1; continue
            }
            switch c {
            case "'": inSingle = true; out.append("\""); i += 1
            case "\"": inDouble = true; out.append(c); i += 1
            case "`": inBacktick = true; i += 1
            case "{", ",": atKeyPosition = true; out.append(c); i += 1
            case " ", "\n", "\t", "\r": out.append(c); i += 1
            case ":": atKeyPosition = false; out.append(c); i += 1
            default:
                guard atKeyPosition, c.isLetter || c == "_" || c == "$" else {
                    if c == "[" || c == "(" { atKeyPosition = false }
                    out.append(c); i += 1; continue
                }
                var ident = ""
                var j = i
                while j < chars.count, chars[j].isLetter || chars[j].isNumber
                        || chars[j] == "_" || chars[j] == "$" {
                    ident.append(chars[j]); j += 1
                }
                var k = j
                while k < chars.count, chars[k] == " " || chars[k] == "\n" || chars[k] == "\t" { k += 1 }
                if k < chars.count, chars[k] == ":" {
                    out.append("\"\(ident)\"")
                    i = j
                } else {
                    out.append(ident); i = j
                }
                atKeyPosition = false
            }
        }
        return out
    }

    /// `pretty` 供详情窗:结构化值(plan 数组等)铺成多行。键必须排序 ——
    /// 反序列化后的字典无序,不定序会让同一次调用每次重建换一个词形。
    private static func scalar(_ value: Any?, pretty: Bool = false) -> String {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case let v?:
            var options: JSONSerialization.WritingOptions = [.fragmentsAllowed,
                                                             .withoutEscapingSlashes]
            if pretty { options.formUnion([.prettyPrinted, .sortedKeys]) }
            let data = try? JSONSerialization.data(withJSONObject: v, options: options)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\(v)"
        default: return ""
        }
    }

    private static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
    }

    private static func clamp(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
