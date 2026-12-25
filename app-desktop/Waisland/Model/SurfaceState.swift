import Foundation
import Combine
import AppKit
import CEFBridge

/// 一个界面(岛或主窗口)自己的状态:选中的会话、输入草稿、附件、浮层与语音输入;会话本身归 `SessionCenter`。
/// 只全量转发选中会话的变化,其余会话只在状态点/标题变化时转发,后台 token 流不让本界面重算。
@MainActor
class SurfaceState: ObservableObject {
    let center: SessionCenter

    /// 本界面选中的会话:composer、transcript、状态文案、审批卡都绑定它。仅 `switchTo` 与关闭回退写。
    @Published var selectedChat: ChatSession {
        didSet { bindSessionForwarding() }
    }

    @Published var input: String = ""
    @Published var replyQuotes: [ReplyQuote] = []
    var hasMessage: Bool {
        !replyQuotes.isEmpty || !attachments.isEmpty || !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Files/images staged in the composer (shown as thumbnails), sent on submit.
    @Published var attachments: [Attachment] = []
    /// Slash 面板与 `/resume` 会话选择器共享一个互斥状态，切换时不会经过无覆盖层的中间态。
    @Published var composerOverlay: ComposerOverlay = .none
    /// `/resume` 选择器的数据（磁盘历史会话）。
    @Published var sessions: [SessionSummary] = []
    @Published var sessionsLoading = false
    /// 输入框因换行而超出单行的额外高度（点）。岛据此把窗口纵向增高。
    @Published var composerExtraHeight: CGFloat = 0
    /// 「/」面板当前过滤后的候选项（命令在前、skills 在后）与高亮下标。
    @Published var slashItems: [SlashItem] = []
    @Published var slashSelection = 0
    /// 面板开启时定格的「已采纳 skills」快照——避免每次按键都重新扫盘。
    var slashSkills: [LearnedSkill] = []

    /// 界面开着(主窗口关闭后为 false,不再算「用户正看着」)。岛恒为 true。
    var isOpen = true
    /// 界面正持有键盘焦点(主窗口是 key)。岛不置位,它的弹出由这一位让路。
    var isFocused = false
    /// 本界面所在的窗口:粘贴附件只在它是 key 时接手。
    weak var hostWindow: NSWindow?

    /// On-device voice loop (speech-to-text in, text-to-speech out).
    let voice = VoiceController()
    /// 开始听写时输入框里已有的文字;识别结果续在它后面，避免语音覆盖已打的内容。
    private var voiceInputPrefix = ""
    /// 「按住说话」的意图位：长按起麦置位、松手清零，用来作废授权期间松手的那次起麦。
    private var voiceHoldWanted = false

    private var sessionForwarding: AnyCancellable?
    private var centerForwarding: AnyCancellable?

    init(center: SessionCenter, primary: Bool = false) {
        self.center = center
        selectedChat = center.mainChat
        center.register(self, primary: primary)
        // 语音只做「输入法」:识别结果实时写进输入框，与打字同形——不自动发送、不朗读回复。
        voice.onPartial = { [weak self] partial in
            guard let self else { return }
            self.input = self.voiceInputPrefix + partial
        }
        voice.onTranscript = { [weak self] text in
            guard let self else { return }
            self.input = self.voiceInputPrefix + text
        }
        // 会话列表、技能缓存等全局状态变化:界面跟着重算。
        centerForwarding = center.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
        bindSessionForwarding()
    }

    /// 会话增删后由中心调用:重挂转发。
    func sessionsDidChange() { bindSessionForwarding() }

    /// 选中会话全量转发;其余会话只在「会话条/侧边栏看得见的东西」(状态点、标题)变化时转发。
    /// 选中会话短暂不在数组内（关闭/回收过渡帧）也纳入合并。
    private func bindSessionForwarding() {
        var sources = center.chatSessions
        if !sources.contains(where: { $0 === selectedChat }) { sources.append(selectedChat) }
        let front = selectedChat
        let foreground = front.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
        var seen: [UUID: String] = [:]
        for chat in sources where chat !== front { seen[chat.id] = Self.stripSignature(chat) }
        // objectWillChange 在变更之前发出:下一拍再比对签名,读到的才是新值。
        let background = Publishers.MergeMany(
            sources.filter { $0 !== front }.map { chat in chat.objectWillChange.map { chat } }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] chat in
            let signature = Self.stripSignature(chat)
            guard seen[chat.id] != signature else { return }
            seen[chat.id] = signature
            self?.objectWillChange.send()
        }
        sessionForwarding = AnyCancellable {
            foreground.cancel()
            background.cancel()
        }
    }

    /// 非选中会话在界面上可见的那部分状态(会话条 chip / 侧边栏行 / 胶囊状态点)。
    private static func stripSignature(_ chat: ChatSession) -> String {
        "\(chat.dotState)|\(chat.isBusy)|\(chat.isDormant)|\(chat.displayTitle)|\(chat.researchStageTag ?? "")"
    }

    // MARK: - 界面钩子(岛覆盖;主窗口常显,默认空操作)

    /// 本界面开着且选中这条会话。
    func selects(_ chat: ChatSession) -> Bool { isOpen && selectedChat === chat }
    /// 用户此刻看得见这条会话。
    func shows(_ chat: ChatSession) -> Bool { selects(chat) }
    /// 输入框可编辑(岛只在展开态)。
    var composerIsLive: Bool { true }
    /// 是否为灵动岛界面；决定「/」候选面板是否包含仅岛侧展示的指令。
    var isIslandSurface: Bool { false }
    /// 响应会话事件(卡片、轮次结束等)。
    func attend(_ event: SurfaceAttention) {}
    func expand() {}
    /// 收起态时展开;已展开不重复触发。
    func reveal() {}
    func collapse() {}
    func scheduleAutoCollapse() {}
    func cancelAutoCollapse() {}
    /// 卡片放行后的收束(岛:人拍完板,剩下的活在后台跑,岛让位)。
    func tuckAwayAfterCardResolved() {}
    /// Esc:岛收起;主窗口只关浮层。
    func dismissComposer() {
        slashClose()
        closeSessionPicker()
    }
    /// 粘贴的图片/文件是否该由本界面的输入框接手。焦点在网页里时不接,⌘V 归网页。
    func acceptsPaste(keyWindow: NSWindow?) -> Bool {
        guard let keyWindow, keyWindow === hostWindow, composerIsLive else { return false }
        return !Self.webPageHasFocus(in: keyWindow)
    }

    private static func webPageHasFocus(in window: NSWindow) -> Bool {
        var view = window.firstResponder as? NSView
        while let current = view {
            if current is WAICEFHostView { return true }
            view = current.superview
        }
        return false
    }

    func openSettings(section: SettingsSection? = nil) {
        center.presentSettings?(section)
    }

    // MARK: - 选中会话状态转发

    var isBusy: Bool {
        get { selectedChat.isBusy }
        set { selectedChat.isBusy = newValue }
    }
    var activity: String? {
        get { selectedChat.activity }
        set { selectedChat.activity = newValue }
    }
    /// Provider/model 配置切换期间为 true：该会话的 app-server 正在重启并恢复原线程，
    /// 输入与控制操作暂时停用，避免恢复完成前误触发 `thread/start` 创建新会话。
    var isReconfiguringAgent: Bool { selectedChat.isReconfiguring }
    /// 会话使用独立观察对象，避免输入、语音、技能等无关状态让长列表整体重算。
    var transcript: TranscriptStore { selectedChat.transcript }
    var messages: [ChatMessage] {
        get { selectedChat.messages }
        set { selectedChat.messages = newValue }
    }
    /// Permission posture (Ask / Auto / Bypass) —— 会话作用域，写入即推给该会话的 bridge。
    var permissionMode: PermissionMode {
        get { selectedChat.permissionMode }
        set { selectedChat.permissionMode = newValue }
    }
    var planMode: Bool {
        get { selectedChat.planMode }
        set { selectedChat.planMode = newValue }
    }
    /// 选中会话的模型姿态——三个下拉的数据源，写入走 `selectModel` / `selectEffort` / `selectWire`。
    var posture: ModelPosture { selectedChat.posture }
    var pendingApproval: ApprovalRequest? {
        get { selectedChat.pendingApproval }
        set { selectedChat.pendingApproval = newValue }
    }
    var approvalMinimized: Bool {
        get { selectedChat.pendingApprovalMinimized }
        set { selectedChat.pendingApprovalMinimized = newValue }
    }
    var pendingUserInput: UserInputRequest? {
        get { selectedChat.pendingUserInput }
        set { selectedChat.pendingUserInput = newValue }
    }
    var userInputMinimized: Bool {
        get { selectedChat.pendingUserInputMinimized }
        set { selectedChat.pendingUserInputMinimized = newValue }
    }
    /// 选中会话的内核桥;换桥后重新订阅它的子线程事件。
    var agent: AgentBridge {
        get { selectedChat.agent }
        set {
            selectedChat.agent = newValue
            center.bindBackground(selectedChat)
        }
    }
    var skillSlugs: Set<String> {
        get { center.skillSlugs }
        set { center.skillSlugs = newValue }
    }

    /// `/resume` 岛内会话选择器是否开启。
    var sessionPickerOpen: Bool { composerOverlay == .sessionPicker }
    /// Slash 面板是否开启。
    var slashOpen: Bool { composerOverlay == .slash }

    /// 输入区上方是否存在需要预留固定高度的覆盖内容(浮层、展开的问答卡与审批卡)。
    var hasComposerOverlay: Bool {
        composerOverlay.isPresented
            || (pendingUserInput != nil && !userInputMinimized)
            || (pendingApproval != nil && !approvalMinimized)
    }

    /// 状态文案。等用户回答/授权时 turn 虽仍 busy，但要明确区分于「在回复」。
    var statusLabel: String {
        switch selectedChat.phase {
        case .awaitingUser: return pendingUserInput != nil ? "等你回答…" : "等你确认…"
        case .reconfiguring: return "切换上游…"
        case .running: return activity ?? "思考中…"
        case .dormant: return "Wai for you"
        case .idle:
            if !ThemeStore.shared.active.isDefault,
               let greeting = ThemeStore.shared.active.clampedIdleGreeting {
                return greeting
            }
            return "Wai for you"
        }
    }

    // MARK: - Permission

    func setPermission(_ newMode: PermissionMode) {
        guard !isReconfiguringAgent else { return }
        guard newMode != permissionMode else { return }
        permissionMode = newMode           // 会话 didSet 推给 bridge（下一轮 turn 带姿态覆盖，不动线程）
        // 主会话的权限档就是新侧聊、工单的模板；侧聊的只记在自己线程名下
        if selectedChat.role == .main {
            UserDefaults.standard.set(newMode.rawValue, forKey: SettingsKeys.permission)
        } else {
            SessionPostures.save(selectedChat)
        }
        if newMode == .bypass {
            // Full control uses the `computer` tool — make sure we can drive input + screen.
            MacPermissions.requestComputerControl()
        }
    }

    // MARK: - Approvals (Ask tier)

    /// 卡挂在会话上:任一界面答了,别的界面随之消失。
    func resolveApproval(approve: Bool) {
        guard let card = pendingApproval else { return }
        center.resolveCard(card, approve: approve)
        if pendingApproval != nil { return }   // 排着队的下一张补上了:不收岛
        // 允许 = turn 接着跑，岛让位;拒绝 = 中止整轮，留在展开态给用户看收尾。
        if approve { tuckAwayAfterCardResolved() }
    }

    /// 审批卡快捷键：⌘⏎ 允许、⌘. 拒绝（Esc 已被「收起岛」占用，且拒绝=中止整轮，误触代价大）。
    func handleApprovalShortcut(_ event: NSEvent) -> Bool {
        guard pendingApproval != nil,
              event.modifierFlags.contains(.command),
              event.modifierFlags.intersection([.shift, .option, .control]).isEmpty
        else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {          // Return / 小键盘 Enter
            resolveApproval(approve: true)
            return true
        }
        if event.charactersIgnoringModifiers == "." {
            resolveApproval(approve: false)
            return true
        }
        return false
    }

    /// 提交对 request_user_input 问题的回答（问题 id → 答案数组）。回传后挂起的 turn 继续。
    func resolveUserInput(_ answers: [String: [String]]) {
        guard let card = pendingUserInput else { return }
        center.resolveCard(card, answers: answers)
        if pendingUserInput != nil { return }   // 排着队的下一张补上了:不收岛
        tuckAwayAfterCardResolved()
    }

    // MARK: - Voice

    /// 麦克风开关。只在输入框可编辑时执行——岛收起态下语音无处落字，不该悄悄录音。
    func toggleVoice() {
        guard !isReconfiguringAgent, composerIsLive else { return }
        voiceHoldWanted = false   // 话筒按钮接手:这次听写不再归长按管,松手不停它
        Task {
            if !voice.authorized { await voice.requestAuthorization() }
            guard voice.authorized else { return }
            // 开始听写前锁定当前输入框内容作为前缀;结束时不动，让人接着改或发送。
            if voice.state != .listening { voiceInputPrefix = input }
            voice.toggle()
        }
    }

    /// 长按 ⌥「按住说话」起麦。授权是异步的：授权还没回来就松手时，`stopVoice()` 已撤掉
    /// 意图，这里不再起麦（否则麦会在松手后才打开、且没人来关）。
    func startVoice() {
        guard !isReconfiguringAgent, composerIsLive else { return }
        voiceHoldWanted = true
        Task {
            if !voice.authorized { await voice.requestAuthorization() }
            guard voice.authorized, voiceHoldWanted, voice.state != .listening else { return }
            voiceInputPrefix = input   // 识别文字追加在已有草稿后面
            voice.startListening()
        }
    }

    /// 松手即停：只停长按起的那次听写，输入框里的识别结果留着让人改或发送。
    func stopVoice() {
        guard voiceHoldWanted else { return }
        voiceHoldWanted = false
        voice.stopListening()
    }

    /// 无条件止麦(输入框不再可用时):长按的意图一并撤掉。
    func silenceVoice() {
        voiceHoldWanted = false
        voice.stopListening()
    }

    // MARK: - 模型与上游

    /// 应用新的 Provider/model 配置到选中会话(重启它的内核并恢复线程)。
    func applyAgentSettings() {
        center.applyAgentSettings(to: selectedChat)
    }

    /// 切换 Code Mode 开关后重建所有空闲会话内核并恢复线程。
    func applyCodeModeSetting() {
        center.reconfigureIdleSessions()
    }

    /// 应用必须以新会话生效的进程级设置（当前仅网络代理）：开一条新侧聊，再用最新设置创建 bridge。
    /// 其余活动会话继续沿用旧代理，直到它们各自重建进程（罕见操作，接受）。
    func restartAgentWithNewConversation() {
        guard !isReconfiguringAgent else { return }
        newConversation()
        (agent as? AppServerBridge)?.shutdown()
        agent = AppServerBridge(config: center.sessionConfig(for: selectedChat))
        activity = nil
    }

    /// 切换对话模型：只改**选中会话**的姿态，重启该会话的内核并恢复其 thread。选中当前模型时不做任何事。
    func selectModel(_ id: String, providerID: UUID? = nil) {
        guard !isReconfiguringAgent else { return }
        let pid = providerID ?? posture.providerID
        guard id != posture.model || pid != posture.providerID else { return }
        // 推理强度跟着会话走(所有模型同一套档位)；协议由提供商定（「自动」时按模型名选），用户可再手动改。
        let wire = ModelProviderStore.provider(id: pid)?.resolvedWire(for: id) ?? WireRouting.autoWire(forModel: id)
        applyPosture(ModelPosture(model: id, effort: posture.effort,
                                  wireApi: wire, providerID: pid),
                     restartKernel: true)
    }

    /// 切换推理强度：只改选中会话，下一轮 turn/start 自动携带生效——不重启内核、不新建对话。
    func selectEffort(_ effort: String) {
        guard effort != posture.effort else { return }
        var next = posture
        next.effort = effort
        applyPosture(next, restartKernel: false)
    }

    /// 手动切换上游协议：只改选中会话，并重启该会话的内核后恢复其 thread。
    func selectWire(_ wireApi: String) {
        guard !isReconfiguringAgent else { return }
        guard wireApi != posture.wireApi else { return }
        var next = posture
        next.wireApi = wireApi
        applyPosture(next, restartKernel: true)
    }

    /// 落一个新姿态：写进选中会话（真正生效的那份）。主会话的同时写回设置页模板，新侧聊照它起步；
    /// 侧聊的只记在自己线程名下，别的会话不受影响。
    private func applyPosture(_ next: ModelPosture, restartKernel: Bool) {
        let chat = selectedChat
        chat.posture = next
        if chat.role == .main {
            let defaults = UserDefaults.standard
            defaults.set(next.model, forKey: SettingsKeys.model)
            defaults.set(next.effort, forKey: SettingsKeys.effort)
            defaults.set(next.wireApi, forKey: SettingsKeys.wireApi)
            if let pid = next.providerID {
                defaults.set(pid.uuidString, forKey: SettingsKeys.chatProviderID)
                ModelRoles.sync(defaults: defaults, chatWire: next.wireApi)
                ModelProviderStore.notify()
            }
        } else {
            SessionPostures.save(chat)
        }
        if restartKernel { applyAgentSettings() }
    }

    // MARK: - Attachments

    /// Attach document(s) (the `+` button): show them as chips/thumbnails in the composer.
    func attachDocument() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        attach(urls: panel.urls)
    }

    /// `freshPaste`:这些文件是刚为本次输入生成的(粘贴、Appshot),发送前移除即删。
    func attach(urls: [URL], freshPaste: Bool = false, batch: Attachment.Batch? = nil) {
        appendAttachments(urls.map { Attachment(url: $0, isFreshPaste: freshPaste, batch: batch) })
        reveal()
    }

    private func appendAttachments(_ items: [Attachment]) {
        var paths = Set(attachments.map { $0.url.path })
        let additions = items.filter { paths.insert($0.url.path).inserted }
        if !additions.isEmpty { attachments += additions }
    }

    /// 菜单展开期间可能切会话或撤掉附件。只移动仍在原草稿中的这一批，保留截图文件。
    func moveAttachments(_ batch: Attachment.Batch, to target: ChatSession) {
        guard target !== selectedChat, center.chatSessions.contains(where: { $0 === target }) else { return }
        let moving = attachments.filter { $0.batch == batch }
        guard !moving.isEmpty else { return }
        attachments.removeAll { $0.batch == batch }
        switchTo(target)
        appendAttachments(moving)
    }

    func removeAttachment(_ attachment: Attachment) {
        guard let index = attachments.firstIndex(where: { $0.id == attachment.id }) else { return }
        attachments.remove(at: index)
        // 粘贴出来、还没发出去就被移除的图,没有任何消息引用它,顺手删掉。
        // 只认本次粘贴生成的:从访达拖回来的旧图可能还被已发消息引用。
        if attachment.isFreshPaste {
            try? FileManager.default.removeItem(at: attachment.url)
        }
    }

    /// Pasted/dragged raw image data → save a PNG under `PastedImageStore` and attach it.
    /// PNG 编码 + 落盘放后台(Retina 全屏截图在主线程编码会卡 UI 数百毫秒),完成后回主线程入列。
    func attachPastedImage(_ image: NSImage) {
        guard let tiff = image.tiffRepresentation else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]),
                  let url = try? PastedImageStore.newPasteURL(),
                  (try? png.write(to: url)) != nil, let self else { return }
            await MainActor.run { self.attach(urls: [url], freshPaste: true) }
        }
    }

    // MARK: - Sending

    func submit() {
        // 新 bridge 尚未恢复原 thread 前禁止发送，否则 `ensureThread` 会误建新会话。
        guard !isReconfiguringAgent else { return }
        // 「/teach」或「/teach 目标」：本地起演示录制 + 弹前台胶囊，不作为消息发给模型。
        if let goal = SlashMenu.teachInvocation(in: input) {
            input = ""
            composerExtraHeight = 0
            slashClose()
            startTeach(goal: goal)
            return
        }
        if let direction = SlashMenu.researchInvocation(in: input) {
            input = ""
            composerExtraHeight = 0
            slashClose()
            startResearch(direction: direction)
            return
        }
        // 「/rename 名称」「/goal 目标」等控制指令：拦截执行 RPC，不作为消息发给模型。
        if let (action, arg) = SlashMenu.controlInvocation(in: input) {
            input = ""
            composerExtraHeight = 0
            slashClose()
            performControl(action, arg: arg)
            return
        }
        // Tab 只负责补全；原生/directive 指令必须作为完整 slash 被明确提交后才执行。
        if let spec = SlashMenu.exactCommand(in: input) {
            input = ""
            composerExtraHeight = 0
            performSubmittedSlash(spec)
            return
        }
        sendDraft()
    }

    /// 选区气泡直接提交消息，只有在主输入框提交时才解析斜杠命令。
    func sendDraft() {
        guard !isReconfiguringAgent, hasMessage, selectedChat.isIdle || selectedChat.canSteer else { return }
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let attached = replyQuotes.compactMap { $0.image.map { Attachment(url: $0, isFreshPaste: true) } } + attachments
        let text = ReplyQuote.compose(replyQuotes, body: typed)
        SoundPlayer.shared.play(.submit)   // 8-bit input-confirm blip

        input = ""
        replyQuotes = []
        composerExtraHeight = 0          // 清空输入 → 窗口回到单行基准高度
        attachments = []
        // 回答中发送:只插进当前轮;岛不收起,用户还在看它干活。
        if selectedChat.isBusy || selectedChat.isReconfiguring {
            center.sendWhileBusy(text: text, attached: attached, on: selectedChat)
            return
        }
        let payload = center.agentPayload(text: text, attached: attached)

        cancelAutoCollapse()
        collapse()             // 岛:收回刘海(显示思考中… + 睁眼)等结果
        center.runAgentTurn(on: selectedChat, userBubble: text, agentInput: payload.input,
                            imagePaths: payload.imagePaths, filePaths: payload.filePaths)
    }

    func removeQuote(id: ReplyQuote.ID) {
        guard let index = replyQuotes.firstIndex(where: { $0.id == id }) else { return }
        if let image = replyQuotes.remove(at: index).image {
            try? FileManager.default.removeItem(at: image)
        }
    }

    /// 点未送达的草稿:撤回输入框改(附件一并回到暂存区)。
    func editUnsent(_ item: UnsentInput, from chat: ChatSession) {
        chat.unsentInputs.removeAll { $0.id == item.id }
        input = input.isEmpty ? item.text : input + "\n" + item.text
        attachments += item.attachments
    }

    /// 停止选中会话的在飞 turn（停止按钮）。
    func cancel() { center.cancel(selectedChat) }

    /// 切换计划模式（/plan 与指示器胶囊共用）。仅翻转标志并推给 bridge，下一轮 turn/start 生效。
    func togglePlanMode() {
        guard !isReconfiguringAgent else { return }
        planMode.toggle()            // 会话 didSet 推给 bridge
        noteSystem(planMode
            ? "📋 已进入计划模式：接下来我会先规划、必要时征询你确认，不直接动手。"
            : "已退出计划模式，恢复正常执行。")
    }

    /// 把一条系统提示作为助手气泡落进选中会话(岛随之展开、稍后自动收起)。
    func noteSystem(_ text: String) {
        transcript.append(ChatMessage(role: .assistant, text: text))
        attend(.note)
    }

    /// 清空输入框草稿(主会话被重置时)。
    func clearComposer() {
        input = ""
        replyQuotes = []
        attachments = []
        composerExtraHeight = 0
    }

    /// 选中的会话被关掉:回到主会话并恢复它的草稿。
    func showMainAfterClose() {
        let next = center.mainChat
        input = next.draftInput
        replyQuotes = next.draftQuotes
        attachments = next.draftAttachments
        composerExtraHeight = next.draftComposerExtraHeight
        next.unread = false
        selectedChat = next
    }
}
