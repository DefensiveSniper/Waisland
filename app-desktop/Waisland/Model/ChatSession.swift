import Foundation
import Combine

/// 会话状态点（跑动/等用户/完成未读/空闲）。断线态属后续生命周期，届时扩展。
/// Hashable：状态点视图用 `.id(state)` 在状态切换时重建动画。
enum SessionDotState: Hashable {
    case running      // 蓝·呼吸
    case waiting      // 橙·慢闪(等确认/回答)
    case unreadDone   // 绿·实心(后台完成未看)
    case idle         // 灰·常态
    case dormant      // 空心灰·侧聊休眠(进程已停,chip 留着,点即 resume)
}

/// 会话此刻所处的唯一阶段,由存储字段归约。状态点、状态文案、工单状态、侧聊状态都从它映射。
/// 字段同时成立时取靠前的:等用户 > 切换上游 > 在跑 > 休眠 > 空闲。
enum SessionPhase: Equatable {
    case awaitingUser     // 挂着审批卡或问答卡
    case reconfiguring    // 换 Provider/model,内核重启中
    case running          // 一轮在跑(含手动压缩)
    case dormant          // 进程已停,线程 id 留着
    case idle
}

/// 会话角色:主会话唯一且常驻,是所有主动消息的归宿;侧聊是用户按话题分出的独立线程;
/// bot 是执行一张工单的会话,不上会话条,在侧边栏与任务卡上以工单的名义出现;
/// job 是定时任务一次运行的短命会话,跑完即收,只在首页运行卡片上出现。
enum SessionRole {
    case main, side, bot, job, research

    /// 传给内核的角色名(`WAI_ISLAND_LANE`),决定挂哪些岛内工具。
    var lane: String {
        switch self {
        case .main: return "main"
        case .side: return "side"
        case .bot: return "bot"
        case .job: return "job"
        case .research: return "research"
        }
    }
}

/// 一个并行会话的全部会话作用域状态（多会话并行的基本单元，规划见 docs/done/multi-session-plan.md）。
///
/// 设计约束：
/// - **每会话一个 bridge 实例（各自 wai-app-server 子进程）**——bridge 的单线程假设在
///   per-instance 语义下天然成立，故障隔离（一个进程死只断一个会话），内核零改动。
/// - 本类是**纯状态容器**：流式事件循环、音效/通知/展开等带全局副作用的逻辑由
///   `SessionCenter` 驱动（它知道哪些界面选中了谁）；这里只持有被驱动的状态。
/// - 每个界面（`SurfaceState`）只全量转发自己选中会话的 objectWillChange，
///   其余会话的 @Published 更新不触发该界面重算。
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    let id = UUID()
    let role: SessionRole

    /// 会话独立的消息存储——视图观察它而非 ViewModel，长列表不因无关状态重算。
    let transcript = TranscriptStore()

    /// 该会话的内核桥（正常是独立子进程的 AppServerBridge；测试/占位用 Echo）。
    /// 新 bridge 必须立刻继承本会话的权限/计划姿态，否则 UI 显示与实际执行不一致。
    var agent: AgentBridge {
        didSet {
            (agent as? AppServerBridge)?.setSessionKey(id.uuidString, lane: role.lane)
            agent.setPermissionMode(permissionMode)
            agent.setPlanMode(planMode)
            agent.setEffort(posture.effort)
            agent.syncMemoryModeState(enabled: memoryEnabled)
        }
    }

    @Published var isBusy = false
    /// 细粒度活动状态（读取文件… / 操作屏幕…），来自流事件 `.status`。
    @Published var activity: String?
    /// Provider/model 重配置进行中（该会话的 app-server 正在重启并恢复线程）。
    @Published var isReconfiguring = false
    /// 换了一张卡就重新铺开，不沿用上一张的收起态。
    @Published var pendingApproval: ApprovalRequest? {
        didSet {
            if oldValue?.id != pendingApproval?.id { pendingApprovalMinimized = false }
        }
    }
    /// 审批卡收起态：收起后只剩底部细条（裁决按钮仍在条上），把被卡片压住的上下文露出来。
    @Published var pendingApprovalMinimized = false
    /// 同上：换了一张卡就重新铺开，不沿用上一张的收起态。
    @Published var pendingUserInput: UserInputRequest? {
        didSet {
            if let old = oldValue, old.id != pendingUserInput?.id {
                pendingUserInputMinimized = false
            }
        }
    }
    /// 问答卡收起态：收起后让出会话区（窗口高度公式据此回落），卡片只剩底部细条。
    @Published var pendingUserInputMinimized = false
    /// 权限姿态与计划模式都是会话作用域：各会话的 bridge 独立持有一份。
    @Published var permissionMode: PermissionMode {
        didSet { agent.setPermissionMode(permissionMode) }
    }
    @Published var planMode = false {
        didSet { agent.setPlanMode(planMode) }
    }
    /// 模型姿态（模型 / 强度 / 协议）同为会话作用域：岛上切换只作用于本会话。
    /// 强度改了即推给 bridge（下一轮生效）；模型/协议要重启内核，由 `applyAgentSettings` 驱动。
    @Published var posture: ModelPosture {
        didSet { if posture.effort != oldValue.effort { agent.setEffort(posture.effort) } }
    }
    /// 后台期间有新完成/待确认而用户未看：切回该会话即清零（会话条/胶囊点位的数据源）。
    @Published var unread = false
    /// `/rename` 设置的正式名或首轮自动生成的标题（未命名时退回首条用户消息预览）。
    @Published var customTitle: String?
    /// 侧聊首轮并行生成标题的在途任务；手动改名或关闭会话时取消。
    var titleTask: Task<Void, Never>?
    /// 本会话是否已触发过首轮自动标题生成（重试或后续轮次不再重复触发）。
    var autoTitleAttempted = false
    /// 用户显式命名后锁定，阻止在途自动标题覆盖。
    var titleLockedByUser = false
    /// 标题早于 `.turnStarted` 产生时暂存，待拿到 threadID 后同步落盘。
    var pendingThreadTitleSync: String?
    /// `.turnStarted` 汇报的线程 id（供标题同步与测试替身使用）。
    var startedThreadID: String?
    /// 侧聊休眠:子进程已掐、线程 id 留在 `dormantThreadID`,chip 仍在会话条上。
    @Published var isDormant = false
    var dormantThreadID: String?
    /// 本轮是岛发起的通知轮:正文不上屏,模型调 tell_user 才对用户开口。随 `beginTurn` 登记;
    /// 用户插话被吸走、或后台命令报告注入了这一轮,余下部分转成普通轮(置 false)。
    var noticeTurn = false
    /// 上一请求的上下文占用与模型窗口(来自 thread/tokenUsage/updated)。
    var contextTokens = 0
    var contextWindow: Int?
    /// 主会话刚换了新线程:会话区留着旧线程的记录,下一轮新开线程是预期内的,不提示「没接上原会话线程」。
    var expectsNewThread = false
    /// 主会话收尾轮跑完、还没换线程:这一轮歇下来时先换线程投交接,排队的用户消息落到新线程上。
    var pendingRotation: (thread: String, handoff: String)?
    /// 侧聊已经收尾整理到第几个用户轮(见 SessionCenter+SidechatMemory);用户轮数超过它才需要再整理。
    var wrappedUserTurns = 0
    /// 上次收尾整理没跑成:到这个时间之前不再自动重试。
    var wrapupRetryAt: Date?
    /// 本轮结束时回调一次(定时任务记录结果用),带这一轮的文字与报错(没出错为 nil)。随 `beginTurn` 登记,由 `endTurn` 交还。
    private(set) var turnCompletion: TurnCompletion?
    typealias TurnCompletion = (_ text: TurnText, _ error: String?) -> Void

    /// 一轮结束时交给回调的文字。
    struct TurnText: Equatable {
        /// 全部正文(通知轮里它从不上屏)
        var body = ""
        /// 这一轮 tell_user 交出的话,按顺序
        var told: [String] = []
        /// 最后一段正文(主会话收尾轮的交接写在这里)
        var lastSegment = ""
        /// tell_user 的话合成一段
        var toldText: String { told.joined(separator: "\n\n") }
    }

    // ── 后台工作(本线程派出的子智能体)──
    /// 每个子智能体的运行状态,按派出顺序。会话区那一步、任务卡、详情窗都读它。
    @Published var subagents: [SubagentRecord] = []
    /// 还在后台跑的命令(步骤 id)。有它们时会话不休眠、主会话不换线程、会话列表显示在跑。
    @Published var backgroundCommands: Set<String> = []
    /// 输入框顶部任务卡上列出的子智能体(线程 id);空 = 卡片不显示。
    @Published var dockedSubagents: [String] = []
    /// 全部结束后自动收起卡片的计时。
    var dockHideTask: Task<Void, Never>?
    var backgroundTask: Task<Void, Never>?
    /// 子线程审批排队:一次只弹一张卡,裁决后再弹下一张。
    var queuedApprovals: [ApprovalRequest] = []
    var queuedUserInputs: [UserInputRequest] = []
    /// 回答中发来、排在本轮之后的消息:输入框上方成条显示,点回输入框改、✕ 撤。
    @Published var queuedInputs: [QueuedInput] = []
    /// 排队条是被「停止」留下的:用户接管了,岛自己的静默轮结束时不代发,等用户再发或起新一轮。
    var queueParked = false
    /// 内核已接受、还没吸走的插话(按发送顺序);轮结束仍没吸走的回到排队条,不丢。
    var pendingSteers: [PendingSteer] = []
    /// 插话后新建的占位回复:内核吸走插话那一刻才成为流式目标。
    var steerReplyID: UUID?
    /// 内核记进历史、还没挂到回复上的后台命令结束报告(计划模式下内核不起轮):下一条回复顶部留起因行。
    var pendingExecReports: [ExecReport] = []

    // ── composer 草稿（切走时保存、切回时恢复；选中会话的实时值在界面的 SurfaceState 上）──
    var draftInput = ""
    var draftAttachments: [Attachment] = []
    var draftComposerExtraHeight: CGFloat = 0

    // ── 流式机制（由 SessionCenter+Turn 读写）──
    var streamTask: Task<Void, Never>?
    var reconfigurationTask: Task<Void, Never>?
    var turnGeneration: UInt64 = 0
    var compactionMessageID: UUID?
    var pendingChunk = ""
    var chunkFlushTask: Task<Void, Never>?
    @Published var memoryEnabled = true

    /// 最近一次用户交互/回复完成时间——并发上限满时按此挑最久未动的空闲会话回收。
    var lastActivityAt = Date()
    /// 本轮最近一次收到内核事件(正文、步骤、思考都算)的时间:工单的「10 分钟没动静」看它。
    var lastItemAt = Date()
    /// bot 所属工单的 id(`t-3f9a2c`);其他角色为 nil。
    var ticketID: String?
    /// 科研会话绑定的独立运行 ID 与实时状态仓库。
    @Published var researchRunID: String?
    var researchStore: ResearchRunStore? {
        didSet { bindResearchStore() }
    }
    private var researchBoardCancellable: AnyCancellable?

    init(role: SessionRole = .side, agent: AgentBridge, permissionMode: PermissionMode,
         planMode: Bool = false, posture: ModelPosture = .template(),
         researchRunID: String? = nil, researchStore: ResearchRunStore? = nil) {
        self.role = role
        self.agent = agent
        self.permissionMode = permissionMode
        self.planMode = planMode
        self.posture = posture
        self.researchRunID = researchRunID
        self.researchStore = researchStore
        self.memoryEnabled = (role != .research)
        (agent as? AppServerBridge)?.setSessionKey(id.uuidString, lane: role.lane)
        agent.setPermissionMode(permissionMode)
        agent.setPlanMode(planMode)
        agent.setEffort(posture.effort)
        agent.syncMemoryModeState(enabled: memoryEnabled)
        bindResearchStore()
    }

    /// 转发看板快照变更，确保后台科研会话的阶段短标与状态点实时刷新侧边栏。
    private func bindResearchStore() {
        researchBoardCancellable?.cancel()
        researchBoardCancellable = researchStore?.$board
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// 该会话绑定的 wai 线程 id（首轮 turn 后才有；重配置期间取待恢复的那条）——
    /// 通知跳转 / 恢复历史会话去重都靠它命中活动会话。
    var threadID: String? { (agent as? AppServerBridge)?.currentThreadID ?? dormantThreadID }

    var messages: [ChatMessage] {
        get { transcript.messages }
        set { transcript.replace(with: newValue) }
    }

    /// 生命周期的唯一归约点:新增状态先加 `SessionPhase` 的 case,各处映射随编译器补齐。
    var phase: SessionPhase {
        if pendingApproval != nil || pendingUserInput != nil { return .awaitingUser }
        if isReconfiguring { return .reconfiguring }
        if isBusy { return .running }
        if isDormant { return .dormant }
        return .idle
    }

    /// 空闲 = 没在跑、没在重配置、也没有挂着等用户处理的卡片（可安全回收/替换）。
    var isIdle: Bool {
        switch phase {
        case .idle, .dormant: return true
        case .awaitingUser, .reconfiguring, .running: return false
        }
    }

    /// 从没用过的空会话：一条消息没发、草稿也空。切走时静默丢弃，
    /// 否则「新会话」chip 会在会话条上堆积（草稿只在内存，有草稿就不算空）。
    /// 还有子智能体在跑:进程不能掐。
    var hasRunningBackgroundWork: Bool {
        subagents.contains { $0.state.isActive }
            || !backgroundCommands.isEmpty
            || (role == .research && !isDormant && (researchStore?.hasActiveBackgroundWorkers ?? false))
    }

    func subagent(_ thread: String) -> SubagentRecord? {
        subagents.first { $0.id == thread }
    }

    /// 可休眠:空闲且没有后台工作在跑。
    var canHibernate: Bool { isIdle && !hasRunningBackgroundWork && queuedInputs.isEmpty }

    var isUnused: Bool {
        role == .side && isIdle && transcript.messages.isEmpty && draftInput.isEmpty && draftAttachments.isEmpty
    }

    /// 会话条 chip / 胶囊点列共用的状态归约（色与动效规范见 docs/mockups/multi-session.html）。
    /// 优先级：等用户 > 在跑 > 完成未读 > 空闲——「等你确认」比「还在跑」更需要被看见。
    var dotState: SessionDotState {
        switch phase {
        case .awaitingUser: return .waiting
        case .reconfiguring, .running: return .running
        case .dormant: return unread ? .unreadDone : .dormant
        case .idle:
            if !backgroundCommands.isEmpty { return .running }
            if role == .research, let store = researchStore {
                if store.board.status == .running, store.hasActiveBackgroundWorkers {
                    return .running
                }
                return unread ? .unreadDone : .idle
            }
            return unread ? .unreadDone : .idle
        }
    }

    /// 科研会话的阶段短标（S0/S1/S2/GO），非科研会话为 nil。
    var researchStageTag: String? {
        guard role == .research else { return nil }
        guard let board = researchStore?.board else { return ResearchStageID.stage0.shortTag }
        if board.currentStage == .completed || board.status == .completed
            || board.validationSummary?.isGo == true {
            return "GO"
        }
        return board.currentStage.shortTag
    }

    /// chip 标题：`/rename` 正式名 > 首条用户消息前 24 字 > 「新会话」。
    /// 不补「…」:放不下由各处 Text 单行截断,数据里带省略号会被当成标题本身。
    var displayTitle: String {
        if role == .main { return "主会话" }
        if role == .bot, let customTitle, !customTitle.isEmpty { return "工单「\(customTitle)」" }
        if role == .job, let customTitle, !customTitle.isEmpty { return "定时任务「\(customTitle)」" }
        if role == .research {
            if let customTitle, !customTitle.isEmpty { return customTitle }
            if let dir = researchStore?.board.direction.trimmingCharacters(in: .whitespacesAndNewlines),
               !dir.isEmpty {
                return String(dir.prefix(28))
            }
            return "新科研会话"
        }
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let first = transcript.messages.first(where: { $0.role == .user })?.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !first.isEmpty {
            return String(first.prefix(24))
        }
        return memoryEnabled ? "新会话" : "无痕会话"
    }

    // MARK: - 一轮的开与收

    /// 开一轮(回复与手动压缩共用):代际 +1、置忙,登记是不是通知轮与收尾回调;返回本轮代际。
    @discardableResult
    func beginTurn(notice: Bool = false, completion: TurnCompletion? = nil) -> UInt64 {
        turnGeneration &+= 1
        isBusy = true
        noticeTurn = notice
        turnCompletion = completion
        return turnGeneration
    }

    /// 收一轮(完成、中止、流断共用):回到不忙,一次性交还本轮登记的东西,不留给下一轮。
    /// 重复调用得到空值,回调因此只会被执行一次。
    @discardableResult
    func endTurn() -> (wasNotice: Bool, completion: TurnCompletion?) {
        let ended = (wasNotice: noticeTurn, completion: turnCompletion)
        isBusy = false
        noticeTurn = false
        turnCompletion = nil
        return ended
    }

    /// 记录用户显式命名并取消在途自动标题；尚未建线程的 `/side 话题` 可置 `needsThreadSync`。
    func setManualTitle(_ name: String, needsThreadSync: Bool = false) {
        titleLockedByUser = true
        titleTask?.cancel()
        titleTask = nil
        pendingThreadTitleSync = needsThreadSync ? name : nil
        customTitle = name
        if role == .research {
            _ = try? researchStore?.updateSessionMeta { $0.customTitle = name }
        }
    }

    /// 关闭会话：停流、停子进程。线程 rollout 在磁盘上，之后随时可从会话列表恢复。
    func shutdown() {
        stopLocalWork()
        (agent as? AppServerBridge)?.shutdown()
    }

    /// 只关子进程的 stdin 写端就返回，内核开始自行退出；调用方拿 token 去 `awaitShutdown`。
    /// 退出 app 时多个会话先各自 begin、再统一 await，总耗时按最慢的一个算而非累加。
    func beginShutdown() -> AppServerBridge.ShutdownToken? {
        stopLocalWork()
        return (agent as? AppServerBridge)?.beginShutdown()
    }

    private func stopLocalWork() {
        researchBoardCancellable?.cancel(); researchBoardCancellable = nil
        researchStore?.stopWatching()
        backgroundTask?.cancel(); backgroundTask = nil
        titleTask?.cancel(); titleTask = nil
        queuedInputs = []
        queueParked = false
        streamTask?.cancel(); streamTask = nil
        chunkFlushTask?.cancel(); chunkFlushTask = nil
        reconfigurationTask?.cancel(); reconfigurationTask = nil
        dismissCards(.sessionClosing)
    }

    // MARK: - 卡片槽(一次只挂一张,其余排队)

    /// 槽空就上槽并返回 true(调用方据此响铃、通知、展开),否则排到队尾。
    @discardableResult
    func present(_ card: ApprovalRequest) -> Bool {
        guard pendingApproval != nil else { pendingApproval = card; return true }
        queuedApprovals.append(card)
        return false
    }

    @discardableResult
    func present(_ card: UserInputRequest) -> Bool {
        guard pendingUserInput != nil else { pendingUserInput = card; return true }
        queuedUserInputs.append(card)
        return false
    }

    /// 撤下槽里的卡(应答由调用方先做),排队的下一张补上。
    func advanceApproval() {
        pendingApproval = queuedApprovals.isEmpty ? nil : queuedApprovals.removeFirst()
    }

    func advanceUserInput() {
        pendingUserInput = queuedUserInputs.isEmpty ? nil : queuedUserInputs.removeFirst()
    }

    /// 按 id 撤卡(别处已答、超时):在槽里就补下一张,在队里就移出。
    func withdrawApproval(_ id: UUID) {
        queuedApprovals.removeAll { $0.id == id }
        if pendingApproval?.id == id { advanceApproval() }
    }

    func withdrawUserInput(_ id: UUID) {
        queuedUserInputs.removeAll { $0.id == id }
        if pendingUserInput?.id == id { advanceUserInput() }
    }

    /// 卡片随什么一起作废:本轮被停、进程重启(子智能体随之中断)、会话关闭。
    enum CardDismissal { case turnStopped, processRestarting, sessionClosing }

    /// 把随之作废的卡回绝并撤下;别的会话寄放的卡不代答,会话还在就留着补位。
    func dismissCards(_ reason: CardDismissal) {
        let ends: (CardOwner) -> Bool = { [id] owner in
            switch owner {
            case .turn: return true
            case .subagent: return reason != .turnStopped
            case .session(let owner): return owner == id
            }
        }
        let approvals = [pendingApproval].compactMap { $0 } + queuedApprovals
        let inputs = [pendingUserInput].compactMap { $0 } + queuedUserInputs
        for card in approvals where ends(card.owner) {
            card.respond(approve: false)
            MobileBridgeHub.shared.settleApproval(card.id, approved: false, settledBy: "dismissed")
        }
        for card in inputs where ends(card.owner) {
            card.respond([:])
            MobileBridgeHub.shared.settleUserInput(card.id)
        }
        queuedApprovals = reason == .sessionClosing ? [] : approvals.filter { !ends($0.owner) }
        queuedUserInputs = reason == .sessionClosing ? [] : inputs.filter { !ends($0.owner) }
        advanceApproval()
        advanceUserInput()
    }
}

/// 内核已接受的一条插话:`agentText` 用来认内核回显的 userMessage item,其余用于撤回排队。
struct PendingSteer {
    let userMessageID: UUID
    let agentText: String
    let text: String
    let attachments: [Attachment]
}

/// 排在本轮之后的一条用户消息(文字 + 已暂存的附件)。
struct QueuedInput: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var attachments: [Attachment]
}
