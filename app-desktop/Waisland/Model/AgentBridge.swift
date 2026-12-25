import Foundation

/// One streamed step of an agent reply.
enum AgentEvent: Sendable {
    case token(String)            // a chunk of assistant text
    case replaceText(String)      // authoritative completed text for the whole assistant bubble
    case status(String)           // live activity label (reading, running a command, searching…)
    case step(AgentStep)          // 一步处理过程的生命周期快照(同 id 重复推送 = 更新该步)
    case panelObjects([InternalRollContext.Object])
    case stepParent(child: String, parent: String)  // 工具终态先于归属通知到达时补齐父行。
    case segmentSealed(String)    // 一段正文封板(agentMessage item 完成时的权威全文):
                                  // 多段轮次据此把已完成段固化成独立块、缓存渲染;
                                  // 正在流式的段不受影响,继续走 token/replaceText。
    case image(String)            // a generated/produced image was saved at this absolute path
    case interrupted
    case done                     // the reply finished normally
    case error(String)            // something went wrong
    case approval(ApprovalRequest) // the agent needs permission to run something (Ask tier)
    case userInput(UserInputRequest) // 计划模式等：agent 用 request_user_input 工具向用户结构化提问
    case compaction(CompactionEvent) // 上下文压缩开始、完成或失败
    case contextUsage(active: Int, window: Int?) // 上一请求的上下文占用(≈当前历史大小)与模型窗口
    case userMessage(String)      // 内核把一条用户输入记进历史(本轮首条,或被吸走的插话):插话交接的时点
    case turnStarted(threadID: String, turnID: String) // 内核受理本轮:学习信号据此精确归属到轮次
    case execReport(ExecReport)   // 内核把一条后台命令的结束报告交给了模型(注入本轮或本轮就是它起的)
    case tellUser(String)         // 模型调了 tell_user:通知轮里对用户开口的唯一一条路,任何轮都显示成一段正文
}

/// 内核交给模型的后台命令结束报告(`<exec_report call=… exit_code=… duration=…>`)。
/// 实时链从 rawResponseItem 解析,重建链从 rollout 的用户消息解析,同一个构造函数。
struct ExecReport: Equatable, Sendable, Decodable {
    enum CodingKeys: String, CodingKey {
        case callID = "callId"
        case exitCode, duration, command, failure, outputTail, status, description, logPath
    }

    let callID: String
    let exitCode: Int
    /// 内核写的时长原文:「3m12s」或「4.2s」
    let duration: String
    let command: String
    /// 失败原因(进程没跑起来、被网络策略拦下等)
    let failure: String?
    /// 输出末尾(内核截到最后 30 行)
    let outputTail: String?
    /// completed / failed / stopped / matched / timeout;旧报告没有这一项
    var status: String = ""
    /// 模型写的一句说明
    var description: String? = nil
    /// 完整输出的日志文件
    var logPath: String? = nil

    static let tag = "<exec_report"

    init(callID: String, exitCode: Int, duration: String, command: String,
         failure: String? = nil, outputTail: String? = nil) {
        self.callID = callID
        self.exitCode = exitCode
        self.duration = duration
        self.command = command
        self.failure = failure
        self.outputTail = outputTail
    }

    /// 解析报告正文;不是报告返回 nil。
    init?(text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix(Self.tag), let headEnd = body.firstIndex(of: ">") else { return nil }
        let head = String(body[..<headEnd])
        if head.contains(#"format="json""#) {
            let end = "</exec_report>"
            guard body.hasSuffix(end) else { return nil }
            let json = body[body.index(after: headEnd)...].dropLast(end.count)
            guard let report = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
                  !report.callID.isEmpty else { return nil }
            self = report
            return
        }
        func attribute(_ name: String) -> String? {
            guard let start = head.range(of: "\(name)=\"") else { return nil }
            let rest = head[start.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        guard let call = attribute("call"), let code = attribute("exit_code").flatMap(Int.init) else { return nil }
        var command = "", failure: String?, description: String?, logPath: String?
        var tail: [Substring] = [], inTail = false
        for line in body[body.index(after: headEnd)...].split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("</exec_report>") { break }
            if inTail { tail.append(line); continue }
            if line.hasPrefix("命令：") { command = String(line.dropFirst(3)) }
            else if line.hasPrefix("说明：") { description = String(line.dropFirst(3)) }
            else if line.hasPrefix("完整输出：") { logPath = String(line.dropFirst(5)) }
            else if line.hasPrefix("失败原因：") { failure = String(line.dropFirst(5)) }
            else if line.hasPrefix("输出末尾：") { inTail = true }
        }
        let joined = tail.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(callID: call, exitCode: code, duration: attribute("duration") ?? "",
                  command: command, failure: failure,
                  outputTail: joined.isEmpty || joined == "（无输出）" ? nil : joined)
        self.status = attribute("status") ?? ""
        self.description = description
        self.logPath = logPath
    }

    var failed: Bool {
        switch status {
        case "matched", "completed": return false
        case "failed", "stopped", "timeout": return true
        default: return exitCode != 0 || failure != nil
        }
    }

    /// 起因行文案:「后台命令 `npm test` 已完成，用时 3 分 12 秒」
    var causeText: String {
        let took = Self.readableDuration(duration)
        let tookPart = took.map { "，用时 \($0)" } ?? ""
        let what: String
        if let description, !description.isEmpty {
            what = "「\(description)」"
        } else {
            let shown = command.count > 60 ? String(command.prefix(60)) + "…" : command
            what = "`\(shown)`"
        }
        switch status {
        case "matched": return "等到了\(what)\(tookPart)"
        case "timeout": return "没等到\(what)，等了 \(took ?? "一阵")"
        case "stopped": return "后台命令\(what)被你停了\(tookPart)"
        default: break
        }
        if !failed { return "后台命令\(what)已完成\(tookPart)" }
        if exitCode == -1 { return "后台命令\(what)没能跑完\(tookPart)" }
        return "后台命令\(what)失败了，退出码 \(exitCode)\(tookPart)"
    }

    /// 「3m12s」→ 192,「4.2s」→ 4.2
    static func seconds(_ raw: String) -> TimeInterval? {
        guard raw.hasSuffix("s") else { return nil }
        if let m = raw.firstIndex(of: "m") {
            guard let minutes = Double(raw[..<m]),
                  let secs = Double(raw[raw.index(after: m)...].dropLast()) else { return nil }
            return minutes * 60 + secs
        }
        return Double(raw.dropLast())
    }

    /// 「3m12s」→「3 分 12 秒」,「4.2s」→「4.2 秒」
    static func readableDuration(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        if let m = raw.firstIndex(of: "m") {
            let minutes = raw[..<m]
            let seconds = raw[raw.index(after: m)...].dropLast()
            return "\(minutes) 分 \(seconds) 秒"
        }
        return raw.hasSuffix("s") ? "\(raw.dropLast()) 秒" : raw
    }
}

/// 一步处理过程：工具类 item(命令/搜索/编辑/MCP 调用/图像等)的展示快照。
/// 由 bridge 从 `item/started|updated|completed` 提炼;`id` 即内核 item id,
/// 同 id 的后续快照覆盖前者(started→completed 就是同一步从 running 到 done/failed)。
/// reasoning / plan / agentMessage 不算步骤 —— 它们分别是思考、规划与正文本身。
struct AgentStep: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case running
        case done
        case failed
        /// 命令转到后台、回合已经结束,进程还在跑;结束时由内核的结束事件回填
        case background
        /// 后台命令没等到结束:会话关了、内核重启了
        case interrupted
    }

    let id: String
    var title: String          // 主文案,沿用 statusText 词表(「运行 pytest…」「联网搜索 “…”…」)
    var detail: String?        // 等宽参数摘要:命令首行 / query / 文件名与 ± 行数 / server 等
    var state: State
    var failureNote: String?   // 失败原因(退出码、补丁不匹配、MCP error message 等)
    /// 悬停才展开的完整信息:行内被截断的那部分的全文(完整命令 / 意图全文 + 全部
    /// tools.* 调用 / 完整文件清单)。nil = 行内已是全部,不弹气泡。
    var full: String? = nil
    /// 详情窗用:工具输入原文(完整命令 / exec 的 JS 源码 / 补丁),不截断。
    var raw: String? = nil
    /// 详情窗用:工具输出全文(20k 上限,再长的输出看头部足够定位)。
    var output: String? = nil
    /// 详情窗用:生成图像落盘的本地文件,输出区据此渲染缩略图。
    var imagePath: String? = nil
    var inlineComputerImage = false
    /// 是否由 `imageGeneration` 链路产生，用于区分 256×256 生图画框与普通 32pt 附图缩略图。
    var isImageGeneration = false
    /// 父步骤 id(code mode:发起本次调用的 exec 行)。nil = 顶层行。
    /// 实时链靠内核下发的 cell↔call 归属填,resume 链靠静态解析 JS 源码填。
    var parentID: String? = nil
    /// 模型的思考(不是工具调用):详情窗把 `raw` 当思考全文展示,不按命令处理。
    var isThinking = false
    /// 派出子智能体的那一步(spawn_agent):子智能体的实时状态投影在这里,行下挂它最近的步骤。
    var subagent: SubagentLink? = nil
    /// 这一步开始的时刻:实时链按第一次收到这一步的时刻记,重建链取调用那一行的时间戳。
    var startedAt: Date? = nil
    /// 这一步用了多久(秒)。内核报了就用内核的(命令、MCP、动态工具),否则按开始到收尾的时刻差;
    /// 还在跑、或没看到它开始(一出现就已收尾)为 nil。
    var duration: TimeInterval? = nil
    /// 这一步是哪类动作:时间线上按它画图标
    var kind: Kind = .tool
    /// 命令的进程编号(内核 unified exec)。回合收尾时还在跑、又带编号的命令就是转到后台的那条。
    var processID: String? = nil
    /// 命令的退出码;内核没报时为空
    var exitCode: Int? = nil

    enum Kind: Equatable, Sendable {
        case command, input, edit, web, browser, computer, tool, code, thinking, image, agent
    }

    /// 工具名 → 类型。code mode 程序里的调用、resume 链的通用工具、MCP 与动态工具共用这一张表
    static func kind(forTool name: String) -> Kind {
        var n = name.lowercased()
        // code mode 里的 MCP 调用带 `mcp__<server>__` 前缀,取最后一段的裸名
        if n.hasPrefix("mcp__"), let cut = n.range(of: "__", options: .backwards) { n = String(n[cut.upperBound...]) }
        switch n {
        case "exec_command", "exec", "shell", "shell_command", "local_shell": return .command
        case "write_stdin": return .input
        case "apply_patch": return .edit
        case "web_search", "web_fetch": return .web
        case "computer": return .computer
        case "send_image", "view_image": return .image
        case "spawn_agent", "send_input", "resume_agent", "wait", "close_agent": return .agent
        default: break
        }
        if n.hasPrefix("browser") { return .browser }
        if n.hasPrefix("terminal") { return .command }
        if n.hasPrefix("computer") { return .computer }
        if AppServerBridge.isImageTool(n) { return .image }
        return .tool
    }
}

extension AgentStep {
    /// 同 id 的新快照接上旧的那份:开始时刻沿用第一次见到的;收尾时内核没报耗时,就按开始到现在补上。
    /// 一出现就已收尾的(没看到它开始)不猜耗时。
    func timed(after previous: AgentStep?, now: Date = Date()) -> AgentStep {
        var step = self
        step.startedAt = previous?.startedAt ?? step.startedAt ?? now
        guard step.state != .running, step.duration == nil else { return step }
        if let known = previous?.duration {
            step.duration = known
        } else if previous?.state == .running || previous?.state == .background, let start = step.startedAt {
            step.duration = max(0, now.timeIntervalSince(start))
        }
        return step
    }

    /// 一轮收尾时把还在跑的这一步归为完成,耗时按开始到现在补上。
    /// 带进程编号的命令转到后台:不收尾,等内核的结束事件回填。
    mutating func settle(now: Date = Date()) {
        guard state == .running else { return }
        if kind == .command, processID != nil {
            state = .background
            return
        }
        state = .done
        if duration == nil, let startedAt { duration = max(0, now.timeIntervalSince(startedAt)) }
    }

    /// 后台命令没等到结束(会话关了、内核重启了)。
    mutating func markInterrupted(now: Date = Date()) {
        guard state == .background else { return }
        state = .interrupted
        failureNote = "已中断"
        if duration == nil, let startedAt { duration = max(0, now.timeIntervalSince(startedAt)) }
    }
}

/// 「派出子智能体」那一步上挂的子智能体投影。bridge 只填派出时就知道的(线程、任务、模型),
/// 运行中的状态由会话里的 `SubagentRecord` 投影进来(见 IslandViewModel+Background)。
struct SubagentLink: Equatable, Sendable {
    var threadID: String?
    var prompt: String?
    var model: String?
    var effort: String?
    /// 行下缩进挂的最近几步(运行中才挂)。
    var recent: [AgentStep] = []
    var stepCount = 0
    var waiting = false
    var startedAt: Date?
    var endedAt: Date?
}

/// request_user_input 工具的一个预设选项（label 即回传给模型的答案值）。
struct UserInputOption: Identifiable, Sendable {
    var id: String { label }
    let label: String
    let description: String
}

/// request_user_input 工具的一个问题。`options` 为空表示自由文本作答。
struct UserInputQuestion: Identifiable, Sendable {
    let id: String          // 回传 answers 的 key
    let header: String      // 短标签
    let question: String    // 问题正文
    let isSecret: Bool      // 答案敏感（用安全输入框）
    let options: [UserInputOption]   // 预设选项；空 = 自由文本
}

/// 卡片在等谁的活:决定停止一轮、重启进程时这张卡由谁来收。
enum CardOwner: Equatable, Sendable {
    case turn             // 挂着它的会话自己这一轮(内核请求、本地确认)
    case subagent(String) // 同一进程里的子智能体线程,轮停了它还在跑
    case session(UUID)    // 另一条会话(工单)的轮;寄放在别处时不随宿主的轮作废
}

/// 一次 request_user_input 交互：把问题带到 UI，答完调用 `respond` 把 `{qid: [答案]}`
/// 回传给 app-server 以续上挂起的 turn。只应答一次。
final class UserInputRequest: @unchecked Sendable, Identifiable {
    let id = UUID()
    let questions: [UserInputQuestion]
    let owner: CardOwner
    /// 非 nil = 凭证卡(credential_request / credential_save):画成凭证卡,答案按 `CredentialDecision` 编码。
    let credential: CredentialPrompt?
    private let onAnswer: ([String: [String]]) -> Void
    private let lock = NSLock()
    private var answered = false

    init(questions: [UserInputQuestion], owner: CardOwner = .turn, credential: CredentialPrompt? = nil,
         onAnswer: @escaping ([String: [String]]) -> Void) {
        self.questions = questions
        self.owner = owner
        self.credential = credential
        self.onAnswer = onAnswer
    }

    /// answers: 问题 id → 该问题选定/填写的答案数组（单选即一个元素）。
    func respond(_ answers: [String: [String]]) {
        lock.lock(); defer { lock.unlock() }
        guard !answered else { return }
        answered = true
        onAnswer(answers)
    }
}

/// An interactive approval the agent is waiting on. Carry it to the UI, then
/// 审批卡上先给人看的内容:发邮件就先看这封信(收件人、主题、正文),不是一串参数。
enum ApprovalPreview: Sendable, Equatable {
    case email(EmailDraft)
}

/// 一封要发出(或存成草稿)的邮件,从 MCP 工具入参里读出来
struct EmailDraft: Sendable, Equatable {
    var to: [String]
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String
    var body: String
    var attachments = 0
    /// 只存草稿,不发出去
    var isDraft = false
}

/// call `respond(approve:)` exactly once with the user's decision.
final class ApprovalRequest: @unchecked Sendable, Identifiable {
    /// 审批种类：三种 `*/requestApproval` 加 MCP 工具调用征询，正文体裁与应答形状都不同。
    enum Kind: Sendable { case command, fileChange, permissions, mcp }

    let id = UUID()
    let kind: Kind
    /// 正文主体：命令原文 / 文件改动清单 / 申请的权限清单 / MCP 工具入参。
    let command: String
    let cwd: String?
    /// 模型给出的理由（内核 params.reason）或来源说明，可空。
    let reason: String?
    /// 卡片标题里的对象名（当前只有 MCP 工具名）。
    let subject: String?
    /// 卡上先给人看的内容(如邮件);nil = 照常显示 `command`
    let preview: ApprovalPreview?
    /// 终端输入与上传文件清单需要能逐项核对。
    var showsFullCommand: Bool {
        kind == .mcp && (subject == "terminal_run" || subject == "terminal_send_key" || subject == "browser_upload")
    }
    let owner: CardOwner
    private let onDecision: (Bool) -> Void
    private let lock = NSLock()
    private var answered = false

    init(kind: Kind = .command, command: String, cwd: String?, reason: String? = nil,
         subject: String? = nil, preview: ApprovalPreview? = nil, owner: CardOwner = .turn,
         onDecision: @escaping (Bool) -> Void) {
        self.kind = kind
        self.command = command
        self.cwd = cwd
        self.reason = reason
        self.subject = subject
        self.preview = preview
        self.owner = owner
        self.onDecision = onDecision
    }

    func respond(approve: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !answered else { return }
        answered = true
        onDecision(approve)
    }
}

/// The single seam between the UI and your agent kernel.
///
/// When your kernel is ready, implement this protocol over it and assign an
/// instance to `IslandViewModel.agent`. The UI never needs to change.
/// How much the agent is allowed to do on the machine.
enum PermissionMode: String, CaseIterable, Sendable {
    case ask      // read-only: look, search, answer — propose changes, don't make them
    case auto     // Execut 沿用已保存的档位值。
    case bypass   // full access: real whole-Mac control (apps, screen, settings) — no limits

    var label: String {
        switch self {
        case .ask: return "Ask"
        case .auto: return "Execut"
        case .bypass: return "Bypass"
        }
    }
}

/// 内核不支持某项控制面操作时抛出（如占位用的 EchoAgentBridge）。UI 据此给出友好提示。
enum AgentBridgeError: LocalizedError {
    case unsupported
    var errorDescription: String? { "当前内核不支持该操作" }
}

/// 一条发给 agent 的输入项：普通文本，或一张本地图片（对应内核 `UserInput::LocalImage`，
/// 序列化时自动转 base64 data URL）。「教我做」蒸馏用它把「文字步骤 + 标注关键帧」交错喂给
/// 多模态会话模型 —— 让模型**亲眼看**非 AX 应用里点了什么、界面前后如何变化。
enum AgentInputItem: Sendable {
    case text(String)
    case localImage(path: String)   // 绝对路径
}

/// 内核拒绝插话时，发送方保留未送达内容。
enum SteerRefusal: Error { case noActiveTurn, notSteerable }

protocol AgentBridge: Sendable {
    func reply(to message: String) -> AsyncStream<AgentEvent>
    /// 结构化多模态输入（文本 + 本地图片交错）。默认实现退化为纯文本 `reply(to:)`（丢图），
    /// 只有 AppServerBridge 真发图（走内核 localImage 输入项）。
    func reply(inputItems: [AgentInputItem]) -> AsyncStream<AgentEvent>
    /// 把消息插进正在跑的这轮(内核在下一次模型请求前并入);没活动轮/这轮不可插话时抛 `SteerRefusal`。
    func steer(inputItems: [AgentInputItem]) async throws
    /// Forget any conversation state so the next turn starts fresh. Optional.
    func reset()
    /// Change the permission posture for subsequent turns. Optional.
    func setPermissionMode(_ mode: PermissionMode)
    /// Abort the in-flight turn on the server so background work actually stops. Optional.
    func interrupt()
    /// 恢复一条历史会话(wai 线程),让之后的对话接着它继续。Optional。
    func resumeThread(id: String) async throws
    /// 后台恢复历史会话：立即返回，恢复(含起内核进程)在后台跑。Optional。
    func beginResume(id: String)
    /// 等后台恢复出结果；没有在飞的恢复则立即返回。Optional。
    func awaitResume() async throws
    /// 开/关计划模式：开启后每轮 turn/start 带 plan 协作模式（模型先规划、必要时征询，
    /// 不直接动手）；关闭则恢复默认。仅设标志，下一轮生效。Optional。
    func setPlanMode(_ on: Bool)
    /// 换本会话的推理强度（reasoning effort）；仅设标志，下一轮 turn/start 生效。Optional。
    func setEffort(_ effort: String)

    // MARK: - 控制面操作（「/」指令面板）
    // 都对应 wai app-server 的现成方法；非 AppServerBridge 默认抛 unsupported。
    /// 压缩当前线程上下文，并返回实际任务的开始、完成或失败事件流。
    func compactThread() async throws -> AsyncStream<CompactionEvent>
    /// 复刻当前会话（thread/fork）并将后续对话切到复刻出的新线程。
    @discardableResult func forkThread() async throws -> (sourceID: String, rollout: URL)?
    /// 给这条线程做收尾整理的后台分身:另一个内核进程,起轮时从这条线程 fork 出临时线程。非内核桥没有。
    func wrapupFork(of thread: String, title: String) -> AgentBridge?
    /// 关掉这个桥的进程,不等它退出。
    func endProcess()
    /// 重命名当前会话（thread/name/set）。
    func renameThread(_ name: String) async throws
    /// 把最后几轮从线程上下文里撤掉（thread/rollback）;报错卡重试前先撤掉失败的那一轮。
    func rollbackTurns(_ count: Int) async throws
    /// 设置长任务目标（thread/goal/set）。
    func setGoal(_ objective: String) async throws
    func clearGoal() async throws
    /// 读取当前长任务目标（thread/goal/get）；无目标返回 nil。
    func currentGoal() async throws -> String?
    /// 开/关该线程的记忆生成（thread/memoryMode/set）。
    func setMemoryMode(enabled: Bool) async throws
    /// 同步本地记忆开关状态（恢复/新建线程时供桥写入 `memories.generate_memories`，不发 RPC）。
    func syncMemoryModeState(enabled: Bool)
    /// 列出已配置的 MCP 服务器与工具（mcpServerStatus/list），返回给 UI 直接展示的文本。
    func listMcpTools() async throws -> String

    // MARK: - 扩展管理（设置 ▸ 扩展 标签页）
    // 查询内核已配置的 MCP 服务器,返回结构化数据供 ExtensionsSettingsTab 渲染。
    // 非 AppServerBridge 默认抛 unsupported。
    /// 列出已配置的 MCP 服务器及其连接状态（mcpServerStatus/list），返回结构化数据。
    func listExtensionsMcpServers() async throws -> [[String: Any]]
}

extension AgentBridge {
    /// 默认：无多模态能力的桥（Echo/测试）拼接文本、丢弃图片，退回纯文本路径。
    func steer(inputItems: [AgentInputItem]) async throws { throw SteerRefusal.notSteerable }
    func reply(inputItems: [AgentInputItem]) -> AsyncStream<AgentEvent> {
        let text = inputItems.compactMap { item -> String? in
            if case .text(let t) = item { return t }
            return nil
        }.joined(separator: "\n")
        return reply(to: text)
    }

    func reset() {}
    func setPermissionMode(_ mode: PermissionMode) {}
    func interrupt() {}
    func resumeThread(id: String) async throws {}
    /// 无内核进程要起的桥（Echo/测试）：后台恢复退化为同步 resume，等待即空转。
    func beginResume(id: String) { Task { try? await resumeThread(id: id) } }
    func awaitResume() async throws {}
    func setPlanMode(_ on: Bool) {}
    func setEffort(_ effort: String) {}

    func rollbackTurns(_ count: Int) async throws { throw AgentBridgeError.unsupported }

    func compactThread() async throws -> AsyncStream<CompactionEvent> {
        throw AgentBridgeError.unsupported
    }
    @discardableResult func forkThread() async throws -> (sourceID: String, rollout: URL)? { throw AgentBridgeError.unsupported }
    func wrapupFork(of thread: String, title: String) -> AgentBridge? { nil }
    func endProcess() {}
    func renameThread(_ name: String) async throws { throw AgentBridgeError.unsupported }
    func setGoal(_ objective: String) async throws { throw AgentBridgeError.unsupported }
    func clearGoal() async throws { throw AgentBridgeError.unsupported }
    func currentGoal() async throws -> String? { throw AgentBridgeError.unsupported }
    func setMemoryMode(enabled: Bool) async throws { throw AgentBridgeError.unsupported }
    func syncMemoryModeState(enabled: Bool) {}
    func listMcpTools() async throws -> String { throw AgentBridgeError.unsupported }
    func listExtensionsMcpServers() async throws -> [[String: Any]] { throw AgentBridgeError.unsupported }
}

/// Placeholder until the real kernel is wired in: echoes the prompt back,
/// streamed character-by-character so the UI's streaming path is exercised.
struct EchoAgentBridge: AgentBridge {
    func steer(inputItems: [AgentInputItem]) async throws {}   // 桩:插话一律接受,正在流的回声继续
    func setMemoryMode(enabled: Bool) async throws {}          // 桩:无痕与 /memories 切换直接接受
    func reply(to message: String) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                let reply = "已收到：「\(message)」\n\n内核接入后，这里会是真实的 agent 流式回复。"
                for character in reply {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    continuation.yield(.token(String(character)))
                }
                continuation.yield(.done)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
