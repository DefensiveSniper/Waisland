import Foundation

/// wai 会话(`~/.wai/sessions/YYYY/MM/DD/rollout-*.jsonl`)的扫描与解析。
///
/// 两个使用层次:
/// - 列表(设置 ▸ 会话):`list()` 只读每个文件的头部字节,提取 meta(线程 id/
///   开始时间/来源)、模型名和首条用户消息作预览，并用 rollout 最后修改时间排序；
///   用户通过 `/rename` 设置的正式名称统一从 wai thread store 读取 —— 避免 JSONL
///   与会话元数据出现两套标题。
/// - 详情/导入:`transcript(of:)` 全量逐行解析 event_msg 层的干净消息
///   (`user_message`/`agent_message`,不含 environment_context 等注入内容),
///   并提取 send_image / view_image 的图片路径按时间序内联。

/// 一条会话的列表摘要。`id` 即 wai 线程 id,`thread/resume` 直接使用。
struct SessionSummary: Identifiable, Equatable {
    let id: String
    let fileURL: URL
    let startedAt: Date
    /// 会话 rollout 最后一次写入的时间，也就是最近一次对话活动时间。
    let lastActivityAt: Date
    /// 会话来源:wai-island(岛聊天)/ wai_exec(自动化管线)等。
    let originator: String
    /// 首个 turn_context 里记录的模型名;头部未出现时为空串。
    let model: String
    /// thread store 中的正式名称；未命名时使用首条用户消息预览。
    let title: String
    let fileSize: Int
    /// 列表行副标题(时间 · 模型 · 大小)。在后台扫描时预格式化 ——
    /// 滚动渲染行时零 Formatter 开销(这是列表掉帧的来源之一)。
    let subtitle: String
    /// 是否已深读头部(拿到模型与标题预览)。浅扫结果为 false,由 `SessionStore.enrich` 补。
    let enriched: Bool
    /// 主会话派出的子智能体线程(session_meta.source 带 subagent)。不是用户开的对话。
    var isSubagent = false
    /// session_meta 记录的工作目录;缺省为空串。
    var cwd = ""

    var isFromIsland: Bool { originator == "wai-island" }
    /// 定时任务一次运行的会话(各自开、跑完即收)
    var isJobRun: Bool { originator == "wai-island-job" }
}

/// 详情视图里的一条消息(也是导入岛时的数据源)。
struct SessionMessage: Identifiable {
    let id = UUID()
    let role: ChatMessage.Role
    var text: String
    var imagePaths: [String] = []
    /// 非图片附件路径,重建成文件 chip(与实时气泡一致)。
    var filePaths: [String] = []
    /// 该助手消息对应的最近用户原文；nil 表示没有可反馈的用户轮次。
    var feedbackIntent: String? = nil
    /// 该轮的处理过程,由 rollout response_item 还原 —— resume 后折叠入口不缺席。
    var steps: [AgentStep] = []
    /// 封板正文段(每条 agent_message 一段)与其 circle 步骤水位;语义同 ChatMessage 的同名字段。
    var sealedSegments: [String] = []
    var segmentStepMarks: [Int] = []
    /// 这一轮答过的询问卡回执(由 request_user_input 的调用与输出还原;审批不进 rollout)
    var receipts: [CardReceipt] = []
    /// 所属内核线程与轮次(session_meta / task_started),供反馈精确归属。
    var threadID: String? = nil
    var turnID: String? = nil
    /// 用户消息:发出的时刻;回复:这一轮开始的时刻。记录里取不到时为 nil(不出时间)
    var createdAt: Date? = nil
    /// 回复:这一轮结束(完成或中止)的时刻
    var finishedAt: Date? = nil
    /// 对应 `session_meta.memory_mode` 中途切换时的分界线。
    var memoryBoundary: MemoryBoundaryEvent? = nil
    /// 发送于无痕/关闭记忆态下的用户消息。
    var isPrivateMessage: Bool = false
}

enum SessionStore {

    static var sessionsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wai/sessions")
    }

    /// 后台 turn 的落档目录:app_server_turn.py 在 turn 结束后把 rollout 从
    /// ~/.wai/sessions 搬到各产出模块自己的 sessions/,与 evolve 的语料扫描物理隔离。
    /// 「后台会话」列表要跟着这里扫,否则搬走的会话在设置里消失。
    static var backgroundSessionRoots: [URL] {
        [AppPaths.skysightRoot.appendingPathComponent("sessions"),
         EvolveStore.root.appendingPathComponent("sessions")]
    }

    // MARK: - 列表扫描

    /// 扫描全部会话文件,按最后一次对话活动时间倒序。同步阻塞 —— 调用方放后台线程。
    static func list() -> [SessionSummary] {
        list(roots: [sessionsRoot] + backgroundSessionRoots,
             threadTitles: ThreadTitleStore.titles())
    }

    /// **只读首行 meta** 的浅扫描:够排序(时间)与分组(originator)、不含模型与标题预览。
    ///
    /// 设置 ▸ 会话用它开局。本机实测 936 份 rollout:枚举+stat 0.005s、浅扫 0.12s,
    /// 而深扫(要一路读到首条 user_message)是 1.3s —— 而列表一页只显示 9 条,
    /// 那 1.3s 里绝大部分是为看不见的行付的。模型/标题由 `enrich` 按页补。
    static func listMeta(threadTitles: [String: String] = ThreadTitleStore.titles())
    -> [SessionSummary] {
        listMeta(roots: [sessionsRoot] + backgroundSessionRoots, threadTitles: threadTitles)
    }

    /// 参数化入口(供测试)。
    static func listMeta(roots: [URL], threadTitles: [String: String]) -> [SessionSummary] {
        scan(roots: roots, threadTitles: threadTitles, deep: false)
    }

    /// 单个 rollout 文件的摘要(浅扫只读首行 meta);按文件缓存的调用方用它逐个解析。
    static func summary(of url: URL, threadTitles: [String: String], deep: Bool = false)
    -> SessionSummary? {
        parseSummary(url, threadTitles: threadTitles, deep: deep)
    }

    /// 补齐一条会话的模型与标题预览(深读头部)。已补过的原样返回。
    static func enrich(_ summary: SessionSummary,
                       threadTitles: [String: String] = ThreadTitleStore.titles())
    -> SessionSummary {
        guard !summary.enriched else { return summary }
        return parseSummary(summary.fileURL, threadTitles: threadTitles, deep: true) ?? summary
    }

    /// 扫描指定目录并合并 canonical thread title；参数化入口供测试复现 rename 链路。
    static func list(roots: [URL], threadTitles: [String: String]) -> [SessionSummary] {
        scan(roots: roots, threadTitles: threadTitles, deep: true)
    }

    private static func scan(roots: [URL], threadTitles: [String: String],
                             deep: Bool) -> [SessionSummary] {
        let fm = FileManager.default
        var result: [SessionSummary] = []
        for root in roots {
            guard let enumerator = fm.enumerator(at: root,
                                                 includingPropertiesForKeys: [.fileSizeKey,
                                                                               .contentModificationDateKey],
                                                 options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                if let summary = parseSummary(url, threadTitles: threadTitles, deep: deep) {
                    result.append(summary)
                }
            }
        }
        return result.sorted {
            if $0.lastActivityAt != $1.lastActivityAt {
                return $0.lastActivityAt > $1.lastActivityAt
            }
            return $0.id > $1.id
        }
    }

    /// 只读文件头部提取摘要:meta 在首行,turn_context(模型)与首条 user_message
    /// 紧随其后 —— 拿齐三样即可提前停。
    ///
    /// **按 16 KB 分块读、逐行解析**,而不是一次性取 256 KB 再 `String(data:)`+`split`:
    /// 本机 939 个 rollout 合计头部 85 MB,实测纯 IO 只要 0.05s,开销几乎全在把这 85 MB
    /// 整体转成 String 与 Substring 上。绝大多数会话前几行就凑齐三样,分块后典型只需
    /// 解码 3 行。上限仍是 256 KB(超出说明首条用户消息异常大,放弃标题而非无限读)。
    private static func parseSummary(_ url: URL,
                                     threadTitles: [String: String],
                                     deep: Bool) -> SessionSummary? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        var id = "", originator = "", model = "", title = "", cwd = ""
        var isSubagent = false
        var startedAt: Date?
        var buffer = Data()
        var bytesRead = 0
        var satisfied = false

        while !satisfied, bytesRead < headCap {
            // 首块取大:session_meta 单行实测中位 24.7 KB(嵌了配置),779/880 份超过
            // 16 KB,小块会让每份都多一次 read。
            let want = bytesRead == 0 ? firstChunk : headChunk
            let chunk = (try? fh.read(upToCount: want)) ?? nil
            let atEOF = (chunk?.isEmpty ?? true)
            if let chunk, !chunk.isEmpty {
                bytesRead += chunk.count
                buffer.append(chunk)
            }
            // EOF 时把残留缓冲当作最后一行处理(末行可能没有换行符)。
            while let line = nextLine(&buffer, flush: atEOF) {
                guard let obj = (try? JSONSerialization.jsonObject(with: line))
                        as? [String: Any] else { continue }
                let type = obj["type"] as? String
                let payload = obj["payload"] as? [String: Any] ?? [:]
                switch type {
                case "session_meta":
                    // 只认首条 meta:分叉会话的 rollout 会把父会话的 session_meta 也抄进来,
                    // 深读若让它覆盖,这条就顶着父会话的 id 回去(同页撞 id、补不回原行)。
                    guard id.isEmpty else { break }
                    id = payload["id"] as? String ?? ""
                    originator = payload["originator"] as? String ?? ""
                    cwd = payload["cwd"] as? String ?? ""
                    isSubagent = (payload["source"] as? [String: Any])?["subagent"] != nil
                    if let ts = payload["timestamp"] as? String { startedAt = Self.parseDate(ts) }
                case "turn_context":
                    if model.isEmpty { model = payload["model"] as? String ?? "" }
                case "event_msg":
                    if title.isEmpty,
                       payload["type"] as? String == "user_message",
                       let msg = payload["message"] as? String {
                        title = condense(msg)
                    }
                default: break
                }
                // 浅扫只要 meta(首行);深扫再等模型与首条用户消息。
                if !deep ? !id.isEmpty : (!id.isEmpty && !model.isEmpty && !title.isEmpty) {
                    satisfied = true
                    break
                }
            }
            if atEOF { break }
        }

        guard !id.isEmpty else { return nil }   // 没有 meta 的文件不是有效会话
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let modifiedAt = values?.contentModificationDate
        let startDate = startedAt ?? modifiedAt ?? .distantPast
        // wai 的 rollout 是追加写入的:文件最后修改时间随每次对话更新,
        // 因而比 session_meta 的创建时间更准确地代表最近一次会话活动。
        let lastActivityAt = max(startDate, modifiedAt ?? startDate)

        // 浅扫不拼副标题:两次 Formatter.string 乘以全量文件,全是为看不见的行付账;
        // enrich 时本就会重算一遍。
        var subtitle = ""
        if deep {
            let time = Self.subtitleTimeFormatter.string(from: lastActivityAt)
            let bytes = Self.byteFormatter.string(fromByteCount: Int64(size))
            subtitle = model.isEmpty ? "\(time)，\(bytes)" : "\(time) 用 \(model)，\(bytes)"
        }

        let canonicalTitle = threadTitles[id]
            .map(condense)
            .flatMap { $0.isEmpty ? nil : $0 }
        return SessionSummary(id: id,
                              fileURL: url,
                              startedAt: startDate,
                              lastActivityAt: lastActivityAt,
                              originator: originator,
                              model: model,
                              title: canonicalTitle ?? (title.isEmpty ? "(无消息)" : title),
                              fileSize: size,
                              subtitle: subtitle,
                              enriched: deep,
                              isSubagent: isSubagent,
                              cwd: cwd)
    }

    private static let subtitleTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    // MARK: - 详情解析

    /// 全量解析一个会话为消息序列。同步阻塞(大文件可达十几 MB)—— 放后台线程。
    /// `imageRoot`:用户原图已不在时,从 rollout 补回的图写到哪(见 `PastedImageStore`)。
    static func transcript(of url: URL,
                           imageRoot: URL = PastedImageStore.root,
                           sourceRollout: URL? = nil) -> [SessionMessage] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var messages: [SessionMessage] = []
        var lastUserIntent: String?
        // 用户消息内嵌的图(原路径 → data URL)。response_item 先于 user_message 事件落盘,
        // 原图已被删时据此补回,气泡才不会空着。
        var embeddedImages: [String: String] = [:]
        let timestampParser = ISO8601DateFormatter()
        timestampParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // 还原岛侧 markSkillMentions 用的可用技能 slug 集(同一来源,保证逆变换一致)。
        let usableSlugs = Set(SkillStore.usable().map(\.slug).filter { $0.count >= 3 })

        // —— 处理过程重建:一轮内的工具调用按事件顺序累积,output 按 call_id 回填终态,
        // 随该轮助手消息归档(与实时 ChatMessage.steps 同一份数据形态)。
        var turnSteps: [AgentStep] = []
        var stepIndexByCall: [String: (index: Int, kind: RolloutStepKind)] = [:]
        var assistantInTurn = false
        var syntheticSeq = 0
        // 长时进程:启动它的那次调用只拿到「进程已启动」,真实输出靠后续轮询分块收。
        // 按 session id 把各块并回启动行,否则详情窗永远是空的。
        var stepIndexBySession: [Int: Int] = [:]
        var sessionByPollCall: [String: Int] = [:]
        // 后台命令:启动时就转到后台的那一行带上进程编号;之后轮询到退出,或内核交过结束报告,
        // 收尾时按它回填;两样都没有的,是没等到结束的(会话关了、内核重启了)。跨回合记。
        var exitedSessions: Set<Int> = []
        var execReportsByCall: [String: ExecReport] = [:]
        var threadID: String?
        var turnID: String?
        var computerSteps: [String: [AgentStep]]?
        // 生成图像一次落两条:event_msg 的 image_generation_end(带落盘路径)与
        // response_item 的 image_generation_call(不带)。按 call_id 合成一行。
        var imageStepByCall: [String: Int] = [:]

        // 询问卡:调用参数先按 call_id 记下,等输出(用户的回答)到了再拼成回执。
        var questionArgsByCall: [String: [String: Any]] = [:]
        // 凭证工具的调用:输出回填后把密码与 Key 打码
        var credentialToolByCall: [String: String] = [:]
        // 耗时:调用那行的时间戳是开始,输出那行是结束;MCP 结束事件里有内核量的准数,有就用它。
        // code mode 的 exec 先回「还在跑」,之后靠 wait 收尾,所以 exec 那一行的结束时刻跟着 wait 的输出往后推。
        var exactDurationCalls: Set<String> = []
        var execStepByCell: [String: Int] = [:]
        var waitCellByCall: [String: String] = [:]
        func stampEnd(_ index: Int, at end: Date?) {
            guard turnSteps.indices.contains(index), let start = turnSteps[index].startedAt,
                  let end, end >= start else { return }
            turnSteps[index].duration = end.timeIntervalSince(start)
        }
        var turnReceipts: [CardReceipt] = []

        // 轮次开始时间由首条用户消息复用，同轮后续插话取各自时间。
        var pendingTurnStart: Date?
        var turnStart: Date?
        var turnEnd: Date?

        // 通知轮只展示工具步骤和明确交给用户的内容。
        // 后台命令报告注入这一轮后,余下部分按普通轮显示。
        var hiddenBody = false
        var noticeImages: [String] = []
        // 普通轮里 tell_user 的话:接在这一轮回复末尾(与实时一致)
        var toldAtEnd: [String] = []

        func syncSteps() {
            guard assistantInTurn, let i = messages.indices.last,
                  messages[i].role == .assistant else { return }
            messages[i].steps = turnSteps
            messages[i].receipts = turnReceipts
        }
        // 一段封板正文接进本轮回复,还没有回复就新建一条
        func appendSegment(_ msg: String, at stamp: Date?) {
            if let last = messages.last, last.role == .assistant, assistantInTurn {
                var merged = last
                merged.text += merged.text.isEmpty ? msg : "\n\n" + msg
                merged.sealedSegments.append(msg)
                merged.segmentStepMarks.append(turnSteps.count)
                messages[messages.count - 1] = merged
            } else {
                messages.append(SessionMessage(role: .assistant, text: msg,
                                               feedbackIntent: lastUserIntent,
                                               sealedSegments: [msg],
                                               segmentStepMarks: [turnSteps.count],
                                               threadID: threadID, turnID: turnID,
                                               createdAt: turnStart ?? stamp, finishedAt: turnEnd))
            }
            assistantInTurn = true
            syncSteps()
        }
        // 一个字没出 turn 就收场(中止):过程即全部内容,补一条纯步骤消息(与实时一致)。
        func finishTurn() {
            for text in toldAtEnd { appendSegment(text, at: turnEnd) }
            toldAtEnd = []
            let silent = hiddenBody && !assistantInTurn && turnReceipts.isEmpty
            hiddenBody = false
            if !turnSteps.isEmpty || !turnReceipts.isEmpty, !assistantInTurn {
                var message = SessionMessage(role: .assistant, text: "",
                                             feedbackIntent: silent ? nil : lastUserIntent, steps: turnSteps,
                                             threadID: threadID, turnID: turnID,
                                             createdAt: turnStart, finishedAt: turnEnd)
                message.receipts = turnReceipts
                messages.append(message)
                assistantInTurn = true
            }
            if !silent {
                for path in noticeImages { attachImage(path) }
            }
            noticeImages.removeAll()
            turnSteps = []
            turnReceipts = []
            questionArgsByCall = [:]
            stepIndexByCall = [:]
            stepIndexBySession = [:]
            sessionByPollCall = [:]
            imageStepByCall = [:]
            exactDurationCalls = []
            execStepByCell = [:]
            waitCellByCall = [:]
            assistantInTurn = false
        }
        // 对齐实时 .image 事件:并入本轮 assistant 气泡的 imagePaths,尚无气泡才新建仅图片气泡。
        func attachImage(_ path: String) {
            // 截图不能单独揭示静默通知，轮次可见后再并入同一条回复。
            if hiddenBody { noticeImages.append(path); return }
            if assistantInTurn, let last = messages.last, last.role == .assistant {
                guard !last.imagePaths.contains(path) else { return }
                messages[messages.count - 1].imagePaths.append(path)
            } else {
                messages.append(SessionMessage(role: .assistant, text: "",
                                               imagePaths: [path],
                                               feedbackIntent: lastUserIntent,
                                               threadID: threadID, turnID: turnID,
                                               createdAt: turnStart, finishedAt: turnEnd))
                assistantInTurn = true
            }
        }
        // 同一次生成两条记录先到者建行,后到者覆盖(路径只在 end 上,两种顺序都要接住)。
        func upsertImageStep(_ step: AgentStep) {
            if let index = imageStepByCall[step.id] {
                var merged = step
                merged.raw = step.raw ?? turnSteps[index].raw
                merged.detail = step.detail ?? turnSteps[index].detail
                merged.full = step.full ?? turnSteps[index].full
                merged.output = step.output ?? turnSteps[index].output
                merged.imagePath = step.imagePath ?? turnSteps[index].imagePath
                turnSteps[index] = merged
            } else {
                imageStepByCall[step.id] = turnSteps.count
                turnSteps.append(step)
            }
            syncSteps()
        }

        var memoryDisabled = false
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let obj = parseJSON(line) else { continue }
            let type = obj["type"] as? String
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let stamp = (obj["timestamp"] as? String).flatMap { timestampParser.date(from: $0) }

            switch type {
            case "session_meta":
                threadID = threadID ?? (payload["id"] as? String)
                if let mode = payload["memory_mode"] as? String {
                    let nextDisabled = (mode == "disabled")
                    if !messages.isEmpty, nextDisabled != memoryDisabled {
                        finishTurn()
                        messages.append(SessionMessage(role: .assistant, text: "",
                                                       createdAt: stamp,
                                                       memoryBoundary: nextDisabled ? .disabled : .enabled))
                    }
                    memoryDisabled = nextDisabled
                }
            case "event_msg":
                switch payload["type"] as? String {
                case "task_started":
                    // 时间戳可能缺失，切换轮次 ID 前先将纯步骤回复归入原轮次。
                    finishTurn()
                    turnStart = stamp
                    turnEnd = nil
                    turnID = payload["turn_id"] as? String
                    computerSteps = nil
                    pendingTurnStart = stamp
                case "task_complete", "turn_aborted":
                    turnEnd = stamp
                    if assistantInTurn, let i = messages.indices.last, messages[i].role == .assistant {
                        messages[i].finishedAt = stamp
                    }
                case "thread_rolled_back":
                    // 报错卡上点了重试:内核把失败的那一轮从上下文撤掉,会话里也拿掉那几轮(用户消息连同回复)
                    finishTurn()
                    let count = (payload["num_turns"] as? NSNumber)?.intValue ?? 0
                    for _ in 0..<max(0, count) {
                        guard let i = messages.lastIndex(where: { $0.role == .user }) else { break }
                        messages.removeSubrange(i...)
                    }
                case "user_message":
                    guard let msg = payload["message"] as? String else { break }
                    finishTurn()   // 上一轮收档(要用旧 intent,须在覆盖之前)
                    turnStart = pendingTurnStart ?? stamp
                    pendingTurnStart = nil
                    turnEnd = nil
                    // 内核记录的是岛发给模型的整串(干净文字 + 末尾附件路径行 + 技能
                    // $slug 标记)。这里反向还原成与实时气泡一致的「干净文字 + 缩略图
                    // /文件 chip」,否则 /resume 后路径与 $slug 会泄成正文、图片不内联。
                    let split = splitUserMessage(msg, usableSlugs: usableSlugs)
                    lastUserIntent = split.text
                    // local_images 是内核侧单列的本地图片(岛发送时图片其实拼进了正文,
                    // 故常为空);两处都收并去重,兼容其它来源。
                    let localImages = (payload["local_images"] as? [String]) ?? []
                    let sentAt = stamp ?? Date()
                    let images = (localImages + split.images.filter { !localImages.contains($0) })
                        .map { path in
                            guard !FileManager.default.fileExists(atPath: path),
                                  let data = embeddedImages[path] else { return path }
                            return PastedImageStore.restore(dataURL: data, originalPath: path,
                                                            date: sentAt, root: imageRoot) ?? path
                        }
                    embeddedImages = [:]
                    hiddenBody = isIslandNotice(msg)   // 岛发起的轮:正文一律不上屏
                    // 用户消息也带轮次:失败或空回的轮次没有助手消息,知识库卡片的锚点只能落在这条上,
                    // 否则重建后找不到锚点,卡片会被放到会话末尾。
                    messages.append(SessionMessage(role: .user, text: split.text,
                                                   imagePaths: images, filePaths: split.files,
                                                   threadID: threadID, turnID: turnID,
                                                   createdAt: stamp, isPrivateMessage: memoryDisabled))
                case "agent_message":
                    // 同一 turn 内 agent 在每次工具调用之间都会输出一段文字,内核把每段都写成独立 agent_message 事件;
                    // 实时流式时它们组装进同一个气泡、用空行保留段落边界,重建用同一规则。
                    // 每条即一段封板正文,段边界处钉下步骤水位 —— 分批车道靠这两个平行数组重建。
                    // 通知轮的正文不上屏。
                    if !hiddenBody, let msg = payload["message"] as? String, !msg.isEmpty {
                        appendSegment(msg, at: stamp)
                    }
                case "image_generation_end":
                    guard let callID = payload["call_id"] as? String else { break }
                    let step = AppServerBridge.imageGenerationStep(
                        id: callID, status: payload["status"] as? String,
                        revisedPrompt: payload["revised_prompt"] as? String,
                        savedPath: payload["saved_path"] as? String, completed: true)
                    if let path = step.imagePath { attachImage(path) }
                    upsertImageStep(step)
                case "mcp_tool_call_end":
                    // 内核量的调用耗时({secs, nanos}),比两行时间戳之差准
                    guard let callID = payload["call_id"] as? String,
                          let index = stepIndexByCall[callID]?.index,
                          let took = payload["duration"] as? [String: Any],
                          let secs = (took["secs"] as? NSNumber)?.doubleValue else { break }
                    turnSteps[index].duration = secs + ((took["nanos"] as? NSNumber)?.doubleValue ?? 0) / 1e9
                    exactDurationCalls.insert(callID)
                    syncSteps()
                default: break
                }
            case "response_item":
                switch payload["type"] as? String {
                case "message" where payload["role"] as? String == "user":
                    embeddedImages.merge(userEmbeddedImages(payload)) { _, new in new }
                    // 内核交给模型的后台命令结束报告:在交到的位置留起因行,收尾时回填那条命令
                    let texts = ((payload["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
                    if let report = texts.lazy.compactMap({ ExecReport(text: $0) }).first {
                        hiddenBody = false   // 后台命令报告注入了通知轮:模型接着干的是用户的活
                        execReportsByCall[report.callID] = report
                        let segment = assistantInTurn ? (messages.last?.sealedSegments.count ?? 0) : 0
                        turnReceipts.append(CardReceipt(id: UUID(), body: .execReport(report), at: stamp,
                                                        segment: segment))
                        syncSteps()
                    }
                case "function_call", "custom_tool_call":
                    guard let name = payload["name"] as? String else { break }
                    let args = (payload["arguments"] as? String)
                        .flatMap { parseJSON(Substring($0)) } ?? [:]
                    // tell_user 显示成正文,不出步骤行:通知轮里按出现的位置,普通轮接在回复末尾
                    if name == "tell_user", payload["namespace"] == nil {
                        let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !text.isEmpty {
                            if hiddenBody { appendSegment(text, at: stamp) } else { toldAtEnd.append(text) }
                        }
                        break
                    }
                    // send_image / view_image 的参数里带图片路径。
                    if name == "send_image" || name == "view_image",
                       let path = args["path"] as? String, !path.isEmpty {
                        attachImage(path)
                    }
                    syntheticSeq += 1
                    let id = (payload["call_id"] as? String) ?? "step-\(syntheticSeq)"
                    // 轮询本身不成行,但它捎回的输出属于启动那个进程的行 —— 先记住归属。
                    if name == "write_stdin", let sid = args["session_id"] as? Int {
                        sessionByPollCall[id] = sid
                    }
                    if name == "request_user_input" { questionArgsByCall[id] = args }
                    if CredentialTools.names.contains(name) { credentialToolByCall[id] = name }
                    // code mode 的 wait:收尾时把耗时记到发起那个 cell 的 exec 行上
                    if name == "wait", let cell = args["cell_id"].map({ "\($0)" }) { waitCellByCall[id] = cell }
                    let shownArgs = CredentialTools.displayArguments(tool: name, args) as? [String: Any] ?? args
                    guard var made = rolloutStep(id: id, name: name, args: shownArgs,
                                                 rawInput: payload["input"] as? String,
                                                 namespace: payload["namespace"] as? String)
                    else { break }
                    if computerSteps == nil, name == "exec" || name == "computer" {
                        computerSteps = ComputerStepHistory.read(thread: threadID, turn: turnID, rollout: sourceRollout ?? url)
                    }
                    let actions = computerSteps?.removeValue(forKey: id) ?? []
                    if name == "computer", !actions.isEmpty {
                        // 直调和批量动作已有完整终态，父调用输出不能覆盖单步结果。
                        turnSteps.append(contentsOf: actions)
                    } else {
                        made.step.startedAt = stamp
                        stepIndexByCall[id] = (turnSteps.count, made.kind)
                        turnSteps.append(made.step)
                        turnSteps.append(contentsOf: execChildSteps(parent: made.step, actions: actions))
                    }
                    for action in actions where action.inlineComputerImage {
                        if let path = action.imagePath { attachImage(path) }
                    }
                    syncSteps()
                case "function_call_output", "custom_tool_call_output":
                    guard let callID = payload["call_id"] as? String,
                          let output = rolloutOutputText(payload["output"]) else { break }
                    recordSearchSources(output)
                    // 询问卡的回答:按当时已写完的段数钉位,成一张回执(与实时链同一个构造函数)。
                    if let args = questionArgsByCall.removeValue(forKey: callID) {
                        let segment = assistantInTurn ? (messages.last?.sealedSegments.count ?? 0) : 0
                        let at = stamp
                        if let receipt = CardReceipt.question(arguments: args, output: output,
                                                              segment: segment, at: at) {
                            turnReceipts.append(receipt)
                            syncSteps()
                        }
                        break
                    }
                    // 轮询回来的块:并进启动该进程的那一行,自身不成行。
                    if let sid = sessionByPollCall[callID] {
                        if Self.reportsExit(output) { exitedSessions.insert(sid) }
                        if let owner = stepIndexBySession[sid] {
                            appendExecChunk(output, to: &turnSteps[owner])
                            stampEnd(owner, at: stamp)   // 长时进程的结束时刻跟着最后一块往后推
                            syncSteps()
                        }
                        break
                    }
                    if let cell = waitCellByCall[callID], let owner = execStepByCell[cell] {
                        stampEnd(owner, at: stamp)
                    }
                    guard let entry = stepIndexByCall[callID] else { break }
                    // 启动长时进程的那次调用:登记 session,好接住后续各块。
                    if entry.kind == .command, let sid = AppServerBridge.runningSessionID(in: output) {
                        stepIndexBySession[sid] = entry.index
                    }
                    if entry.kind == .command, let cell = Self.runningCellID(in: output) {
                        execStepByCell[cell] = entry.index
                    }
                    if !exactDurationCalls.contains(callID) { stampEnd(entry.index, at: stamp) }
                    applyRolloutOutput(output, kind: entry.kind, to: &turnSteps[entry.index])
                    if entry.kind == .command, let sid = AppServerBridge.runningSessionID(in: output) {
                        turnSteps[entry.index].processID = String(sid)
                    }
                    if let tool = credentialToolByCall[callID] {
                        turnSteps[entry.index].output = CredentialTools.displayResult(
                            tool: tool, turnSteps[entry.index].output)
                    }
                    syncSteps()
                case "reasoning":
                    guard !hiddenBody else { break }
                    syntheticSeq += 1
                    let texts = { (key: String) in
                        ((payload[key] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
                    }
                    if let step = AppServerBridge.thinkingStep(
                        id: (payload["id"] as? String) ?? "rs-\(syntheticSeq)",
                        content: texts("content"), summary: texts("summary")) {
                        turnSteps.append(step)
                        syncSteps()
                    }
                case "web_search_call":
                    // hosted 检索:无 call_id,一条记录即终态。
                    syntheticSeq += 1
                    let action = payload["action"] as? [String: Any]
                    let q = (action?["query"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    let failed = (payload["status"] as? String)?.lowercased() == "failed"
                    turnSteps.append(AgentStep(
                        id: "ws-\(syntheticSeq)",
                        title: AppServerBridge.webSearchTitle(q),
                        detail: AppServerBridge.webSearchDetail(q, provider: "web_search"),
                        state: failed ? .failed : .done, failureNote: nil,
                        full: (q?.count ?? 0) > 14 ? q : nil,
                        // hosted 一次常发多条 query;结果不回流本机,没有输出可回填。
                        raw: AppServerBridge.webSearchQueries(payload) ?? q))
                    syncSteps()
                case "image_generation_call":
                    syntheticSeq += 1
                    upsertImageStep(AppServerBridge.imageGenerationStep(
                        id: (payload["id"] as? String) ?? "ig-\(syntheticSeq)",
                        status: payload["status"] as? String,
                        revisedPrompt: payload["revised_prompt"] as? String,
                        savedPath: nil, completed: true))
                default: break
                }
            default: break
            }
        }
        finishTurn()
        settleBackgroundCommands(&messages, exited: exitedSessions, reports: execReportsByCall)
        return hidingIslandNotices(messages)
    }

    /// 轮询结果头部写了进程已退出。
    static func reportsExit(_ output: String) -> Bool {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).prefix(6) {
            if line == "Output:" { break }
            if line.contains("exited with code ") { return true }
        }
        return false
    }

    /// 启动时就转到后台的命令,按整份记录定终态:轮询到过退出的,沿用轮询回填的结果;
    /// 内核交过结束报告的,按报告的退出码与输出末尾回填;都没有的是没等到结束的。
    private static func settleBackgroundCommands(_ messages: inout [SessionMessage], exited: Set<Int>,
                                                 reports: [String: ExecReport]) {
        for m in messages.indices where messages[m].steps.contains(where: { $0.processID != nil }) {
            for s in messages[m].steps.indices {
                guard let pid = messages[m].steps[s].processID else { continue }
                var step = messages[m].steps[s]
                step.processID = nil
                if let sid = Int(pid), exited.contains(sid) {
                    // 轮询回填过了
                } else if let report = reports[step.id] {
                    step.state = report.failed ? .failed : .done
                    if let tail = report.outputTail {
                        step.output = String(((step.output ?? "") + tail).suffix(20000))
                    }
                    if report.failed {
                        step.failureNote = report.failure
                            ?? AppServerBridge.lastOutputLine(report.outputTail)
                            ?? "退出码 \(report.exitCode)"
                    }
                    if let seconds = ExecReport.seconds(report.duration) { step.duration = seconds }
                } else {
                    step.state = .interrupted
                    step.failureNote = "已中断"
                }
                messages[m].steps[s] = step
            }
        }
    }

    /// 预览用的最近几轮:只读文件尾部(先读 1 MB,不够再翻倍,最多 8 MB),取最后 `limit` 条
    /// 用户消息与回复。同一轮的多段回复并成一条;岛投的通知轮不算。大会话也不用整份解析。
    static func recentExchanges(of url: URL, limit: Int = 4) -> [(role: ChatMessage.Role, text: String)] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var window: UInt64 = 1 << 20
        while true {
            let start = size > window ? size - window : 0
            try? handle.seek(toOffset: start)
            guard let data = try? handle.readToEnd() else { return [] }
            // 从中间切开可能落在一个多字节字的半截:宽松解码,反正第一行会丢掉
            let text = String(decoding: data, as: UTF8.self)
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            if start > 0, !lines.isEmpty { lines.removeFirst() }   // 第一行多半被截断
            var out: [(role: ChatMessage.Role, text: String)] = []
            var skipReply = false
            for line in lines {
                guard line.contains("\"event_msg\""), let obj = parseJSON(line),
                      let payload = obj["payload"] as? [String: Any],
                      let message = payload["message"] as? String else { continue }
                switch payload["type"] as? String {
                case "user_message":
                    skipReply = isIslandNotice(message)   // 通知轮(新旧)的回复都不算对话
                    if skipReply { continue }
                    let body = splitUserMessage(message, usableSlugs: []).text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty { out.append((.user, body)) }
                case "agent_message":
                    let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !skipReply, !body.isEmpty else { continue }
                    if let last = out.last, last.role == .assistant {
                        out[out.count - 1].text += "\n\n" + body
                    } else {
                        out.append((.assistant, body))
                    }
                default: continue
                }
            }
            if out.count >= limit || start == 0 || window >= 8 << 20 {
                return Array(out.suffix(limit))
            }
            window <<= 1
        }
    }

    /// 移除系统投递的输入，保留执行步骤与面向用户的回复。
    static func hidingIslandNotices(_ messages: [SessionMessage]) -> [SessionMessage] {
        messages.filter { !($0.role == .user && isIslandNotice($0.text)) }
    }

    /// 成对包裹,或开头一个自闭合标签(观察信号轮 `<island_notice kind="observed_signal" id="…"/>`)。
    private static let islandWrapper = try! NSRegularExpression(
        pattern: #"^\s*<island_(job|notice)\b[^>]*(?:/>|>.*</island_\1>)"#, options: .dotMatchesLineSeparators)

    /// `flushMainNotices` / `runJob` / 观察信号轮等发给内核的整串。
    static func isIslandNotice(_ text: String) -> Bool {
        islandWrapper.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // MARK: - rollout response_item → 处理步骤

    /// 输出回填时的失败词形分派:命令类取输出尾行,补丁类固定「补丁未能应用」。
    enum RolloutStepKind { case command, patch, other }

    /// 电脑操作按执行顺序重放，其他工具保留脚本中的位置。
    static func execChildSteps(parent: AgentStep, actions: [AgentStep] = []) -> [AgentStep] {
        guard let source = parent.raw, CodeModeSummarizer.isExecSource(source) else { return actions }
        let calls = CodeModeSummarizer.toolCalls(source)
        // 单调用程序:父行的行尾已经是那次调用的摘要,再铺一行只是把同一件事说两遍
        // (输入逐字相同、又没有输出可给)。
        guard calls.count > 1 else { return actions }
        var pending = actions[...]
        let children: [AgentStep] = calls.enumerated().compactMap { index, call in
            if call.name == "computer", !actions.isEmpty { return pending.popFirst() }
            guard !nonStepTools.contains(call.name) else { return nil }
            // 子行的输入原文 = 这一次调用本身;详情窗据此铺全文,不再退回行内那句摘要。
            let callSource = CodeModeSummarizer.callSource(call)
            let inline = CodeModeSummarizer.callDetail(call)
            var child = AgentStep(id: "\(parent.id)#\(index)",
                             title: AppServerBridge.nestedCallTitle(call.name),
                             detail: inline,
                             // rollout 不记嵌套调用的成败,只能表述「程序里有这一步」。
                             state: .done, failureNote: nil,
                             // 行内已是参数全部时不弹气泡,与命令行同一约定。
                             full: inline == CodeModeSummarizer.callBody(call) ? nil
                                 : CodeModeSummarizer.fullSummary(callSource, includeIntent: false),
                             raw: callSource,
                             parentID: parent.id)
            child.kind = AgentStep.kind(forTool: call.name)
            return child
        }
        return children + pending
    }

    /// 不算步骤的工具:规划、提问、权限申请。与实时链 stepTypes 的裁定一致 ——
    /// 顶层不铺行,code mode 程序里也不铺子行。
    static let nonStepTools: Set<String> = ["update_plan", "request_user_input",
                                            "request_permissions"]

    /// rollout 的工具调用 → 步骤快照。标题词表与实时 `stepSnapshot` 对齐;
    /// 规划/提问/权限申请不算步骤,与实时 stepTypes 的裁定一致。
    /// internal 供单测直接喂调用名与参数,验 resume 链与实时链的词形一致。
    static func rolloutStep(id: String, name: String, args: [String: Any],
                            rawInput: String?, namespace: String? = nil)
        -> (step: AgentStep, kind: RolloutStepKind)? {
        guard var built = untypedRolloutStep(id: id, name: name, args: args, rawInput: rawInput,
                                             namespace: namespace) else { return nil }
        built.step.kind = built.step.raw.map(CodeModeSummarizer.isExecSource) == true
            ? .code : AgentStep.kind(forTool: name)
        return built
    }

    private static func untypedRolloutStep(id: String, name: String, args: [String: Any],
                                           rawInput: String?, namespace: String?)
        -> (step: AgentStep, kind: RolloutStepKind)? {
        switch name {
        case _ where nonStepTools.contains(name):
            return nil
        case "write_stdin":
            // 空 chars = 纯轮询(只是等长时进程吐输出,一次安装能来几十次),不是模型的
            // 语义动作,不铺行;真写入(含 Ctrl-C 这类控制字符)才成行。
            let chars = (args["chars"] as? String) ?? ""
            guard !chars.isEmpty else { return nil }
            let shown = AppServerBridge.stdinDisplay(chars)
            return (AgentStep(id: id, title: "写入输入…", detail: shown,
                              state: .done, failureNote: nil, raw: chars), .command)
        case "exec_command", "exec":
            // Anthropic/Chat 降级后的 exec 走 function_call，源码在 args["input"] 而非 rawInput。
            let cmd = (args["cmd"] as? String) ?? (args["input"] as? String) ?? rawInput ?? ""
            let (detail, full) = AppServerBridge.commandDetail(cmd)
            // 模型写了说明就用说明当标题,与实时链一致
            let described = (args["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (AgentStep(id: id, title: described.flatMap { $0.isEmpty ? nil : $0 } ?? AppServerBridge.commandTitle(cmd),
                              detail: detail, state: .done, failureNote: nil,
                              full: full, raw: cmd),
                    .command)
        case "apply_patch":
            let patch = (args["input"] as? String) ?? rawInput ?? ""
            return (AgentStep(id: id, title: "编辑文件…", detail: patchSummary(patch),
                              state: .done, failureNote: nil), .patch)
        case "web_search":
            let q = (args["query"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return (AgentStep(id: id, title: AppServerBridge.webSearchTitle(q), detail: q,
                              state: .done, failureNote: nil,
                              full: (q?.count ?? 0) > 14 ? q : nil, raw: q), .other)
        case "send_image", "view_image":
            let path = args["path"] as? String
            return (AgentStep(id: id, title: "传送图像…",
                              detail: path.map { ($0 as NSString).lastPathComponent },
                              state: .done, failureNote: nil), .other)
        case "computer":
            return (AgentStep(id: id, title: AppServerBridge.computerStatusLabel,
                              detail: args["action"] as? String,
                              state: .done, failureNote: nil, raw: AppServerBridge.prettyJSON(args)), .other)
        default:
            // MCP 的 server 名在 rollout 里只存在于 namespace(形如 `mcp__<server>`)。
            // 行内摘要与悬停全文都走实时链同一条 toolCallDetail,两条链的词形必须一致。
            let server = namespace.flatMap {
                $0.hasPrefix("mcp__") ? String($0.dropFirst(5)) : nil
            }.flatMap { $0.isEmpty ? nil : $0 }
            let title = AppServerBridge.isImageTool(name) ? "生成图像…" : "调用 \(name)…"
            let payload: Any? = args.isEmpty ? rawInput : args
            let (detail, full) = AppServerBridge.toolCallDetail(payload, source: server)
            return (AgentStep(id: id, title: title, detail: detail,
                              state: .done, failureNote: nil, full: full,
                              raw: AppServerBridge.prettyJSON(payload)), .other)
        }
    }

    /// apply_patch 摘要:文件名(最多两个,多则「等 N 个文件」)+ ± 行数,对齐实时词形。
    private static func patchSummary(_ patch: String) -> String? {
        var names: [String] = []
        var added = 0, removed = 0
        for line in patch.split(separator: "\n") {
            if line.hasPrefix("*** "), line.contains(" File:"),
               let colon = line.firstIndex(of: ":") {
                let path = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { names.append((path as NSString).lastPathComponent) }
            } else if line.hasPrefix("+") { added += 1 }
            else if line.hasPrefix("-") { removed += 1 }
        }
        guard !names.isEmpty else { return nil }
        var summary = names.prefix(2).joined(separator: "、")
        if names.count > 2 { summary += " 等 \(names.count) 个文件" }
        if added > 0 || removed > 0 { summary += " +\(added) −\(removed)" }
        return summary
    }

    /// code mode 的 exec 到了让出时间还没跑完,输出头一行是「Script running with cell ID 6」:取出 cell id。
    /// 只看开头,正文里同样的字不算。
    static func runningCellID(in output: String) -> String? {
        let head = output.prefix(120)
        guard let r = head.range(of: "Script running with cell ID ") else { return nil }
        let id = head[r.upperBound...].prefix { !$0.isWhitespace }
        return id.isEmpty ? nil : String(id)
    }

    /// rollout 的工具输出:多数工具落字符串,exec/computer 这类落内容块数组
    /// (`[{type:"input_text",text:…}]`)。图片块只有 base64,铺进详情窗是一堵乱码,跳过。
    static func rolloutOutputText(_ output: Any?) -> String? {
        if let text = output as? String { return text.isEmpty ? nil : text }
        guard let blocks = output as? [[String: Any]] else { return nil }
        let text = blocks.compactMap { $0["text"] as? String }.joined()
        return text.isEmpty ? nil : text
    }

    /// 轮询块并进启动行:只取正文(丢掉每块的元数据头),并按退出码补终态 ——
    /// 长时进程的成败在最后一块才揭晓,启动那次只知道「已启动」。
    private static func appendExecChunk(_ output: String, to step: inout AgentStep) {
        let body = AppServerBridge.execOutputBody(output)
        if !body.isEmpty {
            step.output = String(((step.output ?? "") + body).suffix(20000))
        }
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).prefix(6) {
            if line == "Output:" { break }
            guard let r = line.range(of: "exited with code ") else { continue }
            let code = Int(line[r.upperBound...].trimmingCharacters(in: .whitespaces)) ?? 0
            if code != 0 {
                step.state = .failed
                step.failureNote = AppServerBridge.lastOutputLine(step.output) ?? "退出码 \(code)"
            }
            break
        }
    }

    /// 工具输出 → 终态回填。退出码只认「Output:」之前的头部元数据行
    /// (`Process exited with code N` / `Exit code: N`),输出正文里的同形文本不误伤;
    /// 被拒绝的调用内核固定回「… rejected by user」。
    private static func applyRolloutOutput(_ output: String, kind: RolloutStepKind,
                                           to step: inout AgentStep) {
        // 详情窗要全文,不只失败尾行;MCP 结果先还原成与实时链同一份文本。
        // 命令类再剥掉 unified_exec 的元数据头 —— 详情窗要的是进程输出,不是运行时账目。
        let body = kind == .other
            ? mcpResultText(output) ?? webSearchResultText(output) ?? output
            : AppServerBridge.execOutputBody(output)
        step.output = String(body.prefix(20000))
        let head = output.split(separator: "\n", omittingEmptySubsequences: false).prefix(6)
        if let first = head.first, first.contains("rejected by user") {
            step.state = .failed
            step.failureNote = "未获批准"
            return
        }
        var exitCode: Int?
        for line in head {
            if line == "Output:" { break }
            if let r = line.range(of: "exited with code ") ?? line.range(of: "Exit code: ") {
                exitCode = Int(line[r.upperBound...].trimmingCharacters(in: .whitespaces))
                break
            }
        }
        guard let code = exitCode, code != 0 else { return }
        step.state = .failed
        switch kind {
        case .patch:
            step.failureNote = "补丁未能应用"
        case .command, .other:
            step.failureNote = AppServerBridge.lastOutputLine(output) ?? "退出码 \(code)"
        }
    }

    /// MCP 结果在 rollout 里裹着 `Wall time: …\nOutput:` 头,正文是转义的内容块数组。
    /// 认得出才还原成与实时链同一份文本,否则保留原文。internal 供单测直喂原文。
    static func mcpResultText(_ output: String) -> String? {
        let body: Substring
        if let marker = output.range(of: "\nOutput:\n") { body = output[marker.upperBound...] }
        else if output.hasPrefix("Output:\n") { body = output.dropFirst(8) }
        else { return nil }
        guard body.hasPrefix("["), let data = body.data(using: .utf8),
              let blocks = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              !blocks.isEmpty,
              blocks.allSatisfy({ $0["text"] != nil || $0["type"] != nil })
        else { return nil }
        return AppServerBridge.toolContentText(blocks)
    }

    /// 客户端检索的输出是整块 JSON(开头压着 citation_format 指令),铺开是一堵墙。
    /// 认得出 `results[]` 才压成与实时链同一份来源表。internal 供单测直喂原文。
    /// 联网检索(客户端 provider)的输出带每条结果的网址与标题:写回引用来源表。
    /// 实时链由 webSearch item 写;重启后会话从 rollout 重建,不在这里补,来源列表只剩域名。
    static func recordSearchSources(_ output: String) {
        guard output.hasPrefix("{"), output.contains("\"results\""), let data = output.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let results = obj["results"] as? [[String: Any]], !results.isEmpty else { return }
        let entries: [(url: String, title: String)] = results.compactMap {
            guard let url = $0["url"] as? String, !url.isEmpty else { return nil }
            return (url, ($0["title"] as? String) ?? "")
        }
        CitationSourceStore.shared.record(sources: entries, provider: results.first?["source"] as? String)
    }

    static func webSearchResultText(_ output: String) -> String? {
        guard output.hasPrefix("{"), let data = output.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let results = obj["results"] as? [[String: Any]]
        else { return nil }
        return AppServerBridge.webSourcesText(results)
    }

    // MARK: - 小工具

    private static let headCap = 256 * 1024     // 单文件头部扫描上限
    // 分块大小 16 KB:典型会话首块即凑齐所需字段。**别为浅扫调小** —— 首行不是
    // session_meta(或整份没有 meta)的文件会一路读到 headCap,块越小系统调用越多,实测
    // 降到 4 KB 反而从 0.40s 劣化到 0.71s。
    private static let firstChunk = 40 * 1024   // 覆盖 p100 的首行(实测 max 36.4 KB)
    private static let headChunk = 16 * 1024

    /// 从缓冲切出一整行(不含换行符)并前移;`flush` 时把残留也当作一行吐出。
    /// 返回 nil = 本轮没有完整行,需要再读一块。
    private static func nextLine(_ buffer: inout Data, flush: Bool) -> Data? {
        if let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer = Data(buffer[buffer.index(after: nl)...])
            return line
        }
        guard flush, !buffer.isEmpty else { return nil }
        let line = buffer
        buffer = Data()
        return line
    }

    private static func parseJSON(_ line: Substring) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// ISO8601(带毫秒)→ Date;wai 的 meta timestamp 形如 `2026-06-11T11:53:09.932Z`。
    // 两个档位各缓存一个 formatter:ISO8601DateFormatter 的构造相当贵,原来每个 rollout
    // 都新建一次(939 份就是 939 次),是全量扫描里仅次于解码的热点。
    /// 同理缓存:`ByteCountFormatter.string(fromByteCount:countStyle:)` 这个静态便利方法
    /// 内部每次都新建一个 formatter。
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseDate(_ s: String) -> Date? {
        isoFractional.date(from: s) ?? isoPlain.date(from: s)
    }

    // MARK: - 还原岛侧发送变换(让 /resume 气泡与实时一致)

    /// 把内核记录的 user_message 整串拆回实时气泡的三件套：干净文字 + 图片路径 +
    /// 文件路径。岛发送时把每个附件路径**按行追加在文字之后**、并给命中可用技能的
    /// 词加 `$` 前缀（见 `IslandViewModel.markSkillMentions` / `submit`），这里逆向：
    /// 从末尾剥掉附件路径行(按扩展名分回图片/文件)，再去掉技能 slug 的 `$`。
    static func splitUserMessage(_ raw: String, usableSlugs: Set<String>)
        -> (text: String, images: [String], files: [String]) {
        var lines = raw.components(separatedBy: "\n")
        var images: [String] = []
        var files: [String] = []
        // 附件总是追加在文字之后 → 从末尾往前剥,遇到非路径行即停。
        while let last = lines.last, isAttachmentPathLine(last) {
            lines.removeLast()
            if Attachment.isImage(URL(fileURLWithPath: last)) { images.insert(last, at: 0) }
            else { files.insert(last, at: 0) }
        }
        let body = stripSkillMarkers(lines.joined(separator: "\n"), slugs: usableSlugs)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (body, images, files)
    }

    /// 内核把每张本地图片记成 `<image name=[Image #N] path="…">` + 紧随的 input_image
    /// (data URL)。取出「原路径 → data URL」,原图被删后靠它补回。
    static func userEmbeddedImages(_ payload: [String: Any]) -> [String: String] {
        let content = payload["content"] as? [[String: Any]] ?? []
        var found: [String: String] = [:]
        for (index, item) in content.enumerated() where index + 1 < content.count {
            guard item["type"] as? String == "input_text",
                  let text = item["text"] as? String, text.hasPrefix("<image "),
                  let start = text.range(of: " path=\""),
                  let end = text.range(of: "\">", options: .backwards),
                  start.upperBound <= end.lowerBound else { continue }
            let next = content[index + 1]
            guard next["type"] as? String == "input_image",
                  let data = next["image_url"] as? String else { continue }
            found[String(text[start.upperBound..<end.lowerBound])] = data
        }
        return found
    }

    /// 一行是否是「岛追加的附件路径」：绝对路径，且带可识别扩展名(覆盖已不在的
    /// 文件，如旧版本放在系统临时目录的 `…/wai-paste-XXXX.png`)或文件当前仍存在。
    private static func isAttachmentPathLine(_ line: String) -> Bool {
        guard line.hasPrefix("/") else { return false }
        if !URL(fileURLWithPath: line).pathExtension.isEmpty { return true }
        return FileManager.default.fileExists(atPath: line)
    }

    /// 去掉 `markSkillMentions` 加的 `$` 前缀——仅当其后整词确为当前可用技能 slug，
    /// 从而不误伤用户真打的 `$`(如 `$100`、`$PATH`)。
    private static func stripSkillMarkers(_ text: String, slugs: Set<String>) -> String {
        guard !slugs.isEmpty, text.contains("$") else { return text }
        let pattern = "(?<![A-Za-z0-9_$@-])\\$([A-Za-z0-9_-]+)(?![A-Za-z0-9_-])"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var result = ""
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let word = ns.substring(with: m.range(at: 1))
            result += slugs.contains(word) ? word : ns.substring(with: m.range)  // 命中→去$,否则原样保留
            last = m.range.location + m.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    /// 多行消息压成单行标题并截断(不补「…」,显示处自己单行截断)。
    private static func condense(_ s: String) -> String {
        // 先截断再处理:结果最多 60 字,而首条消息可能是几十 KB 的粘贴,
        // 对全串做 replacingOccurrences 纯属白做(扫描热点之一)。
        let head = s.count > 200 ? String(s.prefix(200)) : s
        // 岛投递的通知/任务轮带 <island_job …>/<island_notice> 包裹,标题只留人话。
        let oneLine = head.replacingOccurrences(of: #"</?island_(?:job|notice)[^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(oneLine.prefix(60))
    }
}
