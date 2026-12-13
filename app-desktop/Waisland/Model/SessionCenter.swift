import Foundation
import Combine
import AppKit

/// 界面要响应的会话事件。岛据此展开/收起;主窗口常显,默认不响应。
enum SurfaceAttention {
    case approval    // 本会话的审批卡
    case card        // 问答卡,以及后台工作、工单、本地确认转来的卡
    case steer       // 回答中插话已被内核接受
    case turnDone    // 一轮结束
    case failure     // 压缩失败等需要看一眼的收尾
    case note        // 落了一条系统提示
}

/// 全局会话中心:全部会话(主会话、侧聊、工单)、各自的内核桥、定时任务、主会话通知、空闲回收与审批路由。
/// 界面(岛、主窗口)各持一个 `SurfaceState` 选中其中一条;token 流只写各会话自己的 transcript,不经这里。
@MainActor
final class SessionCenter: ObservableObject {

    /// 侧聊并发上限(主会话与休眠的不占)。设置 ▸ 通用 ▸ 并发 可调 1–5;
    /// 0 = 未注册默认值的环境(单测进程不跑 registerDefaults)→ 兜底 3。
    static var maxParallelSessions: Int {
        let raw = UserDefaults.standard.integer(forKey: SettingsKeys.maxParallelSessions)
        return raw == 0 ? 3 : min(5, max(1, raw))
    }

    /// 等主会话空闲再投递的岛内通知(后台工作回执、知识库通知等),仅 `+Sessions` 扩展写。
    var pendingMainNotices: [String] = []
    /// 只需要主会话的模型知道、不起轮的通知(见 `postToMainContext`)。
    var pendingMainContext: [String] = []
    /// 在跑的与排队的侧聊收尾整理(后台分身,一次跑一条)。仅 `+SidechatMemory` 写。
    var runningWrapup: SidechatWrapup?
    var queuedWrapups: [SidechatWrapup] = []
    /// 正在跑的定时任务:任务 id → 这次运行的会话(开跑时记,收尾时清)。仅 `+Jobs` 写。
    @Published var jobRuns: [String: ChatSession] = [:]
    /// 主窗口的确认弹窗(由 AppDelegate 接上)。关会话前有后台命令在跑时用它问一句。
    var requestConfirm: ((ConfirmRequest) -> Void)?
    /// 回合结束时还有后台命令的任务运行:先不收会话,等命令跑完、报告那一轮结束再收(任务 id → 已交出的话与期限)
    var deferredJobRuns: [String: (job: ScheduledJob, told: [String], deadline: Date)] = [:]
    /// 待投给主会话的知识库通知,以提案 id 为键:没投出去前同一条投稿的新状态原地替换。仅 `+Wiki` 写。
    /// `contextOnly` = 只是「已收下」:模型知道就行,不起轮。
    var pendingWikiNotices: [(id: String, line: String, lookup: Bool, contextOnly: Bool)] = []
    /// 待投给主会话的观察信号(研判判了 briefed 的),同 id 原地替换。仅 `+Signals` 写。
    var pendingSignals: [ObservationSignal] = []
    /// 主会话为它开了口、还在等用户接话的信号:30 分钟内有用户发言记 answered,否则 unanswered。
    var signalAwaitingReply: (id: String, at: Date)?

    /// 全部活动会话,第 0 位永远是主会话。增删后各界面重挂自己的转发。
    @Published var chatSessions: [ChatSession] {
        didSet { for surface in surfaces { surface.sessionsDidChange() } }
    }
    /// 可用技能 slug 缓存:发送时把整词标成 `$slug`,输入框据此画 chip。
    @Published var skillSlugs: Set<String> = []

    /// computer-use 互斥闸:虚拟光标、目标窗口与共享指示器是全局的,同一时刻只允许一个会话用 computer。
    /// 内核每个 computer 动作前来申请(见 `claimComputerLease`),turn 结束/中止时释放(weak:会话关闭自动置空)。
    private(set) weak var computerLeaseHolder: ChatSession?

    /// 各会话转到后台的命令,右侧「后台任务」面板的数据
    let backgroundTasks = BackgroundTaskStore()

    private let botClusterOverride: BotCluster?
    /// 工单的进程与登记表;快照与测试注入临时目录的实例,不读用户的登记表。
    var botCluster: BotCluster { botClusterOverride ?? .shared }

    private struct WeakSurface { weak var surface: SurfaceState? }
    private var surfaceRefs: [WeakSurface] = []
    /// 岛:没有聚焦的主窗口时,「用户正看着的会话」以它的选中项为准。
    private(set) weak var primarySurface: SurfaceState?
    /// 打开主窗口并弹出设置(nil 停在上次的分区),由主窗口注册。
    var presentSettings: ((SettingsSection?) -> Void)?
    /// 打开主窗口,由 AppDelegate 注册。
    var presentMainWindow: (() -> Void)?
    /// 侧聊首轮标题生成器；默认走后台摘要模型，测试可注入替身避免真实联网。
    var titleGenerator: (@Sendable (String) async -> String?)? = nil
    /// 科研会话状态仓库索引与生命周期钩子（测试可注入目录与桥替身）。
    var researchStores: [String: ResearchRunStore] = [:]
    var researchRootOverride: URL?
    var researchAgentFactory: ((String) -> AgentBridge)?
    var onResearchSessionCreated: ((ChatSession) -> Void)?
    var onResearchSessionClosed: ((String) -> Void)?

    init(botCluster: BotCluster? = nil) {
        botClusterOverride = botCluster
        var restoredPermission: PermissionMode = .auto
        if let raw = UserDefaults.standard.string(forKey: SettingsKeys.permission),
           let saved = PermissionMode(rawValue: raw) {
            restoredPermission = saved
        }
        // 第 0 位永远是主会话:固定线程、永不回收;侧聊从第 1 位起。
        chatSessions = [ChatSession(role: .main, agent: EchoAgentBridge(), permissionMode: restoredPermission)]
        skillSlugs = Set(SkillStore.usable().map(\.slug))
    }

    // MARK: - 界面

    var surfaces: [SurfaceState] { surfaceRefs.compactMap(\.surface) }

    func register(_ surface: SurfaceState, primary: Bool) {
        surfaceRefs.removeAll { $0.surface == nil || $0.surface === surface }
        surfaceRefs.append(WeakSurface(surface: surface))
        if primary { primarySurface = surface }
    }

    /// 开着且选中这条会话的界面。
    func viewers(of chat: ChatSession) -> [SurfaceState] {
        surfaces.filter { $0.selects(chat) }
    }

    /// 有界面选中它:未读、提示音、系统通知与休眠保护都按这个口径算「前台」。
    func isForeground(_ chat: ChatSession) -> Bool {
        surfaces.contains { $0.selects(chat) }
    }

    /// 用户此刻看得见它(岛展开或主窗口开着):侧聊收尾整理等用户离开再跑。
    func isOnScreen(_ chat: ChatSession) -> Bool {
        surfaces.contains { $0.shows(chat) }
    }

    /// 聚焦中的非岛界面(主窗口是 key 时)。
    private var focusedSurface: SurfaceState? {
        surfaces.first { $0.isFocused && $0 !== primarySurface }
    }

    /// 通知界面响应会话事件。聚焦的主窗口正看着这条会话时岛不弹出,免得抢走输入焦点。
    func attend(_ chat: ChatSession, _ event: SurfaceAttention) {
        var targets = viewers(of: chat)
        if targets.contains(where: { $0.isFocused && $0 !== primarySurface }) {
            targets.removeAll { $0 === primarySurface }
        }
        for surface in targets { surface.attend(event) }
    }

    /// 「用户正看着的会话」:聚焦的主窗口优先,其次岛,都没有时是主会话。工单的卡挂到这里。
    var attentionChat: ChatSession {
        focusedSurface?.selectedChat ?? primarySurface?.selectedChat ?? mainChat
    }

    /// 不属于某个界面操作的系统提示(恢复失败、切上游失败等):落到用户正看着的界面上。
    func noteSystem(_ text: String) {
        if let surface = focusedSurface ?? primarySurface {
            surface.noteSystem(text)
        } else {
            mainChat.transcript.append(ChatMessage(role: .assistant, text: text))
        }
    }

    /// 后台刷新「可用技能 slug」缓存。时机 = 展开岛 / 「/」面板打开:不逐键扫盘,发送路径也不同步扫盘。
    func refreshSkillSlugs() {
        Task.detached(priority: .utility) { [weak self] in
            let slugs = Set(SkillStore.usable().map(\.slug))
            guard let self else { return }
            await MainActor.run {
                if self.skillSlugs != slugs { self.skillSlugs = slugs }
            }
        }
    }

    // MARK: - 内核配置

    /// 某个会话当前该用的 bridge 配置：设置页那份（Key/代理/指令文件等）叠上**本会话**
    /// 自己的模型姿态——这样别的会话切模型/协议不会串到它头上。
    func sessionConfig(for chat: ChatSession) -> AppServerBridge.Config {
        if chat.role == .research {
            return AppServerBridge.Config.researchDefault(posture: chat.posture)
        }
        var cfg = AppServerBridge.Config.devDefault()
        cfg.apply(chat.posture)
        return cfg
    }

    /// 应用新的 Provider/model 配置：重启该会话的 app-server，并在新进程中恢复其 thread。
    /// transcript、草稿与附件均保留；没有活动 thread 时仅更新配置，下一轮再正常创建。
    /// 姿态由调用方先写进会话:主会话的同时回写设置页模板,侧聊的记在自己线程名下(`SessionPostures`)。
    func applyAgentSettings(to chat: ChatSession) {
        guard !chat.isReconfiguring else { return }
        if chat.isBusy { cancel(chat) }
        chat.activity = nil
        chat.dismissCards(.processRestarting)

        guard let bridge = chat.agent as? AppServerBridge else {
            // 占位/测试 bridge 没有可恢复的服务端线程；换成真实 bridge，但仍保留 UI 会话内容。
            chat.agent = AppServerBridge(config: sessionConfig(for: chat))
            bindBackground(chat)
            return
        }

        let newConfig = sessionConfig(for: chat)
        chat.isReconfiguring = true
        chat.reconfigurationTask = Task { [weak self, chat, bridge] in
            do {
                try await bridge.reconfigure(with: newConfig)
                chat.isReconfiguring = false
                chat.reconfigurationTask = nil
                self?.continueAfterSettle(chat)
            } catch {
                chat.isReconfiguring = false
                chat.reconfigurationTask = nil
                self?.noteSystem("⚠️ 切换 Provider/model 失败：\(String(describing: error))")
            }
        }
    }

    /// 重建所有空闲会话（主会话、侧聊与活动工单 bot）的内核以使进程级运行开关即时生效。
    func reconfigureIdleSessions() {
        let targets = chatSessions + Array(botCluster.chats.values)
        for chat in targets where !chat.isBusy && !chat.isReconfiguring && chat.agent is AppServerBridge {
            applyAgentSettings(to: chat)
        }
    }

    // MARK: - 发送

    /// 一条用户消息 → 发给内核的输入项。文本里的「已可用技能 slug」整词标记成 `$slug`(内核
    /// collect_explicit_skill_mentions 认作显式点名 → 注入该技能全文 + 触发归因钩子);附件路径
    /// 并进文本供工具使用,图片同时作为图片输入(内核转 base64,纯文本模型按 input_modalities 剔掉;
    /// 只给路径时模型抄丢一个字符就打不开图)。
    func agentPayload(text: String, attached: [Attachment]) -> (input: [AgentInputItem], imagePaths: [String], filePaths: [String]) {
        let imagePaths = attached.filter(\.isImage).map(\.url.path)
        let filePaths = attached.filter { !$0.isImage }.map(\.url.path)
        let agentText = ([Self.markSkillMentions(text, slugs: skillSlugs)] + attached.map(\.url.path))
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return ([.text(agentText)] + imagePaths.map { .localImage(path: $0) }, imagePaths, filePaths)
    }

    /// 回答中发送:默认 `turn/steer` 插进当前轮(内核下一次模型请求前并入,轮尾也会补一次请求);
    /// 等审批/提问、通知轮、内核拒绝时排到本轮之后。轮刚好结束(没活动轮)就直接当新一轮发。
    func sendWhileBusy(text: String, attached: [Attachment], on chat: ChatSession) {
        let queued = QueuedInput(text: text, attachments: attached)
        let steerable = chat.pendingApproval == nil && chat.pendingUserInput == nil
            && !chat.noticeTurn && !chat.isReconfiguring && chat.isBusy
        guard steerable else {
            enqueue(queued, on: chat)
            return
        }
        let payload = agentPayload(text: text, attached: attached)
        Task { @MainActor in
            do {
                try await chat.agent.steer(inputItems: payload.input)
                guard chat.isBusy else { throw SteerRefusal.noActiveTurn }   // 刚好结束:当新一轮发
                let agentText: String = { if case .text(let t) = payload.input[0] { return t } else { return text } }()
                registerSteer(chat, agentText: agentText, text: text, attached: attached,
                              imagePaths: payload.imagePaths, filePaths: payload.filePaths)
            } catch SteerRefusal.noActiveTurn where chat.isIdle {
                runAgentTurn(on: chat, userBubble: text, agentInput: payload.input,
                             imagePaths: payload.imagePaths, filePaths: payload.filePaths)
            } catch {
                enqueue(queued, on: chat)
            }
        }
    }

    /// 插话被内核接受:立刻落用户气泡与占位回复(用户要看到自己说了什么),流式目标先不切——
    /// 内核在下一次模型请求前才吸走插话,之前到的 item/completed 仍属上一段正文,切早了会串进新气泡。
    /// 再来一条插话时只在占位前插用户气泡:内核把攒着的插话并进同一次请求,一个回复就对。
    func registerSteer(_ chat: ChatSession, agentText: String, text: String, attached: [Attachment],
                       imagePaths: [String], filePaths: [String]) {
        let user = ChatMessage(role: .user, text: text, imagePaths: imagePaths, filePaths: filePaths)
        if let placeholder = chat.steerReplyID {
            chat.transcript.insert(user, before: placeholder)
        } else {
            let current = chat.transcript.streamingReplyID.flatMap { id in chat.messages.first { $0.id == id } }
            // 占位要显示「思考中…」:它只会被 applySteer 接成流式回复,或被 requeueUnappliedSteers 撤掉
            let reply = ChatMessage(role: .assistant, text: "", feedbackIntent: text, isStreaming: true,
                                    threadID: current?.threadID, turnID: current?.turnID)
            chat.transcript.append(contentsOf: [user, reply])
            chat.steerReplyID = reply.id
        }
        chat.pendingSteers.append(PendingSteer(userMessageID: user.id, agentText: agentText, text: text, attachments: attached))
        attend(chat, .steer)
    }

    /// 内核回显了一条用户输入:认出是哪条插话就销掉;第一条被吸走的插话把占位回复交出来当流式目标。
    /// 本轮首条输入(没有待吸走的插话,或文本对不上)不动。
    func applySteer(_ chat: ChatSession, echoedText: String) -> UUID? {
        let key = echoedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idx = chat.pendingSteers.firstIndex(where: {
            $0.agentText.trimmingCharacters(in: .whitespacesAndNewlines) == key
        }) else { return nil }
        chat.pendingSteers.remove(at: idx)
        defer { chat.steerReplyID = nil }
        return chat.steerReplyID
    }

    /// 轮结束/被停时仍没被吸走的插话:撤掉它们的气泡与占位,按原顺序排到队首,下一轮照常发,不丢。
    func requeueUnappliedSteers(_ chat: ChatSession) {
        guard !chat.pendingSteers.isEmpty || chat.steerReplyID != nil else { return }
        var ids = chat.pendingSteers.map(\.userMessageID)
        if let placeholder = chat.steerReplyID { ids.append(placeholder) }
        chat.transcript.remove(ids: ids)
        chat.queuedInputs.insert(contentsOf: chat.pendingSteers.map { QueuedInput(text: $0.text, attachments: $0.attachments) }, at: 0)
        chat.pendingSteers = []
        chat.steerReplyID = nil
    }

    /// 用户排一条到本轮之后。用户又发话了,被停止留下的排队条随之恢复自动发送。
    private func enqueue(_ input: QueuedInput, on chat: ChatSession) {
        chat.queuedInputs.append(input)
        chat.queueParked = false
        if chat.isIdle { dispatchQueuedInput(chat) }
    }

    /// 会话歇下来之后接着做什么(回复、手动压缩、切上游结束后共用):先发用户排队的消息;
    /// 没有的话主会话再跑岛自己攒着的通知。返回是否发出了排队消息。
    @discardableResult
    func continueAfterSettle(_ chat: ChatSession, islandWork: Bool = true) -> Bool {
        if chat.role == .main, finishPendingMainRotation() { return true }
        if dispatchQueuedInput(chat) { return true }
        if islandWork, chat.role == .main { flushMainNotices() }
        return false
    }

    /// 轮结束后把排队的消息按顺序起轮:一次一条,下一条等这轮结束。被停止留下的排队条不自动发。
    @discardableResult
    func dispatchQueuedInput(_ chat: ChatSession) -> Bool {
        guard chat.isIdle, !chat.queuedInputs.isEmpty, !chat.queueParked else { return false }
        let next = chat.queuedInputs.removeFirst()
        let payload = agentPayload(text: next.text, attached: next.attachments)
        runAgentTurn(on: chat, userBubble: next.text, agentInput: payload.input,
                     imagePaths: payload.imagePaths, filePaths: payload.filePaths)
        return true
    }

    func removeQueued(_ item: QueuedInput, from chat: ChatSession) {
        chat.queuedInputs.removeAll { $0.id == item.id }
    }

    // MARK: - 音效与通知

    /// 会话事件音效：前台照常；后台会话受「声音 ▸ 后台会话提示音」总闸（默认开）。
    /// 同类音效 50ms 去重在 SoundPlayer 内做（两个会话同刻完成只响一声）。
    func playSessionSound(_ effect: SoundPlayer.Effect, for chat: ChatSession) {
        if !isForeground(chat),
           !UserDefaults.standard.bool(forKey: SettingsKeys.soundBackgroundSessions) { return }
        SoundPlayer.shared.play(effect)
    }

    /// 通知标题里的会话名：多会话并行时才带（「查竞品」已完成），单会话保持「WAI 已完成」。
    func notifySessionTitle(for chat: ChatSession) -> String? {
        chatSessions.count > 1 ? chat.displayTitle : nil
    }

    // MARK: - 文本工具

    /// 把文本里出现的「已可用技能 slug」整词前缀 `$`(内核 mention 语法),使内核显式注入该技能
    /// 全文 + 触发归因钩子。整词判定 = 前后都不是 mention-name 字符([A-Za-z0-9_-]),且未已带 `$`;
    /// 长 slug 先匹配避免子串误伤;无可用技能或无命中则原样返回。只在 submit 时作用于发给模型的串。
    static func markSkillMentions(_ text: String, slugs allSlugs: Set<String>) -> String {
        let slugs = Set(allSlugs.filter { $0.count >= 3 })
        guard !slugs.isEmpty else { return text }
        // 整词:前面不是 mention-name 字符或 `$`/`@`,后面不是 mention-name 字符。
        let pattern = "(?<![A-Za-z0-9_$@-])[A-Za-z0-9_-]+(?![A-Za-z0-9_-])"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let matches = re.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var result = ""
        var last = text.startIndex
        for m in matches {
            guard let r = Range(m.range, in: text) else { continue }
            result += text[last..<r.lowerBound]
            let word = String(text[r])
            if slugs.contains(word) { result += "$" }   // 命中可用技能 → 标记成 $slug
            result += word
            last = r.upperBound
        }
        result += text[last...]
        return result
    }

    /// 主会话的固定线程 id 写回设置:下次启动直接 resume 这条线程。
    static func persistMainThreadID(_ id: String) {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: SettingsKeys.mainThreadID) != id {
            defaults.set(id, forKey: SettingsKeys.mainThreadID)
        }
    }

    // MARK: - 停止

    /// 停止指定会话的在飞 turn。
    func cancel(_ chat: ChatSession) {
        chat.turnGeneration &+= 1    // 先让旧 turn 尾部清理失效，再取消任务和共享缓冲
        requeueUnappliedSteers(chat) // 没被吸走的插话回排队条(停止不自动发,用户接管了)
        let stoppedReplyID = chat.transcript.streamingReplyID
        if let replyID = stoppedReplyID {
            // 代际已翻,streamTask 尾部的收敛不会再跑;不在此收敛则树里留永转的圈。
            finalizeSteps(chat, replyID)
            chat.transcript.finishStreamingReply(id: replyID)
        }
        chat.agent.interrupt()       // abort the server-side turn so background actions stop
        chat.streamTask?.cancel()
        chat.streamTask = nil
        chat.chunkFlushTask?.cancel()
        chat.chunkFlushTask = nil
        chat.pendingChunk = ""       // 丢弃未冲刷的流式缓冲,防延迟冲刷把旧文本写进下一轮气泡
        if let compactionMessageID = chat.compactionMessageID {
            chat.transcript.updateMessage(id: compactionMessageID) { message in
                message.compactionEvent = .failed("已停止")
                return true
            }
            chat.compactionMessageID = nil
        }
        if chat.activity == "压缩中…" { chat.activity = nil }
        let wasBusy = chat.isBusy
        let ended = chat.endTurn()
        releaseComputerLease(endedBy: chat)   // 中止 → 立刻收起虚拟光标 + 释放互斥闸
        chat.dismissCards(.turnStopped)   // 本轮的审批卡、问答卡随轮作废;寄放的卡不代答
        chat.queueParked = !chat.queuedInputs.isEmpty
        if chat.role == .bot {
            let text = chat.messages.last(where: { $0.role == .assistant })?.text ?? ""
            botTurnDidEnd(chat, reply: text, outcome: .aborted)
        }
        if wasBusy, chat.role == .research, chat.backgroundCommands.isEmpty {
            _ = try? chat.researchStore?.markTurnInterrupted(reason: "回合已手动停止")
        }
        // 还没出字就停:不留空气泡。放在作废卡片与工单回调之后,它们还要读这条回复。
        if let stoppedReplyID {
            // 通知轮还没给用户看过什么:连同步骤一起撤
            if chat.messages.first(where: { $0.id == stoppedReplyID })?.pendingNotice == true {
                chat.transcript.remove(ids: [stoppedReplyID])
            } else {
                dropEmptyReply(chat, stoppedReplyID)
            }
        }
        ended.completion?(ChatSession.TurnText(), nil)   // 代际已翻,流尾不会再跑:被停的这一轮在此收尾,回调不带进下一轮
    }

    /// 申请 computer-use 闸:没人持有、本会话已持有、或持有者那一轮已结束 → 登记本会话并放行(返回 nil);
    /// 别的会话还在跑着这一轮 → 不动闸,返回持有者。内核每个 computer 动作前经 `/overlay/cursor`
    /// 的 lease 请求来问,只拦 computer 本身,同会话的其它工具不受影响。
    @discardableResult
    func claimComputerLease(_ chat: ChatSession) -> ChatSession? {
        if let holder = computerLeaseHolder, holder !== chat, holder.isBusy { return holder }
        computerLeaseHolder = chat
        return nil
    }

    /// 该会话的 turn 结束/中止：若它持有 computer-use 闸则释放并收起虚拟光标；
    /// 别的会话正在操作屏幕时不动全局光标叠层（那是它的）。
    func releaseComputerLease(endedBy chat: ChatSession) {
        if computerLeaseHolder == nil || computerLeaseHolder === chat {
            computerLeaseHolder = nil
            AgentCursorOverlay.shared.hide()
        }
    }

    /// 在会话中创建或更新压缩分割线；自动压缩插到本轮助手回复前，保持阅读顺序。
    func renderCompaction(_ event: CompactionEvent, in chat: ChatSession, before replyID: UUID? = nil) {
        let messageID: UUID
        if let currentID = chat.compactionMessageID {
            messageID = currentID
        } else {
            let message = ChatMessage(role: .assistant, text: "", compactionEvent: event)
            messageID = message.id
            chat.compactionMessageID = messageID
            if let replyID {
                chat.transcript.insert(message, before: replyID)
            } else {
                chat.transcript.append(message)
            }
        }

        chat.transcript.updateMessage(id: messageID) { message in
            guard message.compactionEvent != event else { return false }
            message.compactionEvent = event
            return true
        }

        switch event {
        case .started:
            chat.activity = "压缩中…"
        case .completed:
            if chat.activity == "压缩中…" { chat.activity = nil }
            chat.compactionMessageID = nil
        case .failed:
            if chat.activity == "压缩中…" { chat.activity = nil }
            chat.compactionMessageID = nil
            attend(chat, .failure)
        }
    }
}
