import Foundation

/// 「/」指令面板与控制面指令（从主文件拆出，职责=输入框斜杠交互 + thread/* 控制 RPC）。
/// 面板的存储属性（slashItems/slashSelection/slashSkills）在 `SurfaceState` 主体；这里只有行为。
@MainActor
extension SurfaceState {

    // MARK: - 「/」指令面板

    /// 输入框文本变化时调用：判定是否在敲「/」指令并刷新候选；不再匹配则关闭面板。
    func slashUpdate(for text: String) {
        guard let q = SlashMenu.query(in: text) else { slashClose(); return }
        // 面板从关到开的一刻定格一份「wai 可用 skills」快照（根目录里被原生加载的，避免逐键扫盘）。
        if !slashOpen {
            slashSkills = SkillStore.usable()
            skillSlugs = Set(slashSkills.map(\.slug))   // 同步给输入框做 chip 高亮
        }
        let items = SlashMenu.items(query: q, skills: slashSkills, includeIslandOnly: isIslandSurface)
        slashItems = items
        if !items.isEmpty {
            composerOverlay = .slash
        } else if slashOpen {
            composerOverlay = .none          // 无匹配则关闭，让「/xxx」能作为普通文本发送
        }
        if slashSelection >= items.count { slashSelection = max(0, items.count - 1) }
    }

    /// 关闭面板并复位选中态。
    func slashClose() {
        if slashOpen { composerOverlay = .none }
        slashItems = []
        slashSelection = 0
    }

    /// 上下移动高亮（夹紧到边界，不回绕）。
    func slashMove(_ delta: Int) {
        guard !slashItems.isEmpty else { return }
        slashSelection = min(max(slashSelection + delta, 0), slashItems.count - 1)
    }

    /// 输入框把导航键意图交来：返回是否已消费（见 GrowingTextView.SlashNav）。
    func slashNav(_ nav: SlashNav) -> Bool {
        guard slashOpen else { return false }
        switch nav {
        case .up:      slashMove(-1); return true
        case .down:    slashMove(1);  return true
        case .complete: return slashComplete()
        case .accept:  return slashAccept()
        case .dismiss: slashClose();  return true
        }
    }

    /// 将当前高亮候选补全到输入框并关闭面板，不执行命令或发送消息。
    @discardableResult
    func slashComplete() -> Bool {
        guard slashOpen, slashItems.indices.contains(slashSelection) else { return false }
        input = SlashMenu.completedText(for: slashItems[slashSelection], in: input)
        slashClose()
        reveal()
        return true
    }

    /// 提交当前候选：先补全输入；需要参数的命令和 skill 只停在输入框，其余命令统一走 submit 执行。
    @discardableResult
    func slashAccept() -> Bool {
        guard slashOpen, slashItems.indices.contains(slashSelection) else { return false }
        let wasExactBareResearch = input.trimmingCharacters(in: .whitespacesAndNewlines) == "/research"
        let item = slashItems[slashSelection]
        input = SlashMenu.completedText(for: item, in: input)
        switch item {
        case .command(let spec):
            if case .control(let action) = spec.kind, action.takesArgument {
                if action == .research && wasExactBareResearch {
                    submit()
                } else {
                    slashClose()
                    reveal()
                }
            } else {
                submit()
            }
        case .skill, .computerPlaybook:
            slashClose()
            reveal()
        }
        return true
    }

    /// 执行已经由用户明确提交的无参数内置指令。
    func performSubmittedSlash(_ spec: SlashCommandSpec) {
        switch spec.kind {
        case .native(let action):
            switch action {
            case .resumeSession:          openSessionPicker()
            case .newConversation:
                slashClose()
                newConversation()
            case .openSettings(let sec):
                slashClose()
                openSettings(section: sec)
            case .planToggle:
                slashClose()
                togglePlanMode()
            case .startTeach:
                slashClose()
                startTeach(goal: "")
            }
        case .directive(let text):
            slashClose()
            input = text
            submit()
        case .control(let action):
            slashClose()
            if action == .sideChat { openSideChat(title: nil) }
            if action == .research { startResearch(direction: "") }
        }
    }

    // MARK: - 控制面指令（thread/* RPC）

    /// 执行一条控制面操作（经 AgentBridge 调 app-server）。结果以一条系统提示落进对话区。
    /// `arg` 是 rename/goal 的文本参数（其余为空）。回答进行中先挡下，避免与流式 turn 互踩。
    /// 整段操作钉在进入时的**选中会话**上——RPC await 期间即使用户切走，
    /// 压缩/改名等仍作用于发起时那个会话，不会误伤新选中的会话。
    func performControl(_ action: SlashCommandSpec.ControlAction, arg: String) {
        guard !isBusy else { noteSystem("⚠️ 正在回答中，请等当前回答结束再操作"); return }
        guard !isReconfiguringAgent else { noteSystem("⚠️ 当前会话正在切换上游，请稍后再操作"); return }
        let chat = selectedChat
        Task { @MainActor in
            do {
                switch action {
                case .compact:
                    await performManualCompaction(on: chat)
                case .sideChat:
                    let title = arg.trimmingCharacters(in: .whitespacesAndNewlines)
                    openSideChat(title: title.isEmpty ? nil : title)
                case .research:
                    startResearch(direction: arg)
                case .fork:
                    if let fork = try await chat.agent.forkThread() {
                        ComputerStepHistory.rebind(chat.messages, from: fork.sourceID, to: fork.rollout)
                    }
                    noteSystem("🌿 已复刻当前会话，后续对话在副本上继续")
                case .memoriesToggle:
                    let next = !chat.memoryEnabled           // 仅在成功后翻转本地状态，失败不动
                    try await chat.agent.setMemoryMode(enabled: next)
                    chat.memoryEnabled = next
                    if !next, let tid = chat.threadID { center.cancelSidechatWrapup(thread: tid) }
                    if !chat.messages.isEmpty {
                        chat.transcript.append(ChatMessage(role: .assistant, text: "",
                                                           memoryBoundary: next ? .enabled : .disabled))
                        attend(.note)
                    }
                case .rename:
                    let name = arg.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { noteSystem("⚠️ 用法：/rename 新名称"); return }
                    chat.titleLockedByUser = true
                    chat.titleTask?.cancel()
                    chat.titleTask = nil
                    chat.pendingThreadTitleSync = nil
                    try await chat.agent.renameThread(name)
                    chat.setManualTitle(name)
                    noteSystem("✏️ 会话已重命名为「\(name)」")
                case .goal:
                    let objective = arg.trimmingCharacters(in: .whitespacesAndNewlines)
                    if objective.isEmpty {                   // 无参 = 查看当前目标
                        let current = try await chat.agent.currentGoal()
                        noteSystem(current.map { "🎯 当前目标：\($0)" }
                                   ?? "🎯 当前没有设定目标。用 /goal 目标内容 来设定。")
                    } else if ["clear", "清除", "取消"].contains(objective.lowercased()) {
                        try await chat.agent.clearGoal()
                        noteSystem("🎯 已清除目标")
                    } else {
                        try await chat.agent.setGoal(objective)
                        noteSystem("🎯 已设定目标：\(objective)")
                    }
                }
            } catch {
                noteSystem("⚠️ 操作失败：\(error.localizedDescription)")
            }
        }
    }

    /// 执行手动 `/compact` 并持续消费真实生命周期；RPC 返回本身不再被当作压缩完成。
    /// 状态全部落在发起时的 `chat`；展开/自动收起只在它仍是本界面的选中会话时执行。
    func performManualCompaction(on chat: ChatSession) async {
        cancelAutoCollapse()
        center.wake(chat)
        let generation = chat.beginTurn()
        center.renderCompaction(.started, in: chat)
        var reason = ChatSession.EndReason.interrupted

        do {
            let events = try await chat.agent.compactThread()
            for await event in events {
                guard chat.turnGeneration == generation else { return }
                center.renderCompaction(event, in: chat)
                if event.isTerminal {
                    reason = event == .completed ? .success : .failed
                    break
                }
            }
            guard chat.turnGeneration == generation else { return }
            if reason == .interrupted && !Task.isCancelled {
                center.renderCompaction(.failed("未收到压缩完成事件"), in: chat)
            }
        } catch {
            guard chat.turnGeneration == generation else { return }
            center.renderCompaction(.failed(error.localizedDescription), in: chat)
        }

        guard chat.turnGeneration == generation else { return }
        center.settleTurn(chat, reply: nil, reason: reason)
        if chat.activity == "压缩中…" { chat.activity = nil }
        center.continueAfterSettle(chat)
        if chat === selectedChat {
            reveal()
            scheduleAutoCollapse()
        }
    }

    /// 新建旁聊空态下点击 Hero 小精灵或输入栏「无痕模式 ×」切换无痕/普通模式。
    func toggleNewSideChatPrivacy(on chat: ChatSession) {
        guard chat.role == .side, chat.messages.isEmpty, !chat.isBusy, !chat.isReconfiguring else { return }
        let next = !chat.memoryEnabled
        Task { @MainActor in
            do {
                try await chat.agent.setMemoryMode(enabled: next)
                chat.memoryEnabled = next
                if !next, let tid = chat.threadID { center.cancelSidechatWrapup(thread: tid) }
            } catch {
                noteSystem("⚠️ 切换无痕模式失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 自主科研工作区

    /// 创建独立科研会话并初始化运行目录；带方向时立刻派发主控首轮，无方向时进入工作区等待讨论。
    @discardableResult
    func startResearch(direction: String, dispatch: Bool = true) -> ChatSession? {
        guard !isReconfiguringAgent else { return nil }
        let trimmed = direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let chat: ChatSession
        do {
            chat = try center.makeResearchSession(direction: trimmed)
        } catch {
            noteSystem("⚠️ 启动科研工作区失败：\(error.localizedDescription)")
            return nil
        }
        switchTo(chat)
        reveal()
        center.onResearchSessionCreated?(chat)
        if dispatch, !trimmed.isEmpty, let store = chat.researchStore {
            let prompt = ResearchPromptBuilder.openingPrompt(direction: trimmed, paths: store.paths)
            center.runAgentTurn(on: chat, userBubble: trimmed, agentInput: [.text(prompt)])
        }
        return chat
    }

    /// 在科研工作区底部输入条发言或插话；空方向或无历史线程的首条消息注入主控上下文。
    func submitResearchMessage(_ text: String, attachments: [Attachment] = [], on chat: ChatSession) {
        guard !chat.isReconfiguring else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        let hasEmptyDirection = chat.researchStore?.board.direction
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        let needsBootstrap = (hasEmptyDirection || chat.threadID == nil) && chat.transcript.messages.isEmpty

        if hasEmptyDirection, !trimmed.isEmpty, let store = chat.researchStore {
            _ = try? store.promoteDirectionIfEmpty(trimmed)
            if !chat.titleLockedByUser, (chat.customTitle ?? "").isEmpty {
                let title = ResearchRunStore.conciseTitle(from: trimmed)
                if !title.isEmpty {
                    chat.customTitle = title
                    chat.pendingThreadTitleSync = title
                    _ = try? store.updateSessionMeta { $0.customTitle = title }
                }
            }
        } else if !trimmed.isEmpty, let store = chat.researchStore {
            try? store.markRunningIfPaused()
        }
        if !trimmed.isEmpty, let store = chat.researchStore {
            _ = try? store.appendEvent(
                stage: store.activeStageID.rawValue,
                actor: "user",
                kind: "user_steered",
                title: "用户插话",
                detail: trimmed
            )
        }
        if chat.isBusy {
            center.sendWhileBusy(text: trimmed, attached: attachments, on: chat)
            return
        }
        let agentText: String
        if needsBootstrap, let store = chat.researchStore {
            agentText = ResearchPromptBuilder.discussionPrompt(initialMessage: trimmed, paths: store.paths)
        } else {
            agentText = trimmed
        }
        let payload = center.agentPayload(text: agentText, attached: attachments)
        center.runAgentTurn(
            on: chat,
            userBubble: trimmed,
            agentInput: payload.input,
            imagePaths: payload.imagePaths,
            filePaths: payload.filePaths
        )
    }

    /// 接收用户拖入科研工作区的本机 PDF，落盘 inbox 并通知主控增量吸收。
    @discardableResult
    func ingestResearchPDF(_ url: URL, into chat: ChatSession, notifyCoordinator: Bool = true) throws -> URL {
        guard let store = chat.researchStore else {
            throw NSError(domain: "ResearchRun", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "当前会话未绑定科研运行目录"])
        }
        let dest = try store.ingestLocalPDF(url: url)
        if notifyCoordinator {
            let notice = "用户已上传本机文献 `inbox/\(dest.lastPathComponent)`，请执行 L3 吸收、提取精读卡入 Wiki 并刷新看板。"
            let agentText = chat.transcript.messages.isEmpty
                ? ResearchPromptBuilder.discussionPrompt(initialMessage: notice, paths: store.paths)
                : notice
            if chat.isBusy {
                center.sendWhileBusy(text: notice, attached: [], on: chat)
            } else {
                center.runAgentTurn(on: chat, userBubble: "上传文献：\(dest.lastPathComponent)",
                                    agentInput: [.text(agentText)])
            }
        }
        return dest
    }
}
