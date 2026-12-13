import Foundation

/// 从 shell 脚本里提炼「真正在跑什么」的命令词,供步骤标题使用(参考 codex parse_command
/// 对 Unknown 命令的处理思路)。首词提炼的旧做法会把 `export FOO=1 && python3 gen.py`
/// 显示成「运行 export」—— 这里跳过赋值、壳词、包装器与旗标,找到 `python3`。
enum CommandSummarizer {

    /// 无信息量的 shell 关键字/内建:跳过后继续在同段找真命令。
    private static let skipTokens: Set<String> = [
        "export", "shift", "eval", "exec", "true", ":", "wait",
        "if", "then", "elif", "else", "fi", "while", "until", "do", "done", "esac",
        "function", "!", "{", "}", "return", "break", "continue",
        // 包装器:透传给真命令,本身不是答案。
        "sudo", "env", "command", "builtin", "nohup", "time", "nice", "ionice",
        "stdbuf", "caffeinate", "timeout", "xargs", "setsid", "arch",
    ]

    /// 这些词之后的同段内容不再是命令(循环/条件头、读变量、cd 及各类只吃参数的内建),
    /// 整段放弃,去下一段找。
    private static let segmentKillers: Set<String> = [
        "for", "case", "select", "read", "test", "[", "[[",
        // `set -euo pipefail` 的 pipefail 是选项名不是命令,整段放弃去下一段。
        "set",
        "cd", "pushd", "popd", "unset", "local", "declare", "typeset", "readonly",
        "trap", "source", ".",
    ]

    /// 本身是命令但基本是输出噪音:只有全脚本找不到更好的候选时才用它当标题。
    private static let noiseCommands: Set<String> = ["echo", "printf"]

    /// 第一个有意义的命令词;找不到返回空串(调用方兜底「执行命令…」)。
    static func meaningfulName(_ script: String) -> String {
        var fallback = ""
        for segment in segments(script) {
            word: for word in segment {
                if segmentKillers.contains(word) { break word }
                if skipTokens.contains(word) { continue }
                // env 赋值前缀(FOO=1 cmd)、旗标、纯数字(timeout 10 cmd)、重定向。
                if word.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil { continue }
                if word.hasPrefix("-") { continue }
                if word.range(of: "^[0-9]+$", options: .regularExpression) != nil { continue }
                if word.range(of: "^[0-9]*[<>&]", options: .regularExpression) != nil { continue }
                var name = word
                if name.contains("/") { name = (name as NSString).lastPathComponent }
                if name.isEmpty { continue }
                if noiseCommands.contains(name) {
                    if fallback.isEmpty { fallback = name }
                    break word   // echo 段不再深挖,去下一段找真命令
                }
                return name
            }
        }
        return fallback
    }

    /// 这一行是不是实质命令:`set -euo pipefail` / `export …` / `printf …` 这类壳词与
    /// 噪音行不算 —— 脚本几乎都以它们开头,拿首行当摘要满屏都是同一句。
    static func isSubstantive(_ line: String) -> Bool {
        let name = meaningfulName(line)
        return !name.isEmpty && !noiseCommands.contains(name)
    }

    /// 引号感知的粗粒度切分:未被引号包裹的 `; | & 换行 ( )` 切段,段内按空白切词。
    /// 引号内的分隔符保留在词里(`python3 -c 'a; b'` 不会被切碎),引号字符本身剥掉。
    private static func segments(_ script: String) -> [[String]] {
        var result: [[String]] = []
        var segment: [String] = []
        var word = ""
        var inSingle = false, inDouble = false, escaped = false

        func endWord() {
            if !word.isEmpty { segment.append(word); word = "" }
        }
        func endSegment() {
            endWord()
            if !segment.isEmpty { result.append(segment); segment = [] }
        }

        for ch in script {
            if escaped { word.append(ch); escaped = false; continue }
            if ch == "\\" && !inSingle { escaped = true; continue }
            if ch == "'" && !inDouble { inSingle.toggle(); continue }
            if ch == "\"" && !inSingle { inDouble.toggle(); continue }
            if inSingle || inDouble { word.append(ch); continue }
            switch ch {
            case ";", "|", "&", "\n", "(", ")":
                endSegment()
            case " ", "\t":
                endWord()
            default:
                word.append(ch)
            }
        }
        endSegment()
        return result
    }
}
