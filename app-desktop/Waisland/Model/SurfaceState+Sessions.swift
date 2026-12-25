import Foundation

/// 界面上的会话操作:新建/切换侧聊、恢复历史会话、`/resume` 会话选择器。
/// 每个界面切换的只是自己的选中项;会话的创建、休眠与关闭由 `SessionCenter` 负责。
@MainActor
extension SurfaceState {

    // MARK: - 新建 / 切换

    /// 空白侧聊可以原地复用，已有文字、附件或注释的草稿仍保留在原会话。
    func newConversation() {
        guard !isReconfiguringAgent else { return }
        if selectedChat.role == .side, selectedChat.isIdle, selectedChat.messages.isEmpty, !hasMessage {
            clearComposer()
            return
        }
        guard let fresh = center.makeSession(for: self) else {
            noteSystem("⚠️ 侧聊已达上限（\(SessionCenter.maxParallelSessions) 条都在忙）。等一条结束，或切到它停止后再新建。")
            return
        }
        switchTo(fresh)
    }

    /// `/side 话题`:开一条带名字的侧聊并切过去。
    func openSideChat(title: String?) {
        guard !isReconfiguringAgent else { return }
        guard let fresh = center.makeSession(for: self) else {
            noteSystem("⚠️ 侧聊已达上限（\(SessionCenter.maxParallelSessions) 条都在忙），暂时开不了新的。")
            return
        }
        if let title, !title.isEmpty { fresh.setManualTitle(title, needsThreadSync: true) }
        switchTo(fresh)
        reveal()
    }

    /// 在选中的会话里动了手(打字、滚会话区、点击、按键):算看过了,熄掉完成灯。
    /// 窗口被挡住时跑完的一轮会记成未读,人回来接着在这条会话里操作就该清掉,不用切走再切回。
    func noteActivityInSelected() {
        let chat = selectedChat
        guard chat.unread else { return }
        chat.unread = false
        SessionReadMarks.markViewed(chat.threadID)
    }

    /// 切到指定会话:保存当前 composer 草稿 → 恢复目标会话草稿 → 重绑本界面的转发;休眠的侧聊顺手唤醒。
    /// **不打断任何在飞 turn**——后台会话的流继续写它自己的 transcript,完成时走未读/通知路径。
    func switchTo(_ chat: ChatSession) {
        guard chat !== selectedChat else { return }
        slashClose()
        let previous = selectedChat
        previous.draftInput = input
        previous.draftQuotes = replyQuotes
        previous.draftAttachments = attachments
        previous.draftComposerExtraHeight = composerExtraHeight
        SessionReadMarks.markViewed(previous.threadID)   // 切走前它一直被看着

        input = chat.draftInput
        replyQuotes = chat.draftQuotes
        attachments = chat.draftAttachments
        composerExtraHeight = chat.draftComposerExtraHeight
        chat.unread = false
        chat.lastActivityAt = Date()
        SessionReadMarks.markViewed(chat.threadID)
        selectedChat = chat   // didSet 重挂 objectWillChange 转发;岛的窗口控制器随 $selectedChat 重绑会话 sink
        // 休眠科研会话仅在发言时唤醒续接线程，点击浏览磁盘看板不拉起内核进程。
        if chat.role != .research { center.wake(chat) }
        // 切走后那条侧聊若从没用过、也没有别的界面在看,静默关掉,别让「新会话」堆在列表里。必须在换完选中项之后做。
        if previous.isUnused, !center.surfaces.contains(where: { $0.selectedChat === previous }) {
            center.closeSession(previous)
        }
    }

    /// ⌘1…⌘5 直达会话条第 n 个会话(⌘1 永远是主会话);会话数不足即忽略。
    func switchToSession(at index: Int) {
        guard center.chatSessions.indices.contains(index) else { return }
        switchTo(center.chatSessions[index])
    }

    /// 点系统通知跳转:命中会话直接切换(休眠的会被唤醒);已关闭的按线程 id 从磁盘恢复;
    /// 磁盘也找不到(极罕见)则打开会话选择器兜底。
    func revealSession(threadID: String) {
        SideChatArchive.shared.restore(threadID)   // 归档的从别处点开,就回到侧边栏
        if let live = center.liveSession(forThread: threadID) {
            switchTo(live)
            expand()
            return
        }
        Task {
            let summary = await Task.detached(priority: .userInitiated) {
                SessionLookup.summary(forThread: threadID)
            }.value
            if let summary {
                resumeSession(summary)
            } else {
                openSessionPicker()
            }
        }
    }

    /// 点工单(任务卡、侧边栏或首页):切成本界面的选中会话,直接跟它的 bot 说话。
    func showTicket(_ id: String) {
        Task { @MainActor in
            guard let chat = await center.ensureBotChat(id) else { return }
            switchTo(chat)
            reveal()
        }
    }

    // MARK: - 历史会话恢复(设置 ▸ 会话 与 `/resume` 共用)

    /// 导入历史会话为一条侧聊:**命中活动会话则直接切换**(内存态比磁盘新,不重复 resume);
    /// 否则开新槽 + 填入解析好的消息记录,内核 `thread/resume` 转后台(起子进程要 0.5–2s,
    /// 挡在展开前就是点完「导入岛」的那段空白)。首个 turn 等同一个后台任务,上下文不会缺。
    @discardableResult
    func importSession(_ session: SessionSummary, transcript: [SessionMessage]) async -> Bool {
        guard !isReconfiguringAgent else { return false }
        if let live = center.liveSession(forThread: session.id) {
            switchTo(live)
            await Task.yield()
            expand()
            return true
        }
        guard let chat = center.makeSession(for: self, posture: SessionPostures.posture(thread: session.id),
                                            permission: SessionPostures.permission(thread: session.id)) else {
            noteSystem("⚠️ 侧聊已达上限（\(SessionCenter.maxParallelSessions) 条都在忙），暂时无法恢复历史会话。")
            return false
        }
        // 起过名字的接着用名字;不设就退回首条消息的前几个字
        if let name = ThreadTitleStore.names()[session.id] { chat.setManualTitle(name) }
        let memoryEnabled = ThreadTitleStore.memoryEnabled(of: session.id)
        chat.memoryEnabled = memoryEnabled
        chat.agent.syncMemoryModeState(enabled: memoryEnabled)
        chat.agent.beginResume(id: session.id)
        Task { [weak self] in   // 后台恢复失败要说话,否则用户要等到发第一条才发现
            do { try await chat.agent.awaitResume() } catch {
                self?.noteSystem("⚠️ 恢复历史会话失败：\(error)。再发一条会自动重试。")
            }
        }
        chat.messages = SessionCenter.rebuildTranscript(transcript)
        center.adoptWrapupMark(chat, thread: session.id)
        switchTo(chat)
        SessionReadMarks.markViewed(session.id)
        // 历史数组先发布给常驻的固定宽度 Host,主动让出一次主 actor 调度机会,
        // 再启动窗口形变;这样大会话首次 TextKit 准备不会与展开请求挤在同一调用栈。
        await Task.yield()
        expand()                               // 展开岛,直接看到导入的会话
        return true
    }

    // MARK: - `/resume` 会话选择器

    /// 打开会话选择器:后台扫描历史会话(只取岛内会话,最后对话最近在前)后填表。
    func openSessionPicker() {
        guard !isReconfiguringAgent else { return }
        cancelAutoCollapse()
        slashItems = []
        slashSelection = 0
        sessions = []
        sessionsLoading = true
        composerOverlay = .sessionPicker
        reveal()
        Task {   // 继承 MainActor:扫描放后台线程,结果回主线程
            let tickets = center.botCluster.threadIDs   // 工单的线程不算历史会话
            let list = await Task.detached(priority: .userInitiated) {
                SessionStore.list().filter { $0.isFromIsland && !$0.isSubagent && !tickets.contains($0.id) }
            }.value
            sessions = list
            sessionsLoading = false
        }
    }

    func closeSessionPicker() {
        if sessionPickerOpen { composerOverlay = .none }
        sessions = []
    }

    /// 选中一段会话恢复:命中活动会话直接切换;否则后台解析全量 transcript →
    /// 复用 importSession(新槽 thread/resume + 填入消息)。
    func resumeSession(_ session: SessionSummary) {
        guard !isReconfiguringAgent else { return }
        SideChatArchive.shared.restore(session.id)   // 归档的从搜索点开,就回到侧边栏
        if sessionPickerOpen { composerOverlay = .none }
        if let live = center.liveSession(forThread: session.id) {
            switchTo(live)          // 内存态比磁盘新,不必解析 transcript
            expand()
            return
        }
        let url = session.fileURL
        Task {
            // 大会话先显示最近几轮,完整记录随后在后台补到前面(和启动接回主会话一样)
            let (recent, whole) = await Task.detached(priority: .userInitiated) { () -> ([SessionMessage]?, [SessionMessage]) in
                if let recent = TranscriptTail.recentTurns(of: url) { return (recent, []) }
                return (nil, SessionStore.transcript(of: url))
            }.value
            guard await importSession(session, transcript: recent ?? whole), recent != nil,
                  let chat = center.liveSession(forThread: session.id) else { return }
            await center.prependEarlier(into: chat, from: url, threadID: session.id,
                                        firstPaint: chat.messages.map(\.id))
        }
    }
}
