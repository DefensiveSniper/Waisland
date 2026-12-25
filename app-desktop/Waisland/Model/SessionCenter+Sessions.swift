import Foundation

/// 主会话常驻，侧聊按需休眠，科研会话按课题恢复。
@MainActor
extension SessionCenter {

    // MARK: - 主会话

    /// 主会话:数组第 0 位(init 固定放入;关到只剩空数组时 closeSession 会补一条)。
    var mainChat: ChatSession {
        chatSessions.first { $0.role == .main } ?? chatSessions[0]
    }

    /// 休眠侧聊不占并发额度。
    var liveSideSessions: [ChatSession] {
        chatSessions.filter { $0.role == .side && !$0.isDormant }
    }

    /// 全部活动科研会话，按创建顺序排列，独立于主会话与侧聊额度。
    var researchSessions: [ChatSession] {
        chatSessions.filter { $0.role == .research }
    }

    func researchSession(forRunID runID: String) -> ChatSession? {
        chatSessions.first { $0.role == .research && $0.researchRunID == runID }
    }

    /// 按 runID 返回唯一共享的科研状态仓库，确保中栏工作区与右侧详情同步刷新。
    func researchStore(for runID: String, root: URL? = nil, watch: Bool = true) -> ResearchRunStore {
        if let live = researchSession(forRunID: runID)?.researchStore {
            researchStores[runID] = live
            return live
        }
        if let cached = researchStores[runID] {
            return cached
        }
        let store = ResearchRunStore(runID: runID, root: root ?? researchRootOverride, watch: watch)
        researchStores[runID] = store
        return store
    }

    /// 注册外部构造的科研会话（用于测试与离屏快照），保证主会话始终保持在第 0 位。
    func registerResearchSession(_ chat: ChatSession, store: ResearchRunStore) {
        chat.researchRunID = store.runID
        chat.researchStore = store
        researchStores[store.runID] = store
        if !chatSessions.contains(where: { $0 === chat }) {
            chatSessions.append(chat)
        }
    }

    /// 创建独立科研会话并初始化磁盘运行目录，不占侧聊并发额度且永不替换主会话。
    func makeResearchSession(direction: String, runID: String? = nil, root: URL? = nil,
                             agent: AgentBridge? = nil, posture: ModelPosture? = nil,
                             permission: PermissionMode? = nil, watch: Bool = true) throws -> ChatSession {
        let trimmed = direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = try ResearchRunStore.createRun(
            direction: trimmed,
            runID: runID,
            root: root ?? researchRootOverride,
            watch: watch
        )
        let resolvedPosture = posture ?? ModelPosture.distillTemplate(fallback: mainChat.posture)
        let bridge: AgentBridge
        if let agent {
            bridge = agent
        } else if let factory = researchAgentFactory {
            bridge = factory(store.runID)
        } else {
            bridge = AppServerBridge(config: AppServerBridge.Config.researchDefault(posture: resolvedPosture))
        }
        let chat = ChatSession(
            role: .research,
            agent: bridge,
            permissionMode: permission ?? mainChat.permissionMode,
            posture: resolvedPosture,
            researchRunID: store.runID,
            researchStore: store
        )
        if !trimmed.isEmpty {
            chat.setManualTitle(String(trimmed.prefix(28)), needsThreadSync: true)
        } else {
            _ = try? store.updateSessionMeta { $0.archived = false }
        }
        researchStores[store.runID] = store
        chatSessions.append(chat)
        bindBackground(chat)
        return chat
    }

    /// 启动时扫描磁盘科研目录，将未归档课题按更新时间倒序恢复为休眠科研会话（不提前拉起内核进程）。
    func restoreResearchSessions(root: URL? = nil, watch: Bool = true) {
        let explicitRoot = root ?? researchRootOverride
        if explicitRoot == nil {
            let env = ProcessInfo.processInfo.environment
            if env["WAI_SNAPSHOT_DIR"] != nil || env["WAI_SNAPSHOT_ONLY"] != nil
                || NSClassFromString("XCTestCase") != nil {
                return
            }
        }
        let runs = ResearchRunStore.discoverRestorableRuns(root: explicitRoot)
        for item in runs {
            let runID = item.paths.runID
            guard researchSession(forRunID: runID) == nil else { continue }
            let store = ResearchRunStore(paths: item.paths, direction: item.board.direction, watch: watch)
            let savedThreadID = item.meta?.threadID.flatMap { $0.isEmpty ? nil : $0 }
            let posture = savedThreadID.flatMap { SessionPostures.posture(thread: $0) }
                ?? ModelPosture.distillTemplate(fallback: mainChat.posture)
            let permission = savedThreadID.flatMap { SessionPostures.permission(thread: $0) } ?? mainChat.permissionMode
            let bridge: AgentBridge
            if let factory = researchAgentFactory {
                bridge = factory(runID)
            } else {
                let appBridge = AppServerBridge(config: AppServerBridge.Config.researchDefault(posture: posture))
                if let savedThreadID { appBridge.prepareResume(id: savedThreadID) }
                bridge = appBridge
            }
            let chat = ChatSession(
                role: .research,
                agent: bridge,
                permissionMode: permission,
                posture: posture,
                researchRunID: runID,
                researchStore: store
            )
            chat.isDormant = true
            chat.dormantThreadID = savedThreadID
            chat.lastActivityAt = item.sortDate
            if let title = item.meta?.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                chat.customTitle = title
                chat.titleLockedByUser = true
            }
            researchStores[runID] = store
            chatSessions.append(chat)
        }
    }

    /// 启动即把主会话接回上次的线程:`beginResume` 不挡 UI(起进程 0.5–2s 在后台),transcript 从
    /// rollout 解析后填入。线程不在了就放弃该 id,首轮 turn 自然新建并写回。
    /// 静置轮换换下来的旧线程(`MainThreadHistory`)随后按从近到远补到最前面;刚换完还没开新线程时,
    /// 先显示最近换下来的那条。
    func restoreMainSession() {
        MemorySummary.startSyncing()   // 先把开关写给渲染端,内核读到的摘要才对
        let main = mainChat
        guard let bridge = main.agent as? AppServerBridge else { return }
        let stored = UserDefaults.standard.string(forKey: SettingsKeys.mainThreadID).flatMap { $0.isEmpty ? nil : $0 }
        guard let shownID = stored ?? MainThreadHistory.ids.last else { return }
        if let stored {
            let memoryEnabled = ThreadTitleStore.memoryEnabled(of: stored)
            main.memoryEnabled = memoryEnabled
            bridge.syncMemoryModeState(enabled: memoryEnabled)
            bridge.beginResume(id: stored)
        } else {
            main.expectsNewThread = true
        }
        Task { [weak self] in
            // 大会话先显示最近几轮(几十 MB 整份解析要两秒多),完整记录随后在后台补到前面
            let (url, recent, whole) = await Task.detached(priority: .userInitiated)
            { () -> (URL?, [SessionMessage]?, [SessionMessage]?) in
                guard let summary = SessionLookup.summary(forThread: shownID) else { return (nil, nil, nil) }
                if stored != nil, let recent = TranscriptTail.recentTurns(of: summary.fileURL) {
                    return (summary.fileURL, recent, nil)
                }
                return (summary.fileURL, nil, SessionStore.transcript(of: summary.fileURL))
            }.value
            guard let self else { return }
            if let whole, main.messages.isEmpty {
                main.messages = Self.rebuildTranscript(whole)
                Task { await self.prependMainHistory(into: main, before: shownID) }
            } else if let recent, let url, main.messages.isEmpty {
                let shown = Self.rebuildTranscript(recent)
                main.messages = shown
                Task {
                    await self.prependEarlier(into: main, from: url, threadID: shownID, firstPaint: shown.map(\.id))
                    await self.prependMainHistory(into: main, before: shownID)
                }
            }
            // 知识库卡片已挪到首页时间线:旧版存的卡片记录不再用
            UserDefaults.standard.removeObject(forKey: "island.wikiCards")
            SessionReadMarks.markViewed(shownID)
            guard stored != nil else { return }
            do { try await bridge.awaitResume() } catch {
                bridge.reset()
                UserDefaults.standard.removeObject(forKey: SettingsKeys.mainThreadID)
                self.noteSystem("⚠️ 主会话没接回上次的线程（\(error.localizedDescription)），从这轮起重新开始。")
            }
        }
    }

    /// 大会话先显示了最近几轮(`TranscriptTail`)之后调:后台解析完整记录,把之前的消息补到最前面,
    /// 已显示的消息对象不换,屏幕不跳。
    /// 两段对不上时:会话区还是先显示的那几条就整份换掉;已经有新消息了就不动。
    func prependEarlier(into chat: ChatSession, from url: URL, threadID: String, firstPaint: [UUID]) async {
        let whole = await Task.detached(priority: .utility) { SessionStore.transcript(of: url) }.value
        guard chat.threadID == threadID else { return }
        let full = Self.rebuildTranscript(whole)
        let present = Set(chat.messages.map(\.id))
        guard let firstShown = chat.messages.first,
              let split = TranscriptTail.splitIndex(full: full, firstShown: firstShown) else {
            if chat.messages.map(\.id) == firstPaint, chat.transcript.streamingReplyID == nil {
                chat.messages = full
            }
            return
        }
        chat.transcript.prepend(full[..<split].filter { !present.contains($0.id) })
    }

    /// 设置 ▸ 会话 ▸ 重置主会话:清空 transcript、忘掉当前线程 id,下一轮起新线程。
    /// 旧线程原样留在 `~/.wai/sessions`,会话列表里照常可恢复,记忆管线也照常处理它。
    /// 静置轮换换下来的旧线程一并交还会话列表:重启后会话区不再把它们接回来,没投出去的交接也作废。
    func resetMainSession() {
        let main = mainChat
        guard !main.isReconfiguring, !mainContextInFlight, !main.hasRunningBackgroundWork else { return }
        if main.isBusy { cancel(main) }
        BrowserTools.panel?.cancelCollaboration(main.id)
        BrowserTools.panel?.roll.forget(main.id)
        if let old = main.threadID { retireOversizedFromExtraction(old) }   // 超大旧线程不再交给内核整条抽取
        pendingMainNotices = []
        pendingMainContext = []
        noticeRetryAt = .distantPast
        Task { @MainActor in
            main.agent.reset()
            main.memoryEnabled = true
            main.agent.syncMemoryModeState(enabled: true)
            main.transcript.removeAll()
            main.compactionMessageID = nil
            for surface in self.surfaces where surface.selectedChat === main { surface.clearComposer() }
            UserDefaults.standard.removeObject(forKey: SettingsKeys.mainThreadID)
            MainThreadHistory.clear()
            main.expectsNewThread = false
            self.noteSystem("主会话已重置，旧对话仍可从会话列表恢复。")
        }
    }

    /// 向主会话投递一条岛内通知。主会话空闲即刻起一轮(正文不上屏,模型调 tell_user 才开口),
    /// 忙则排队到它这轮结束——不插进用户正在进行的对话。通知只进模型上下文,会话里只出现模型的回复。
    func postToMain(_ notice: String) {
        pendingMainNotices.append(notice)
        flushMainNotices()
    }

    /// 通知轮包裹的属性:正文没人看,开口走 tell_user;重建也靠它分辨新旧记录。
    nonisolated static let hiddenBodyAttribute = #"body="hidden""#

    /// 把积压的通知合成一轮投给主会话。只需要模型知道的(`pendingMainContext`)先记进历史,不起轮。
    func flushMainNotices() {
        guard !schedulingPaused, !isShuttingDown, !mainContextInFlight else { return }
        defer { if !mainContextInFlight { flushSignals() } }   // 通知轮优先;没起轮(主会话仍空闲)才轮到观察信号
        drainWikiNotices()
        let main = mainChat
        guard main.isIdle, !main.isReconfiguring else { return }
        flushMainContext()
        guard !mainContextInFlight, !pendingMainNotices.isEmpty, Date() >= noticeRetryAt else { return }
        let text = pendingMainNotices.joined(separator: "\n\n")
        let count = pendingMainNotices.count
        let agentText = """
            <island_notice \(Self.hiddenBodyAttribute)>
            \(text)
            </island_notice>
            这是岛投递给主会话的后台通知，不是用户发言。这一轮你写的正文用户看不到。\
            值得对用户说的，用 tell_user 一次说完；不值得打扰就直接结束。
            """
        runAgentTurn(on: main, userBubble: text, agentInput: [.text(agentText)], islandNotice: true) { [weak self, weak main] _, error in
            guard let self else { return }
            if error != nil, main?.lastEndReason != .stopped {
                self.noticeRetryAt = Date().addingTimeInterval(60)
            } else {
                self.pendingMainNotices.removeFirst(min(count, self.pendingMainNotices.count))
            }
        }
    }

    /// 积压的「只记历史」通知合成一条开发者消息写进主会话的线程。还没线程(刚换线程、第一轮没跑)就接着排。
    private func flushMainContext() {
        let main = mainChat
        guard !pendingMainContext.isEmpty, main.threadID != nil,
              let bridge = main.agent as? AppServerBridge else { return }
        let text = pendingMainContext.joined(separator: "\n\n")
        pendingMainContext = []
        mainContextInFlight = true
        Task {
            do {
                try await bridge.injectDeveloperNote("<island_notice kind=\"context\">\n\(text)\n</island_notice>")
                mainContextInFlight = false
                flushMainNotices()
            } catch {
                mainContextInFlight = false
                NSLog("WAI main context inject failed: \(error)")
                self.pendingMainContext.insert(text, at: 0)   // 下次歇下来再写
            }
        }
    }

    // MARK: - 休眠与唤醒(侧聊)

    /// 侧聊空闲超时后释放线程租约。
    /// 设置 ▸ 通用 ▸ 运行 可选 5/10/15/30 分钟;0 = 未注册默认值的环境(单测)→ 兜底 15。
    nonisolated static var idleReapTimeout: TimeInterval {
        let raw = UserDefaults.standard.integer(forKey: SettingsKeys.idleSuspendMinutes)
        return TimeInterval((raw > 0 ? raw : 15) * 60)
    }

    /// 收尾使用独立临时线程，关闭自动休眠仍可整理侧聊。
    /// 主会话和有未发草稿的会话保持驻留。
    func reapIdleSessions(olderThan timeout: TimeInterval = SessionCenter.idleReapTimeout,
                          hibernate allowHibernate: Bool = true) {
        let now = Date()
        let wrapupAfter = allowHibernate ? min(Self.sidechatWrapupIdle, timeout) : Self.sidechatWrapupIdle
        for chat in chatSessions where chat.role == .side && chat.canHibernate && !chat.isReconfiguring {
            let idle = now.timeIntervalSince(chat.lastActivityAt)
            if needsSidechatWrapup(chat), !isOnScreen(chat), idle >= wrapupAfter,
               now >= chat.wrapupRetryAt ?? .distantPast {
                startSidechatWrapup(chat)
            }
            if allowHibernate, !chat.isDormant, !isForeground(chat), idle > timeout,
               chat.draftInput.isEmpty, chat.draftQuotes.isEmpty, chat.draftAttachments.isEmpty {
                hibernate(chat)
            }
        }
    }

    /// 休眠保留会话入口、消息与线程 ID。
    func hibernate(_ chat: ChatSession) {
        guard chat.role != .main, !chat.isDormant, chat.canHibernate else { return }
        releaseComputerLease(endedBy: chat)
        let tid = chat.threadID
        chat.shutdown()
        chat.dormantThreadID = tid
        if let tid { (chat.agent as? AppServerBridge)?.prepareResume(id: tid) }
        chat.isDormant = true
    }

    /// 已有线程异步恢复，空会话只需重新订阅。
    func wake(_ chat: ChatSession) {
        guard !isShuttingDown, chat.isDormant else { return }
        chat.isDormant = false
        chat.lastActivityAt = Date()
        bindBackground(chat)
        guard let tid = chat.dormantThreadID else { return }
        chat.dormantThreadID = nil
        chat.agent.beginResume(id: tid)
        let label = chat.role == .research ? "科研会话" : "侧聊"
        let agent = chat.agent
        Task { [weak self, weak chat] in
            do { try await agent.awaitResume() } catch {
                guard let chat, !chat.isBusy, !chat.isDormant, chat.threadID == tid else { return }
                chat.dormantThreadID = tid
                chat.isDormant = true
                self?.noteSystem("⚠️ 唤醒\(label)失败：\(error.localizedDescription)。再发一条会自动重试。")
            }
        }
    }

    /// 不算侧聊的线程：工单、科研、主会话及其轮换前的旧线程。侧边栏与手机历史列表共用
    func nonSideChatThreadIDs() -> Set<String> {
        var excluded = botCluster.threadIDs
        for chat in researchSessions {
            if let tid = chat.threadID { excluded.insert(tid) }
        }
        if let main = mainChat.threadID { excluded.insert(main) }
        if let stored = UserDefaults.standard.string(forKey: SettingsKeys.mainThreadID) { excluded.insert(stored) }
        excluded.formUnion(MainThreadHistory.ids)
        return excluded
    }

    /// 关闭侧聊或科研会话:停流停进程并移出数组，科研会话写入归档标记以免重启复活；主会话不可关闭。
    func closeSession(_ chat: ChatSession) {
        guard chat.role == .side || chat.role == .research else { return }
        BrowserTools.panel?.cancelCollaboration(chat.id)
        BrowserTools.panel?.roll.forget(chat.id)
        if chat.role == .side {
            startSidechatWrapup(chat)
        } else if let runID = chat.researchRunID {
            _ = try? chat.researchStore?.updateSessionMeta { $0.archived = true }
            if let tid = chat.threadID, !tid.isEmpty { SideChatArchive.shared.archive(tid) }
            researchStores.removeValue(forKey: runID)
            onResearchSessionClosed?(runID)
        }
        releaseComputerLease(endedBy: chat)
        interruptBackgroundCommands(chat)
        chat.shutdown()
        detachSideChat(chat)
    }

    /// 侧边栏菜单「归档」:开着的先照常关掉(该做的收尾整理照做),再记进归档名单不再列出。
    func archiveSideChat(threadID: String?, open chat: ChatSession?) {
        if let chat { closeSession(chat) }
        if let threadID { SideChatArchive.shared.archive(threadID) }
    }

    /// 侧边栏菜单「删除」:开着的直接关(不做收尾整理,正在跑的一并停下),等进程退出再删会话记录文件。删了不能恢复。
    func deleteSideChat(threadID: String?, open chat: ChatSession?) {
        var token: AppServerBridge.ShutdownToken?
        if let chat, chat.role == .side {
            releaseComputerLease(endedBy: chat)
            interruptBackgroundCommands(chat)
            token = chat.beginShutdown()
            detachSideChat(chat)
        }
        guard let threadID else { return }
        let wrapup = cancelSidechatWrapup(thread: threadID)
        SideChatArchive.shared.restore(threadID)
        SessionPostures.remove(thread: threadID)
        Task.detached(priority: .utility) { [token] in
            await wrapup?.value
            if let token, !AppServerBridge.awaitShutdown(token, grace: 12) {
                NSLog("WAI deleteSideChat: thread \(threadID) unload timed out or failed; keeping rollout file")
                return
            }
            guard let url = SessionLookup.summary(forThread: threadID)?.fileURL else { return }
            do {
                try ComputerStepHistory.remove(for: url)
                try FileManager.default.removeItem(at: url)
            } catch {
                NSLog("WAI deleteSideChat: %@", error.localizedDescription)
            }
        }
    }

    /// 侧边栏菜单「重命名」:写进内核的线程名称(关掉的、只在盘上的线程也能改),开着的会话标题当场换。
    func renameSideChat(threadID: String?, open chat: ChatSession?, to name: String) {
        chat?.setManualTitle(name)
        guard let threadID else { return }
        // 休眠或已关闭的线程借用主会话的桥改名。
        let own = chat.flatMap { $0.isDormant ? nil : $0.agent as? AppServerBridge }
        let bridge = own ?? (mainChat.agent as? AppServerBridge)
        Task {
            do { try await bridge?.renameThread(id: threadID, to: name) } catch {
                NSLog("WAI rename thread \(threadID) failed: \(error)")
            }
        }
    }

    /// 侧聊首轮并行生成标题：不阻塞主回答，返回后刷新标题并在拿到线程 id 后写入线程名。
    func maybeGenerateSideChatTitle(for chat: ChatSession, userText: String,
                                    imagePaths: [String], filePaths: [String]) {
        guard chat.role == .side, !chat.autoTitleAttempted, !chat.titleLockedByUser,
              (chat.customTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let source = SessionTitleGenerator.prepareSource(
            userText: userText, imageCount: imagePaths.count, filePaths: filePaths
        ) else { return }

        let generator: @Sendable (String) async -> String?
        if let custom = titleGenerator {
            generator = custom
        } else {
            guard chat.agent is AppServerBridge,
                  ProcessInfo.processInfo.environment["WAI_SNAPSHOT_DIR"] == nil,
                  NSClassFromString("XCTestCase") == nil else { return }
            generator = { prepared in await SessionTitleGenerator.generate(fromPreparedSource: prepared) }
        }

        chat.autoTitleAttempted = true
        chat.titleTask?.cancel()
        chat.titleTask = Task { [weak self, weak chat] in
            let raw = await generator(source)
            guard let self, let chat else { return }
            chat.titleTask = nil
            guard !Task.isCancelled, let raw, let title = SessionTitleGenerator.cleanTitle(raw) else { return }
            guard !chat.titleLockedByUser,
                  (chat.customTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            chat.customTitle = title
            if let tid = chat.threadID ?? chat.startedThreadID, !tid.isEmpty {
                chat.pendingThreadTitleSync = nil
                self.persistSideChatTitle(chat, threadID: tid, title: title)
            } else {
                chat.pendingThreadTitleSync = title
            }
        }
    }

    /// 线程就绪后把早于 `.turnStarted` 产生的侧聊标题落盘（覆盖首轮自动标题与 `/side 话题`）。
    func syncPendingSideChatTitle(_ chat: ChatSession, threadID: String) {
        guard !threadID.isEmpty, let title = chat.pendingThreadTitleSync, !title.isEmpty else { return }
        chat.pendingThreadTitleSync = nil
        persistSideChatTitle(chat, threadID: threadID, title: title)
    }

    private func persistSideChatTitle(_ chat: ChatSession, threadID: String, title: String) {
        if let bridge = chat.isDormant ? nil : (chat.agent as? AppServerBridge) {
            Task {
                do { try await bridge.renameThread(id: threadID, to: title) } catch {
                    NSLog("WAI persist sidechat title failed (%@): %@", threadID, "\(error)")
                }
            }
            return
        }
        if let mainBridge = mainChat.agent as? AppServerBridge {
            Task {
                do { try await mainBridge.renameThread(id: threadID, to: title) } catch {
                    NSLog("WAI persist sidechat title failed (%@): %@", threadID, "\(error)")
                }
            }
            return
        }
        // 非 AppServerBridge（如单测替身）直接走 AgentBridge.renameThread
        Task { try? await chat.agent.renameThread(title) }
    }

    /// 从会话列表里拿掉一条侧聊;正看着它的界面回到主会话
    private func detachSideChat(_ chat: ChatSession) {
        chatSessions.removeAll { $0 === chat }
        if chatSessions.isEmpty {
            chatSessions = [ChatSession(role: .main, agent: AppServerBridge(config: .devDefault()),
                                        permissionMode: Self.permissionModeTemplate())]
            bindBackground(chatSessions[0])
        }
        for surface in surfaces where surface.selectedChat === chat { surface.showMainAfterClose() }
    }

    /// 先释放所有会话的租约，再统一等待卸载和共享进程退出。
    func shutdownAllSessions() {
        schedulingPaused = true
        isShuttingDown = true
        queuedWrapups = []
        runningWrapup?.cancelled = true
        let active = chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values)
        for chat in active {
            releaseComputerLease(endedBy: chat)
            interruptBackgroundCommands(chat)
            if let run = chat.jobRun {
                run.timeout?.cancel()
                run.outcome = .interrupted
                JobStore.update(id: run.job.id) {
                    guard $0.lastRun?.id == run.id else { return }
                    $0.lastRun?.status = .interrupted
                    $0.lastResult = ScheduledJob.failureMark + " 应用退出，任务中断"
                }
            }
        }
        let wrapup = (runningWrapup?.agent as? AppServerBridge)?.beginShutdown()
        let victims = active
            .compactMap { $0.beginShutdown() } + [wrapup].compactMap { $0 }
        jobRuns.removeAll()
        backgroundTasks.flush()
        for victim in victims { AppServerBridge.awaitShutdown(victim) }
        SharedAppServerDaemon.shutdownAll()
    }

    // MARK: - 槽位分配(上限 + 休眠回收)

    /// 新建一条侧聊。活跃侧聊满员时先把最久未动的**空闲**侧聊转休眠(chip 不丢);
    /// 全部在忙/挂着卡片则返回 nil,由调用方提示。模型姿态与权限档默认沿用主会话;接回旧线程时传它自己的那份。
    /// `caller` 随即切到新会话:它选中的侧聊没有别的界面在看时也可以让出来。
    func makeSession(for caller: SurfaceState?, posture: ModelPosture? = nil,
                     permission: PermissionMode? = nil) -> ChatSession? {
        while liveSideSessions.count >= Self.maxParallelSessions {
            let leaving = caller?.selectedChat
            let victim = liveSideSessions
                .filter { $0.canHibernate && !isForeground($0) }
                .min(by: { $0.lastActivityAt < $1.lastActivityAt })
                ?? leaving.flatMap { chat in
                    chat.role == .side && chat.canHibernate
                        && !viewers(of: chat).contains { $0 !== caller } ? chat : nil
                }
            guard let victim else { return nil }
            hibernate(victim)
        }
        let posture = posture ?? mainChat.posture
        var cfg = AppServerBridge.Config.devDefault()
        cfg.apply(posture)
        let chat = ChatSession(agent: AppServerBridge(config: cfg),
                               permissionMode: permission ?? mainChat.permissionMode, posture: posture)
        chatSessions.append(chat)
        bindBackground(chat)
        return chat
    }

    /// 主会话的权限档(只有主会话上切换才回写这份):工单与补建的主会话用它。
    static func permissionModeTemplate() -> PermissionMode {
        if let raw = UserDefaults.standard.string(forKey: SettingsKeys.permission),
           let saved = PermissionMode(rawValue: raw) { return saved }
        return .auto
    }

    /// 岛内 MCP 地址 `/mcp/s/<key>` 里的 key 对应的会话(含休眠的侧聊、工单与正在跑的定时任务)。
    func session(forToolKey key: String) -> ChatSession? {
        (chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values))
            .first { $0.id.uuidString == key }
    }

    /// 该线程 id 对应的会话(含休眠的侧聊),无则 nil——恢复历史会话时先查它去重。
    func liveSession(forThread id: String) -> ChatSession? {
        chatSessions.first { $0.threadID == id } ?? botCluster.chats.values.first { $0.threadID == id }
            ?? jobRuns.values.first { $0.threadID == id }
    }

    // MARK: - 历史会话恢复(设置 ▸ 会话 与 `/resume` 共用)

    /// rollout 解析出的消息 → 会话气泡。
    static func chatMessage(from m: SessionMessage) -> ChatMessage {
        let message = ChatMessage(role: m.role, text: m.text,
                                  imagePaths: m.imagePaths, filePaths: m.filePaths,
                                  feedbackIntent: m.feedbackIntent,
                                  memoryBoundary: m.memoryBoundary,
                                  isPrivateMessage: m.isPrivateMessage,
                                  steps: m.steps,
                                  sealedSegments: m.sealedSegments,
                                  segmentStepMarks: m.segmentStepMarks,
                                  threadID: m.threadID, turnID: m.turnID,
                                  createdAt: m.createdAt, finishedAt: m.finishedAt)
        message.receipts = m.receipts
        return message
    }

    /// 恢复历史会话，通知轮的用户可见内容与执行步骤已由解析器筛选。
    static func rebuildTranscript(_ transcript: [SessionMessage]) -> [ChatMessage] {
        transcript.map(chatMessage(from:))
    }
}
