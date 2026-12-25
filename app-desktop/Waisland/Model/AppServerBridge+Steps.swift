import Foundation
import ImageIO

extension AppServerBridge {
    // MARK: - Live status mapping

    /// Map a thread item to a short, specific activity label for the island.
    static func statusText(forItem item: [String: Any]) -> String? {
        guard let type = item["type"] as? String else { return nil }
        func str(_ k: String) -> String? { item[k] as? String }
        switch type {
        case "reasoning":       return "思考中…"
        case "plan":            return "规划中…"
        case "agentMessage":    return "回复中…"
        case "fileChange":      return "编辑文件…"
        case "imageView":
            // 电脑操作的截图沿用当前活动文案。
            if (str("id") ?? "").hasSuffix("-screenshot") { return nil }
            return "传送图像…"   // send_image 发图给用户 / view_image 看图
        case "imageGeneration": return "生成图像…"
        case "webSearch":
            return webSearchTitle(str("query"))
        case "mcpToolCall":
            let tool = str("tool") ?? "工具"
            return isImageTool(tool) ? "生成图像…" : "调用 \(tool)…"
        case "dynamicToolCall":
            let tool = str("tool") ?? "工具"
            if tool.contains("computer") { return computerStatusLabel }
            return isImageTool(tool) ? "生成图像…" : "调用 \(tool)…"
        case "commandExecution":
            return commandStatus(item)
        case "collabAgentToolCall":
            return collabTitle(item)
        default:                return nil
        }
    }

    /// 子智能体协作调用的行标题。派出那一步的标题由会话按任务名改写,这里只是兜底。
    static func collabTitle(_ item: [String: Any]) -> String {
        switch item["tool"] as? String {
        case "spawnAgent":  return "派出子智能体"
        case "sendInput":   return "给子智能体发消息"
        case "resumeAgent": return "唤醒子智能体"
        case "wait":        return "等待子智能体"
        case "closeAgent":  return "关闭子智能体"
        default:            return "子智能体协作"
        }
    }

    /// 子智能体协作调用(collabAgentToolCall)成步。派出那一步带上子线程、任务原文与模型,
    /// 它之后的运行状态不看这个调用自己的 status(调用一返回就是 completed),由子线程事件驱动。
    static func collabStep(id: String, item: [String: Any], completed: Bool) -> AgentStep {
        let tool = item["tool"] as? String
        let status = (item["status"] as? String)?.lowercased()
        let prompt = (item["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let receivers = item["receiverThreadIds"] as? [String] ?? []
        let failed = status == "failed"
        var state: AgentStep.State = failed ? .failed : ((completed || status == "completed") ? .done : .running)
        if tool == "spawnAgent" {
            if !failed { state = .running }
            let link = SubagentLink(threadID: receivers.first, prompt: prompt,
                                    model: (item["model"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                    effort: (item["reasoningEffort"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                    startedAt: Date())
            var spawn = AgentStep(id: id, title: SubagentRecord.title(forPrompt: prompt), detail: nil, state: state,
                                  failureNote: failed ? "没能派出子智能体" : nil,
                                  raw: prompt, subagent: link)
            spawn.kind = .agent
            return spawn
        }
        let detail = prompt.map { String($0.split(whereSeparator: \.isNewline).first ?? "").prefix(60) }.map(String.init)
        var step = AgentStep(id: id, title: collabTitle(item), detail: detail, state: state,
                             failureNote: failed ? "调用失败" : nil, raw: prompt)
        step.kind = .agent
        return step
    }

    /// 联网搜索标题(实时 item 与 rollout 重建共用同一词表)。
    static func webSearchTitle(_ query: String?) -> String {
        if let q = query, !q.isEmpty { return "联网搜索 “\(q.prefix(14))”…" }
        return "联网搜索…"
    }

    /// 实时事件与历史记录共用图像工具识别规则。
    static func isImageTool(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("image_gen") || n.contains("imagegen")
            || n.contains("gpt-image") || n.contains("gpt_image")
            || n.contains("generate_image") || n.contains("image_generation")
    }

    /// 图像生成和查看事件使用不同的本地文件字段。
    static func imagePath(from item: [String: Any], key: String = "savedPath") -> String? {
        let raw = item[key] ?? item[Self.snakeCase(key)]
        if let s = raw as? String, !s.isEmpty { return s }
        if let obj = raw as? [String: Any],
           let s = (obj["path"] ?? obj["value"]) as? String, !s.isEmpty { return s }
        return nil
    }

    /// camelCase → snake_case(仅用于事件字段名的宽容回退,如 savedPath → saved_path)。
    private static func snakeCase(_ key: String) -> String {
        var out = ""
        for ch in key {
            if ch.isUppercase { out.append("_"); out.append(ch.lowercased()) }
            else { out.append(ch) }
        }
        return out
    }

    private static func commandStatus(_ item: [String: Any]) -> String {
        let actions = item["commandActions"] as? [[String: Any]] ?? []
        let kinds = actions.compactMap { $0["type"] as? String }
        if !kinds.isEmpty {
            if kinds.allSatisfy({ $0 == "read" })      { return "读取文件…" }
            if kinds.allSatisfy({ $0 == "listFiles" }) { return "浏览目录…" }
            if kinds.allSatisfy({ $0 == "search" })    { return "搜索内容…" }
        }
        let raw = (actions.first?["command"] as? String) ?? (item["command"] as? String) ?? ""
        return commandTitle(raw)
    }

    /// 命令标题由实时事件与历史重建共用。
    static func nestedCallTitle(_ tool: String) -> String {
        switch tool {
        case "exec_command", "shell_command": return "执行命令…"
        case "write_stdin":                   return "写入输入…"
        case "computer":                      return computerStatusLabel
        case "apply_patch":                   return "编辑文件…"
        case "web_search":                    return webSearchTitle(nil)
        case "send_image", "view_image":      return "传送图像…"
        case "update_plan":                   return "规划中…"
        case "tool_search":                   return "查找工具…"
        default:
            // JS 里 MCP 工具名带 `mcp__<server>__` 前缀,实时链的 item 只有裸名;不剥两条链各说一套。
            let bare = tool.hasPrefix("mcp__")
                ? String(tool[(tool.range(of: "__", options: .backwards)?.upperBound
                               ?? tool.startIndex)...])
                : tool
            return isImageTool(bare) ? "生成图像…" : "调用 \(bare)…"
        }
    }

    /// 剥离命令元数据，只展示实际输出。
    static func execOutputBody(_ output: String) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard let idx = lines.prefix(6).firstIndex(of: "Output:") else { return output }
        return lines[(idx + 1)...].joined(separator: "\n")
    }

    /// 长时进程的输出不随启动它的那次调用返回,而是靠后续轮询分块收 —— 头部这行是
    /// 唯一的关联键,据它把各块并回启动行。非长时进程没有这行。
    static func runningSessionID(in output: String) -> Int? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).prefix(6) {
            if line == "Output:" { break }
            if let r = line.range(of: "running with session ID ") {
                return Int(line[r.upperBound...].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    /// 写进长时进程 stdin 的内容 → 可读词形。控制字符本身不可见,直接铺会是空行,
    /// 常见的中断/EOF 按键给出通名。
    static func stdinDisplay(_ chars: String) -> String {
        switch chars {
        case "\u{03}": return "Ctrl-C（中断）"
        case "\u{04}": return "Ctrl-D（结束输入）"
        case "\u{1A}": return "Ctrl-Z（挂起）"
        default:
            let trimmed = chars.trimmingCharacters(in: .newlines)
            return trimmed.isEmpty ? "回车" : trimmed
        }
    }

    static func commandTitle(_ raw: String) -> String {
        // exec 是 JS 不进 shell 词表;一个 cell 常含多个动作,里面调了 image_gen
        // 也不该被顶成「生成图像」,故排在图像判定之前。
        if CodeModeSummarizer.isExecSource(raw) {
            return CodeModeSummarizer.intent(raw) ?? "运行代码…"
        }
        if isImageTool(raw) || raw.contains("image_gen.py") { return "生成图像…" }  // imagegen-skill CLI fallback
        let name = Self.prettyCommandName(raw)
        return name.isEmpty ? "执行命令…" : "运行 \(name)…"
    }

    // MARK: - 处理过程步骤(transcript 折叠列表的数据源)

    /// 只为能展示的工具事件生成步骤快照。
    static func thinkingStep(id: String, content: [String], summary: [String]) -> AgentStep? {
        let raw = content.joined()
        let text = (raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? summary.joined(separator: "\n\n") : raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let firstLine = text.split(whereSeparator: \.isNewline).first.map {
            $0.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        } ?? ""
        var step = AgentStep(id: id, title: "思考", detail: firstLine, state: .done, failureNote: nil,
                             full: text == firstLine ? nil : text, raw: text, isThinking: true)
        step.kind = .thinking
        return step
    }

    /// 岛内工具 tell_user 的调用(内核以 mcpToolCall 发出,server 是 waisland)。
    static func isTellUser(_ item: [String: Any]) -> Bool {
        item["type"] as? String == "mcpToolCall" && item["tool"] as? String == "tell_user"
            && (item["server"] as? String ?? "waisland") == "waisland"
    }

    /// 完成且没失败的 tell_user 带的文字;不是或还没完成返回 nil。
    static func tellUserText(_ item: [String: Any]) -> String? {
        guard isTellUser(item), (item["status"] as? String)?.lowercased() == "completed" else { return nil }
        let args: [String: Any]? = {
            if let dict = item["arguments"] as? [String: Any] { return dict }
            if let raw = item["arguments"] as? String,
               let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] { return obj }
            return nil
        }()
        let text = (args?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    static func stepSnapshot(forItem item: [String: Any], completed: Bool) -> AgentStep? {
        guard let type = item["type"] as? String,
              let id = item["id"] as? String else { return nil }
        // 电脑截图仍投递给聊天图片区，详情随读取动作展示。
        if type == "imageView", id.hasSuffix("-screenshot") { return nil }
        if isTellUser(item) { return nil }   // tell_user 显示成正文,不出步骤行
        // 思考只在完成时成行:开始时还没有文字,也可能整条只有签名(不成行)
        if type == "reasoning" {
            guard completed else { return nil }
            return thinkingStep(id: id, content: item["content"] as? [String] ?? [],
                                summary: item["summary"] as? [String] ?? [])
        }
        if type == "collabAgentToolCall" {
            return collabStep(id: id, item: item, completed: completed)
        }
        let stepTypes: Set<String> = ["commandExecution", "fileChange", "webSearch",
                                      "mcpToolCall", "dynamicToolCall",
                                      "imageGeneration", "imageView"]
        guard stepTypes.contains(type) else { return nil }
        if type == "imageGeneration" {
            return imageGenerationStep(
                id: id, status: item["status"] as? String,
                revisedPrompt: (item["revisedPrompt"] ?? item["revised_prompt"]) as? String,
                savedPath: imagePath(from: item), completed: completed)
        }

        let title = statusText(forItem: item) ?? "处理中…"
        var detail: String?
        var failureNote: String?
        var full: String?
        var rawInput: String?
        var output: String?

        // 终态判定:优先 item 自带 status(inProgress/completed/failed/declined),
        // 没有 status 的类型(webSearch/imageView)按通知种类判定。
        let status = (item["status"] as? String)?.lowercased()
        var state: AgentStep.State
        switch status {
        case "failed":     state = .failed
        case "declined":   state = .failed; failureNote = "未获批准"
        case "completed":  state = .done
        case "inprogress": state = .running
        default:           state = completed ? .done : .running
        }

        switch type {
        case "commandExecution":
            let raw = (item["command"] as? String)
                ?? ((item["commandActions"] as? [[String: Any]])?.first?["command"] as? String)
                ?? ""
            // 无命令正文 = 长时进程的轮询(unified_exec 空写入),铺出来是一串无信息的
            // 「执行命令」;模型的语义动作一定带命令。
            guard !raw.isEmpty else { return nil }
            (detail, full) = commandDetail(raw)
            rawInput = raw
            // 剥掉 unified_exec 的元数据头,与 resume 链同口径:详情窗要进程输出,不是运行时账目。
            output = (item["aggregatedOutput"] as? String)
                .map { String(execOutputBody($0).prefix(20000)) }
            // 退出码非零即失败(部分链路只回 exitCode 不置 status)。
            if let code = item["exitCode"] as? Int, code != 0 { state = .failed }
            if state == .failed, failureNote == nil {
                // 输出尾行最能说明问题,其次退出码;拒绝原因(未获批准)在上面已定。
                failureNote = lastOutputLine(item["aggregatedOutput"] as? String)
                    ?? (item["exitCode"] as? Int).flatMap { $0 != 0 ? "退出码 \($0)" : nil }
                    ?? "命令失败"
            }
        case "webSearch":
            // 带上实际执行检索的 provider：客户端有多 provider 回退，只看结果无法察觉
            // 首选是否已静默失效(如 Key 过期后一直由次选顶着)。
            let q = (item["query"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let provider = (item["provider"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            detail = webSearchDetail(q, provider: provider)
            if let q, q.count > 14 { full = q }   // 标题里的 query 截到 14 字
            rawInput = webSearchQueries(item) ?? q
            // hosted 的检索结果不回流内核,来源表恒空;只有客户端 provider 有输出。
            output = webSourcesText(item["sources"] as? [[String: Any]] ?? [])
        case "fileChange":
            let changes = item["changes"] as? [[String: Any]] ?? []
            detail = fileChangeSummary(changes, includeDiffStat: completed)
            // 摘要只留前两个文件名,悬停给完整路径清单。
            if changes.count > 2 {
                full = changes.compactMap { $0["path"] as? String }.joined(separator: "\n")
            }
            // 详情窗给补丁原文,每个文件一段。
            rawInput = changes.compactMap { change -> String? in
                guard let path = change["path"] as? String else { return nil }
                return "\(path)\n\((change["diff"] as? String) ?? "")"
            }.joined(separator: "\n\n")
            if state == .failed, failureNote == nil { failureNote = "补丁未能应用" }
        case "mcpToolCall":
            let server = (item["server"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // 凭证工具的密码与 Key 只给模型,步骤行与详情窗里打码
            let tool = item["tool"] as? String
            let arguments = CredentialTools.displayArguments(tool: tool, item["arguments"])
            rawInput = prettyJSON(arguments)
            (detail, full) = toolCallDetail(arguments, source: server)
            if let result = item["result"] as? [String: Any] {
                output = CredentialTools.displayResult(tool: tool, toolContentText(result["content"] as? [[String: Any]] ?? [])
                    ?? prettyJSON(result["structuredContent"] ?? result["structured_content"]))
            }
            if let err = item["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty {
                state = .failed
                failureNote = firstLineSummary(msg)
            }
        case "dynamicToolCall":
            rawInput = prettyJSON(item["arguments"])
            (detail, full) = toolCallDetail(item["arguments"], source: nil)
            output = toolContentText((item["contentItems"] as? [[String: Any]])
                ?? (item["content_items"] as? [[String: Any]]) ?? [])
            if item["success"] as? Bool == false {
                state = .failed
                if failureNote == nil { failureNote = "调用失败" }
            }
        case "imageView":
            detail = imagePath(from: item, key: "path").map { ($0 as NSString).lastPathComponent }
        default:
            break
        }

        var step = AgentStep(id: id, title: title, detail: detail, state: state,
                             failureNote: failureNote, full: full,
                             raw: rawInput?.isEmpty == false ? rawInput : nil, output: output)
        step.kind = stepKind(type: type, item: item)
        if type == "commandExecution" {
            step.processID = (item["processId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            step.exitCode = item["exitCode"] as? Int
            // 模型写了说明就用说明当标题,命令原文留在行尾
            if let description = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !description.isEmpty {
                step.title = description
            }
        }
        // 命令、MCP、动态工具收尾时内核报了耗时,比岛这边按到达时刻算的准
        if state != .running, let ms = ((item["durationMs"] ?? item["duration_ms"]) as? NSNumber)?.doubleValue, ms >= 0 {
            step.duration = ms / 1000
        }
        return step
    }

    /// 图像生成步骤与历史重建共用相同的文件信息。
    static func imageGenerationStep(id: String, status: String?, revisedPrompt: String?,
                                    savedPath: String?, completed: Bool) -> AgentStep {
        let state: AgentStep.State
        switch status?.lowercased() {
        case "failed", "incomplete": state = .failed
        case "completed":            state = .done
        default:                     state = completed ? .done : .running
        }
        let prompt = (revisedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        let path = savedPath.flatMap { $0.isEmpty ? nil : $0 }
        let output = path.map { path in
            "\(path)\n" + (imageFileFacts(path) ?? "图片文件已不在本机")
        }
        var step = AgentStep(
            id: id, title: "生成图像…",
            detail: prompt.flatMap { firstLineSummary($0) },
            state: state,
            failureNote: state == .failed ? "图像没有生成出来" : nil,
            // 行内被截断时才有可展开的内容,与 toolCallDetail 同口径。
            full: prompt.flatMap { ($0.count > 80 || $0.contains("\n")) ? $0 : nil },
            raw: prompt, output: output, imagePath: path)
        step.kind = .image
        step.isImageGeneration = true
        return step
    }

    /// 实时链的 item 类型 → 步骤类型
    static func stepKind(type: String, item: [String: Any]) -> AgentStep.Kind {
        switch type {
        case "commandExecution": return .command
        case "webSearch":        return .web
        case "fileChange":       return .edit
        case "imageView":        return .image
        case "mcpToolCall", "dynamicToolCall":
            return AgentStep.kind(forTool: (item["tool"] as? String) ?? "")
        default:                 return .tool
        }
    }

    /// 落盘图片的像素尺寸与文件大小,只读文件头不解码整张图。读不到 = 文件已不在。
    static func imageFileFacts(_ path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        var facts = "\(width) × \(height) 像素"
        if let bytes = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
            facts += "，" + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
        return facts
    }

    /// 一次检索发出的全部检索词:模型常一次发多条,行内只放得下主 query。
    /// 单条时返回 nil,由调用方退回主 query。
    static func webSearchQueries(_ item: [String: Any]) -> String? {
        let action = item["action"] as? [String: Any]
        let queries = ((action?["queries"] as? [String]) ?? []).filter { !$0.isEmpty }
        return queries.count > 1 ? queries.joined(separator: "\n") : nil
    }

    /// 检索来源表 → 详情窗「输出」。编号沿用结果自带的 `ref`,与正文角标 `[[N]]` 同序。
    static func webSourcesText(_ sources: [[String: Any]]) -> String? {
        let lines = sources.enumerated().compactMap { index, source -> String? in
            guard let url = source["url"] as? String, !url.isEmpty else { return nil }
            let title = (source["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url
            return "\((source["ref"] as? Int) ?? index + 1). \(title)\n   \(url)"
        }
        return lines.isEmpty ? nil : String(lines.joined(separator: "\n").prefix(20000))
    }

    /// 工具调用的行内呈现:摘要一行 + 悬停全文,与 `commandDetail` 同体裁。
    /// `source`(MCP 的 server 名)殿后拼成「，来自 X」,与检索行的「，检索来源：X」同体裁。
    static func toolCallDetail(_ arguments: Any?, source: String?)
        -> (detail: String?, full: String?) {
        guard let summary = toolArgsSummary(arguments) else { return (source, nil) }
        // 行内被截断时才有可展开的内容,悬停给参数全文。
        let full = (summary.count > 80 || summary.contains("\n")) ? prettyJSON(arguments) : nil
        let line = firstLineSummary(summary)
        guard let line else { return (source, full) }
        return (source.map { "\(line)，来自 \($0)" } ?? line, full)
    }

    /// 工具参数 → 一行摘要。先给最能说明「这次调用在做什么」的主参数值,其余按
    /// `k=v` 补齐 —— 光有 server 名的行说明不了任何事。
    static func toolArgsSummary(_ arguments: Any?) -> String? {
        if let text = arguments as? String { return text.isEmpty ? nil : text }
        guard let dict = arguments as? [String: Any], !dict.isEmpty else { return nil }
        let primary = ["query", "q", "prompt", "text", "path", "url", "name", "command", "input"]
            .first { (dict[$0] as? String)?.isEmpty == false }
        var parts: [String] = []
        if let primary, let value = dict[primary] as? String { parts.append(value) }
        // 键排序:实时链的 arguments 已被反序列化成无序字典,不定序会让同一次调用
        // 每次重建换一个词形。
        for key in dict.keys.sorted() where key != primary {
            parts.append("\(key)=\(scalarText(dict[key]))")
        }
        let summary = parts.joined(separator: "  ")
        return summary.isEmpty ? nil : summary
    }

    /// 参数值 → 一行文本。借 JSON 编码器出真值(true 不写成 1),嵌套对象压成紧凑 JSON。
    private static func scalarText(_ value: Any?) -> String {
        if let text = value as? String { return text }
        guard let value, JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value],
                                                     options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8), text.count > 2
        else { return "" }
        return String(text.dropFirst().dropLast())   // 剥掉包装用的方括号
    }

    /// 工具参数 → 详情窗「输入」正文。字典/数组按缩进排版(键排序保证同一次调用
    /// 每次重建都是同一份文本),字符串原样。
    static func prettyJSON(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = value as? String { return text.isEmpty ? nil : text }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                  withJSONObject: value,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return text
    }

    /// 工具结果内容块 → 详情窗「输出」正文。只取文本块原文,图片/资源块留一行占位
    /// —— base64 图片动辄上兆,铺进详情窗会把真正有用的文本挤没。
    static func toolContentText(_ blocks: [[String: Any]]) -> String? {
        let parts = blocks.map { block -> String in
            if let text = block["text"] as? String, !text.isEmpty { return text }
            let kind = (block["type"] as? String) ?? "content"
            return kind.lowercased().contains("image") ? "[图片]" : "[\(kind)]"
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(20000))
    }

    /// 把 webSearch item 的 sources 落进引用来源表,供正文角标 hover 反查站点标题。
    static func recordCitationSources(_ item: [String: Any]) {
        guard let raw = item["sources"] as? [[String: Any]], !raw.isEmpty else { return }
        let entries: [(url: String, title: String)] = raw.compactMap {
            guard let url = $0["url"] as? String, !url.isEmpty else { return nil }
            return (url, ($0["title"] as? String) ?? "")
        }
        CitationSourceStore.shared.record(sources: entries,
                                          provider: item["provider"] as? String)
    }

    /// 检索来源按服务商标识显示，内核搜索使用统一名称。
    static func webSearchDetail(_ query: String?, provider: String?) -> String? {
        let source = provider.map { "检索来源：\(webSearchProviderLabel($0))" }
        switch (query, source) {
        case let (q?, s?): return "\(q)，\(s)"
        case let (q?, nil): return q
        case let (nil, s?): return s
        default: return nil
        }
    }

    static func webSearchProviderLabel(_ provider: String) -> String {
        switch provider {
        case "web_search": return "模型自带搜索"
        case "google":     return "Google"
        case "brave":      return "Brave"
        case "doubao":     return "豆包"
        default:           return provider
        }
    }

    /// 单行摘要压缩空白并限制长度。
    static func substantiveLineSummary(_ script: String, limit: Int = 80) -> String? {
        guard let line = script.split(separator: "\n").lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { CommandSummarizer.isSubstantive($0) }) else { return nil }
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    static func firstLineSummary(_ raw: String, limit: Int = 80) -> String? {
        let line = raw.split(separator: "\n", omittingEmptySubsequences: true).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else { return nil }
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    /// 失败命令的输出尾行(最后一行非空文本),作为失败原因摘要。
    static func lastOutputLine(_ output: String?) -> String? {
        guard let output else { return nil }
        let line = output.split(separator: "\n", omittingEmptySubsequences: true).last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else { return nil }
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }

    /// fileChange 摘要:文件名(最多两个,多则「等 N 个文件」)+ 完成态附 ± 行数统计。
    private static func fileChangeSummary(_ changes: [[String: Any]],
                                          includeDiffStat: Bool) -> String? {
        guard !changes.isEmpty else { return nil }
        let names = changes.compactMap { ($0["path"] as? String).map { ($0 as NSString).lastPathComponent } }
        var summary = names.prefix(2).joined(separator: "、")
        if names.count > 2 { summary += " 等 \(names.count) 个文件" }
        if includeDiffStat {
            var added = 0, removed = 0
            for change in changes {
                let stat = diffStat(change["diff"] as? String)
                added += stat.added; removed += stat.removed
            }
            if added > 0 || removed > 0 { summary += " +\(added) −\(removed)" }
        }
        return summary.isEmpty ? nil : summary
    }

    /// 移除外层 Shell 包装后再提取命令名。
    private static func prettyCommandName(_ raw: String) -> String {
        String(CommandSummarizer.meaningfulName(unwrapShell(raw)).prefix(14))
    }

    /// 命令类步骤的行尾摘要 + 悬停全文;实时 item 与 rollout 重建必须共用这一处,
    /// 否则两条链词形会漂移。exec 的首行是 pragma,换成真实的 tools.* 调用。
    static func commandDetail(_ raw: String) -> (detail: String?, full: String?) {
        if CodeModeSummarizer.isExecSource(raw) {
            return (CodeModeSummarizer.callSummary(raw), CodeModeSummarizer.fullSummary(raw))
        }
        // 悬停给完整脚本(剥掉 zsh 壳);一行装得下的短命令没有可展开的内容。
        let body = unwrapShell(raw)
        let full = (body.contains("\n") || body.count > 60) ? String(body.prefix(2000)) : nil
        return (substantiveLineSummary(body) ?? firstLineSummary(raw), full)
    }

    /// 提取外层 Shell 包装中的脚本。
    static func unwrapShell(_ raw: String) -> String {
        var s = raw
        if let r = s.range(of: "-lc ") { s = String(s[r.upperBound...]) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
    }
}
