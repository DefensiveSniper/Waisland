import Foundation

/// 科研通(ablesci.com)工具:登录态、签到、文献求助全链路。
/// 实现在 `tools/ablesci/ablesci_mcp.py`(参数走 stdin JSON、结果走 stdout JSON),这里只做三件事:
/// 工具定义、起子进程、发布与采纳在 Ask 档时先弹岛上的确认卡。
/// 密码只在钥匙串里,由脚本经 /usr/bin/security 自取,Swift 不经手。
enum AbleSciTools {
    static let names: Set<String> = [
        "ablesci_status", "ablesci_signin", "ablesci_assist_publish", "ablesci_assist_status",
        "ablesci_assist_download", "ablesci_assist_verify", "ablesci_assist_accept",
    ]

    /// 发布与采纳:Ask 档要用户点确认。其余工具任何档位都不弹卡。
    private static let confirmed: Set<String> = ["ablesci_assist_publish", "ablesci_assist_accept"]

    /// 子进程限时,留出 MCP 默认 120 秒超时的余量(脚本自身请求超时 90 秒)。
    private static let scriptTimeout: TimeInterval = 100

    static var statePath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/ablesci/state.json").path
    }

    // MARK: - 工具定义

    private static func prop(_ type: String, _ desc: String) -> [String: Any] { ["type": type, "description": desc] }

    private static func schema(_ props: [String: Any], required: [String] = []) -> [String: Any] {
        var s: [String: Any] = ["type": "object", "additionalProperties": false, "properties": props]
        if !required.isEmpty { s["required"] = required }
        return s
    }

    private static let credNote = "返回 need_credentials 或 login_failed 时,把 login_command 原样转给用户,请用户自己在终端执行(不要向用户要密码,也不要替用户执行),用户说执行完了再重试。"

    private static let idProp = prop("string", "ablesci_assist_publish 返回的求助 id")

    static let definitions: [[String: Any]] = [
        ["name": "ablesci_status",
         "description": "查看科研通(ablesci.com)的登录状态、积分、连续签到天数和 30 天登录票据的到期日。会话失效时自动用钥匙串里的账号重新登录。" + credNote,
         "inputSchema": schema([:])],
        ["name": "ablesci_signin",
         "description": "科研通签到一次。今天已签过返回 status=already,也算成功,重复调用没有副作用。" + credNote,
         "inputSchema": schema([:])],
        ["name": "ablesci_assist_publish",
         "description": """
            在科研通发布一条文献求助,悬赏固定 10 积分,发出后公开可见。
            调用前先检索确认文献:用户只给 DOI 时查 Crossref 或出版商页面拿到正式标题;只给标题时用 web_search 找到 DOI 和页面链接。检索结果唯一且吻合才调用;同名多篇或查不到时把候选列给用户选,不要猜。title 必须是正式标题,下载后的校验以它为唯一硬门槛。
            发布成功后用 jobs_add 建一条每 10 分钟的定时任务,prompt 写明求助 id、正式标题、DOI 和后续步骤:每轮调一次 ablesci_assist_status;waiting 或 unknown 就直接结束(unknown 连续 3 轮就 jobs_remove 并用 tell_user 把详情页链接给用户);confirm 时依次 ablesci_assist_download → ablesci_assist_verify → 通过才 ablesci_assist_accept;closed、rejected、校验不过、采纳完成或用户取消,都先 jobs_remove 再用 tell_user 告诉用户。
            返回 user_declined 表示用户在确认卡上取消或没及时确认,不要重试。
            """ + credNote,
         "inputSchema": schema([
            "title": prop("string", "检索确认后的正式标题,用原文语言;校验以它为准"),
            "doi": prop("string", "如 10.1109/CVPR.2016.90;检索到就传,校验时作佐证"),
            "url": prop("string", "文献页面链接"),
            "note": prop("string", "给应助者的说明,如要正式版、要补充材料"),
         ], required: ["title"])],
        ["name": "ablesci_assist_status",
         "description": "查一次科研通求助的状态,立即返回:waiting 求助中;confirm 有人上传了文件、待确认;closed 已完结或已关闭;rejected 已驳回;unknown 没认出状态,按 waiting 处理。同时返回 file_id 和 download_id。不要在一个回合里反复轮询,等待交给定时任务。" + credNote,
         "inputSchema": schema(["id": idProp], required: ["id"])],
        ["name": "ablesci_assist_download",
         "description": "下载科研通求助里应助者上传的文件。只传求助 id,下载页 id 由工具从详情页解析。默认存到 ~/Downloads/;用户指定了位置才传 out_dir。同名文件追加序号,不覆盖。" + credNote,
         "inputSchema": schema([
            "id": idProp,
            "out_dir": prop("string", "保存目录,支持 ~;用户没指定就不传"),
         ], required: ["id"])],
        ["name": "ablesci_assist_verify",
         "description": "校验 ablesci_assist_download 下载的文件(别的路径一律拒绝)。大小与 expected_size 一致、PDF 魔数、能解析、有正文是硬门槛;内容上只有标题是硬门槛,传发布时的正式标题;DOI、作者、关键词只作佐证。ok=false 时绝不驳回(站点对违规驳回扣 2–5 倍积分),先 jobs_remove,再把 checks 明细和文件路径交给用户。通过时返回的 sha256 是采纳的凭据。",
         "inputSchema": schema([
            "id": prop("string", "求助 id,校验结果记在它名下"),
            "path": prop("string", "ablesci_assist_download 返回的 path"),
            "expected_size": prop("integer", "ablesci_assist_download 返回的 expected_size;不传用下载时的记录"),
            "title": prop("string", "发布时的正式标题;给了就是硬门槛"),
            "doi": prop("string", "发布时的 DOI;只作佐证,没命中不判失败"),
            "keywords": ["type": "array", "items": ["type": "string"], "description": "可选关键词,只作参考"],
            "threshold": prop("number", "标题相似度门槛,默认 0.6"),
         ], required: ["id", "path"])],
        ["name": "ablesci_assist_accept",
         "description": "采纳科研通应助文件,不可撤回,积分转给应助者。sha256 必须是 ablesci_assist_verify 通过时返回的值,否则直接拒绝。没有驳回工具:校验不过只把明细交给用户。返回 user_declined 时先 jobs_remove,告诉用户文件位置,等用户说要采纳再调用。" + credNote,
         "inputSchema": schema([
            "id": prop("string", "求助 id"),
            "file_id": prop("string", "ablesci_assist_status 返回的 file_id"),
            "sha256": prop("string", "ablesci_assist_verify 通过时返回的 sha256"),
            "note": prop("string", "给应助者的话,默认「感谢应助，文件校验无误」"),
         ], required: ["id", "file_id", "sha256"])],
    ]

    // MARK: - 调用

    /// 不是科研通工具返回 nil。`caller` 为 nil(老地址 /mcp、后台自动化轮)时按主会话档位算。
    @MainActor
    static func call(_ name: String, _ args: [String: Any], caller: ChatSession?,
                     island: IslandViewModel?) async -> EventKitService.Outcome? {
        guard names.contains(name) else { return nil }
        let sub = String(name.dropFirst("ablesci_".count))
        if confirmed.contains(name) {
            let chat = caller ?? island?.mainChat
            if chat?.permissionMode == .ask {
                // 先做不落地的检查(发布=站点预检,采纳=核对校验记录),过了才弹卡,免得确认了也白搭。
                var dry = args
                dry["_dry_run"] = true
                let pre = await run(sub, dry)
                if pre["error"] != nil { return outcome(pre) }
                guard let island, let chat else { return outcome(declined) }
                let ok = await island.askLocalConfirm(
                    in: chat, header: name == "ablesci_assist_publish" ? "科研通：发布求助" : "科研通：采纳文件",
                    question: confirmQuestion(name, args, pre),
                    confirm: name == "ablesci_assist_publish" ? "发布" : "采纳",
                    cancel: "取消")
                if !ok { return outcome(declined) }
            }
        }
        return outcome(await run(sub, args))
    }

    private static let declined: [String: Any] = [
        "ok": false, "error": "user_declined", "msg": "用户在确认卡上取消了，或 90 秒内没有确认",
    ]

    static func confirmQuestion(_ name: String, _ args: [String: Any], _ pre: [String: Any]) -> String {
        func s(_ v: Any?) -> String { (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        if name == "ablesci_assist_publish" {
            var lines = ["发布这条文献求助？悬赏 10 积分，发出后所有人可见。", "标题：\(s(args["title"]))"]
            if !s(args["doi"]).isEmpty { lines.append("DOI：\(s(args["doi"]))") }
            if !s(pre["precheck"]).isEmpty { lines.append("站点预检：\(s(pre["precheck"]))") }
            return lines.joined(separator: "\n")
        }
        var lines = ["采纳这个应助文件？采纳后不可撤回，积分转给应助者。"]
        if !s(pre["title"]).isEmpty { lines.append("文献：\(s(pre["title"]))") }
        if !s(pre["file_name"]).isEmpty { lines.append("文件：\(s(pre["file_name"]))") }
        if !s(pre["confidence"]).isEmpty { lines.append("校验置信度：\(s(pre["confidence"]))") }
        return lines.joined(separator: "\n")
    }

    /// 脚本 JSON 原样交给模型;带 error 字段即 isError(校验没过是正常结果,不算)。
    static func outcome(_ json: [String: Any]) -> EventKitService.Outcome {
        let data = (try? JSONSerialization.data(withJSONObject: json,
                                                options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return EventKitService.Outcome(ok: json["error"] == nil,
                                       message: String(decoding: data, as: UTF8.self))
    }

    // MARK: - 子进程

    /// `python3 ablesci_mcp.py <sub>`,stdin 喂参数。超时、起不来、输出不是 JSON 一律折成带 error 的结果。
    static func run(_ sub: String, _ args: [String: Any]) async -> [String: Any] {
        guard let script = AppPaths.toolScript("ablesci/ablesci_mcp.py") else {
            return ["ok": false, "error": "missing_script", "msg": "找不到 tools/ablesci/ablesci_mcp.py"]
        }
        let input = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
        var env = AppPaths.toolEnvironment()
        env["ABLESCI_STATE"] = statePath
        let timeout = scriptTimeout
        return await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, sub]
            p.environment = env
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                return ["ok": false, "error": "spawn_failed", "msg": error.localizedDescription]
            }
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            if p.terminationReason == .uncaughtSignal {
                return ["ok": false, "error": "timeout", "msg": "科研通脚本超过 \(Int(timeout)) 秒未返回，已中止"]
            }
            if let obj = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any] { return obj }
            let text = String(decoding: out.prefix(300), as: UTF8.self)
            return ["ok": false, "error": "bad_output", "msg": "脚本输出不是 JSON：\(text)"]
        }.value
    }
}
