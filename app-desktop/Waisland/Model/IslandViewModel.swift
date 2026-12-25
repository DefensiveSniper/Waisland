import Foundation
import Combine
import AppKit

/// 会话中途通过 `/memories` 切换记忆生成时插入对话流的分界线语义。
enum MemoryBoundaryEvent: Equatable, Sendable {
    case disabled
    case enabled
}

/// One turn in the conversation transcript.
final class ChatMessage: ObservableObject, Identifiable, Equatable {
    enum Role { case user, assistant }
    let id: UUID
    let role: Role
    @Published var text: String
    /// Absolute paths of images shown inline (generated pictures, or attached images).
    @Published var imagePaths: [String]
    /// Absolute paths of non-image attachments the user sent, shown as file chips.
    @Published var filePaths: [String]
    /// 仅当前 turn 的真实回复为 true；行自身观察该值，不再让整个消息列表刷新。
    @Published var isStreaming: Bool
    /// 非空时该条记录渲染为上下文压缩分割线，而不是普通聊天气泡。
    @Published var compactionEvent: CompactionEvent?
    /// 非空时该条记录渲染为记忆开关分界线（如 `/memories` 关闭后续记忆）。
    @Published var memoryBoundary: MemoryBoundaryEvent?
    /// 发送于无痕/关闭记忆态下的用户气泡，展示冷银虚线微框。
    var isPrivateMessage = false
    /// 本条回复的处理过程(工具类步骤,事件顺序,同 id 覆盖更新);流式期间实时增长。
    /// resume 重建的历史消息由 SessionStore 从 rollout response_item 还原同一份数据。
    @Published var steps: [AgentStep]
    /// 文本水位:正文每次增长时记下当时的 steps.count。`steps[水位...]` 即「当前 circle、
    /// 说明文字尚未出现」的活动步骤 —— 处理中的单行轮换只显示这一批,文字一出即清空。
    @Published var stepsTextMark: Int
    /// 已封板的正文段(agentMessage item 完成时的权威全文,按完成顺序)。
    /// 渲染契约:`text` == sealedSegments.joined("\n\n") + [分隔 + 流式尾巴]。
    /// 多段轮次据此把每段固化成独立块、缓存渲染;正在写的段仍从 `text` 尾部流式。
    @Published var sealedSegments: [String]
    /// circle 边界:第 i 段封板时的 `steps.count`,与 sealedSegments 平行同长。
    /// 第 i 批步骤 = `steps[marks[i-1]..<marks[i]]`(i=0 从 0 起),即「段 i 之前跑的那批」。
    @Published var segmentStepMarks: [Int]
    /// 该助手回复对应的用户原文；nil 表示系统提示或孤立助手消息，不显示反馈按钮。
    /// `.some("")` 表示附件-only 的有效用户轮次，仍保留反馈语义。
    let feedbackIntent: String?
    /// 这一轮里答过的询问卡 / 审批卡,按 `segment` 内联在正文段之间
    @Published var receipts: [CardReceipt] = []
    /// 这一轮报错了:回复末尾的报错卡(不进正文,不随会话记录重建)
    @Published var turnError: TurnFailure?
    /// 通知尚未发言时，会话区只展示可展开的执行步骤。
    @Published var pendingNotice = false
    /// 报错卡上点重试时原样再发的输入;不参与渲染与比较
    var retryInput: TurnRetryInput?
    /// 长的用户消息收成摘要卡后是否展开(只是界面状态,不落盘、不参与比较)
    @Published var userExpanded = false
    /// 这条消息出现的时刻:用户消息是发出的时刻,回复是这一轮开始的时刻。
    /// nil = 不计时间,时间分隔跳过它。
    let createdAt: Date?
    /// 回复结束的时刻(这一轮跑完或被停下);用户消息与还在写的回复为 nil
    @Published var finishedAt: Date?
    /// 本条回复所属的内核线程与轮次;👍/👎 据此精确归属。实时轮在内核受理后填入,resume 从 rollout 还原。
    var threadID: String?
    var turnID: String?
    /// 内核已把这一轮的用户输入记进历史(收到过回显)。报错卡重试据此决定要不要先撤一轮。
    var inputRecorded = false
    /// 「当前 circle」的活动步骤;流式中且非空 ⇒ 气泡里显示处理中单行。
    var liveSteps: ArraySlice<AgentStep> { steps[min(stepsTextMark, steps.count)...] }

    /// 各批的右边界,单调不减且钳在 `steps` 内 —— 水位越界/倒序(理论不可达)不越界崩。
    /// 分批与末批共用这一份,否则末批会拿原始水位算出重叠区间。
    private var batchBounds: [Int] {
        var bounds: [Int] = []
        var lower = 0
        for mark in segmentStepMarks.prefix(sealedSegments.count) {
            lower = min(max(mark, lower), steps.count)
            bounds.append(lower)
        }
        return bounds
    }

    /// 按 circle 切出的步骤批,与 `sealedSegments` 一一对应(第 i 批排在段 i 之前)。
    var stepBatches: [ArraySlice<AgentStep>] {
        var batches: [ArraySlice<AgentStep>] = []
        var lower = 0
        for upper in batchBounds {
            batches.append(steps[lower..<upper])
            lower = upper
        }
        return batches
    }

    /// 末段封板之后新起的那批(尾巴段的步骤);turn 收尾后它就是最后一个车道。
    var trailingBatch: ArraySlice<AgentStep> { steps[(batchBounds.last ?? 0)...] }

    /// 封板段之后仍在流式的尾巴;前缀对不上时整条正文兜底 ——
    /// 渲染层据此退回单块显示,宁可少分段也不错切正文。
    var streamingTail: String {
        guard !sealedSegments.isEmpty else { return text }
        let prefix = sealedSegments.joined(separator: "\n\n")
        guard text.hasPrefix(prefix) else { return text }
        var tail = String(text.dropFirst(prefix.count))
        if tail.hasPrefix("\n\n") { tail.removeFirst(2) }
        return tail
    }

    /// 渲染层能否按段分块:封板序列必须是合并正文的前缀(见 streamingTail 的兜底)。
    var segmentsAligned: Bool {
        sealedSegments.isEmpty || text.hasPrefix(sealedSegments.joined(separator: "\n\n"))
    }

    init(id: UUID = UUID(), role: Role, text: String,
         imagePaths: [String] = [], filePaths: [String] = [],
         feedbackIntent: String? = nil, isStreaming: Bool = false,
         compactionEvent: CompactionEvent? = nil,
         memoryBoundary: MemoryBoundaryEvent? = nil,
         isPrivateMessage: Bool = false,
         steps: [AgentStep] = [],
         sealedSegments: [String] = [], segmentStepMarks: [Int] = [],
         threadID: String? = nil, turnID: String? = nil,
         createdAt: Date? = Date(), finishedAt: Date? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.finishedAt = finishedAt
        self.role = role
        self.text = text
        self.imagePaths = imagePaths
        self.filePaths = filePaths
        self.feedbackIntent = feedbackIntent
        self.threadID = threadID
        self.turnID = turnID
        self.isStreaming = isStreaming
        self.compactionEvent = compactionEvent
        self.memoryBoundary = memoryBoundary
        self.isPrivateMessage = isPrivateMessage
        self.steps = steps
        self.stepsTextMark = steps.count
        self.sealedSegments = sealedSegments
        self.segmentStepMarks = segmentStepMarks
    }

    static func == (lhs: ChatMessage, rhs: ChatMessage) -> Bool {
        lhs.id == rhs.id
            && lhs.role == rhs.role
            && lhs.text == rhs.text
            && lhs.imagePaths == rhs.imagePaths
            && lhs.filePaths == rhs.filePaths
            && lhs.feedbackIntent == rhs.feedbackIntent
            && lhs.isStreaming == rhs.isStreaming
            && lhs.compactionEvent == rhs.compactionEvent
            && lhs.memoryBoundary == rhs.memoryBoundary
            && lhs.isPrivateMessage == rhs.isPrivateMessage
            && lhs.steps == rhs.steps
            && lhs.stepsTextMark == rhs.stepsTextMark
            && lhs.sealedSegments == rhs.sealedSegments
            && lhs.segmentStepMarks == rhs.segmentStepMarks
            && lhs.receipts == rhs.receipts
            && lhs.turnError == rhs.turnError
            && lhs.createdAt == rhs.createdAt
            && lhs.finishedAt == rhs.finishedAt
    }
}

/// A file/image staged in the composer before sending (shown as a chip/thumbnail).
struct Attachment: Identifiable, Equatable {
    struct Batch: Equatable {
        let id = UUID()
        var frontmostApp: String?
    }

    let id = UUID()
    let url: URL
    /// 本次粘贴新生成的文件(不是用户自己的文件):发送前被移除就随手删掉。
    var isFreshPaste = false
    var batch: Batch?
    var isImage: Bool { Attachment.isImage(url) }

    static func isImage(_ url: URL) -> Bool {
        !url.hasDirectoryPath && ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp"]
            .contains(url.pathExtension.lowercased())
    }
}

/// 岛的界面状态:折叠/展开、刘海尺寸、悬停与自动收起。会话归 `SessionCenter`,
/// 选中项、输入与浮层在 `SurfaceState`;岛是中心的首要界面(工单的卡默认挂到它选中的会话上)。
@MainActor
final class IslandViewModel: SurfaceState {
    enum Mode {
        case collapsed   // the small top pill
        case expanded    // the composer (grows taller while answering)
    }

    @Published var mode: Mode = .collapsed

    /// Notch geometry (read once at launch) — views lay content into the wings
    /// beside the notch since its center is a dead, camera-occluded region.
    let notchHeight: CGFloat
    let notchWidth: CGFloat

    private var autoCollapseTask: Task<Void, Never>?
    private var hovering = false        // mouse over the expanded island → don't auto-collapse

    /// 岛选中的会话(即 `selectedChat`)。
    var activeChat: ChatSession {
        get { selectedChat }
        set { selectedChat = newValue }
    }

    /// 展开态顶栏高度（公式见 IslandGeometry.titleBarHeight）：窗口控制器与
    /// ExpandedView 都读这一个值，视图占用与窗口预留的高度永远一致。
    var titleBarHeight: CGFloat { IslandGeometry.titleBarHeight(notchHeight: notchHeight) }

    /// 展开态是否显示会话条：开关开 + 确实有多个会话（或正看着一张工单）。窗口高度公式同源读取。
    var showsSessionStrip: Bool {
        (chatSessions.count > 1 || activeChat.role == .bot)
            && UserDefaults.standard.bool(forKey: SettingsKeys.sessionStripEnabled)
    }

    /// 单独使用岛(测试、离屏渲染、无界面冒烟)时自带一个会话中心。
    convenience init() {
        self.init(center: SessionCenter())
    }

    init(center: SessionCenter) {
        let screen = NSScreen.main
        notchHeight = screen?.notchHeight ?? 38
        notchWidth = screen?.notchWidth ?? 0
        super.init(center: center, primary: true)
    }

    // MARK: - 界面钩子

    override func shows(_ chat: ChatSession) -> Bool {
        activeChat === chat && mode == .expanded
    }

    override var composerIsLive: Bool { mode == .expanded }
    override var isIslandSurface: Bool { true }

    override func attend(_ event: SurfaceAttention) {
        switch event {
        case .approval:
            expand()
        case .card, .steer:
            cancelAutoCollapse()
            expand()
        case .turnDone:
            expand()                    // pop open to show the result…
            scheduleAutoCollapse()      // …then tuck away after 5s
        case .failure:
            reveal()
        case .note:
            reveal()
            scheduleAutoCollapse()
        }
    }

    /// 卡片放行后主动收束:人已经拍完板，剩下的活在后台跑，岛没必要继续占屏。
    /// 紧接着又来一张卡、或输入框里有草稿时不收(否则收起又立刻弹开 / 打断打字)。
    override func tuckAwayAfterCardResolved() {
        guard mode == .expanded, input.isEmpty, selectedChat.phase != .awaitingUser else { return }
        cancelAutoCollapse()
        collapse()
    }

    override func dismissComposer() { collapse() }

    override func acceptsPaste(keyWindow: NSWindow?) -> Bool {
        keyWindow is IslandPanel && mode == .expanded
    }

    // MARK: - Mode

    override func expand() {
        mode = .expanded
        center.refreshSkillSlugs()   // 展开即后台刷一次技能缓存(chip 高亮 + $mention 标记共用)
    }

    override func reveal() {
        if mode != .expanded { expand() }
    }

    override func collapse() {
        mode = .collapsed     // set first so the window-sizing sink lands on the collapsed size
        slashClose()          // 收起即关「/」面板，避免状态残留到下次展开
        closeSessionPicker()  // 同理关掉会话选择器
        silenceVoice()
        // 会话与草稿都保留:再展开时恢复;草稿只在 submit() 与 newConversation() 时清空。
    }

    func toggle() { mode == .expanded ? collapse() : expand() }

    // MARK: - Auto show/hide around a turn

    /// Keep the island open while the mouse is over it; resume the countdown when it leaves.
    func setHovering(_ value: Bool) {
        hovering = value
        if value {
            cancelAutoCollapse()
        } else if mode == .expanded, restsForAutoCollapse, !messages.isEmpty {
            scheduleAutoCollapse()
        }
    }

    /// 收起转场开始时直接清掉 hover，不走“鼠标离开后重新安排自动收起”的常规分支。
    /// 该调用发生在 `@Published mode` 的 willSet sink 内，必须避免读取仍为 expanded 的旧值。
    func resetHoveringForCollapse() {
        hovering = false
    }

    /// 选中的会话歇着才自动收起:在跑、或挂着审批卡/问答卡等用户时,岛留着。
    private var restsForAutoCollapse: Bool {
        switch selectedChat.phase {
        case .running, .awaitingUser: return false
        case .reconfiguring, .dormant, .idle: return true
        }
    }

    /// After a turn finishes we pop the island open to show the result, then tuck it
    /// back to the notch bar after a few seconds (unless the user is hovering/typing).
    override func scheduleAutoCollapse() {
        let raw = UserDefaults.standard.integer(forKey: SettingsKeys.autoCollapseSeconds)
        let seconds = Double(raw > 0 ? raw : 5)   // 用户在 通用 → 显隐 选择的停留时长
        autoCollapseTask?.cancel()
        autoCollapseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if self.mode == .expanded, self.restsForAutoCollapse, !self.hovering, self.input.isEmpty {
                self.collapse()
            }
        }
    }

    override func cancelAutoCollapse() { autoCollapseTask?.cancel(); autoCollapseTask = nil }

    // MARK: - 设置

    /// 设置在主窗口的弹窗里:岛先收起让位,再交给会话中心打开主窗口。
    override func openSettings(section: SettingsSection? = nil) {
        cancelAutoCollapse()
        collapse()
        super.openSettings(section: section)
    }
}
