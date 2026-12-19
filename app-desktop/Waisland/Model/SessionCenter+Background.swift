import Foundation

/// 后台工作:本会话线程派出的子智能体(spawn_agent)。它们不占会话条:会话区里挂在主模型
/// 「派出子智能体」那一步下面,输入框顶部有一张任务卡汇总;审批转到本会话弹卡并标来源。
/// 子线程终态的回执由内核(multi_agent_v2)投进父线程 mailbox,父会话被叫醒后的回复就是结果本身。
@MainActor
extension SessionCenter {

    /// 订阅该会话 bridge 的子线程事件。bridge 换了(新建/切上游/唤醒)就重新订阅。
    func bindBackground(_ chat: ChatSession) {
        SubagentDirectory.center = self
        // 重新订阅 = 换了 bridge 或进程刚重起:旧进程派出的子智能体已经回不来了。
        // 进程结束事件可能随旧订阅一起被丢掉,这里同步收口,免得会话因「仍在运行」永远不能休眠。
        for record in chat.subagents where record.state.isActive {
            updateSubagent(chat, record.id) {
                $0.state = .stopped
                $0.endedAt = Date()
                $0.current = nil
                $0.failure = "内核已重启，子智能体中断了"
            }
        }
        interruptBackgroundCommands(chat)
        chat.backgroundTask?.cancel()
        chat.backgroundTask = nil
        guard let bridge = chat.agent as? AppServerBridge else { return }
        let stream = bridge.backgroundEvents()
        chat.backgroundTask = Task { [weak self, weak chat] in
            for await event in stream {
                guard let self, let chat, !Task.isCancelled else { return }
                self.handleBackground(event, in: chat)
            }
        }
    }

    private func handleBackground(_ event: AppServerBridge.BackgroundEvent, in chat: ChatSession) {
        switch event {
        case .started(let thread, let title, let turnID):
            updateSubagent(chat, thread) { record in
                if let title { record.kernelTitle = title }
                if let turnID { record.turnID = turnID }
                // send_input 唤醒已结束的子智能体:回到运行中,重新计时。
                if !record.state.isActive, turnID != nil {
                    record.state = .running
                    record.startedAt = Date()
                    record.endedAt = nil
                    record.failure = nil
                }
            }
            dockSubagent(chat, thread)
        case .step(let thread, let step):
            updateSubagent(chat, thread) { record in
                if let index = record.steps.firstIndex(where: { $0.id == step.id }) {
                    record.steps[index] = step.timed(after: record.steps[index])
                } else {
                    record.steps.append(step.timed(after: nil))
                }
            }
        case .progress(let thread, let text):
            updateSubagent(chat, thread) { record in
                guard record.state == .running else { return }
                record.current = text
            }
        case .message(let thread, let text):
            updateSubagent(chat, thread) { $0.result = text }
        case .finished(let thread):
            chat.dismissCards(.child(thread))
            updateSubagent(chat, thread) { record in
                record.state = .done
                record.endedAt = Date()
                record.current = nil
            }
            // 内核把子线程的回执只排进父 mailbox(不叫醒父);由岛给主会话投一条通知起轮,
            // 这一轮同时消费掉排队的回执——主会话因此会"自己回一句",不用等用户下次开口。
            if chat.role == .main, let record = chat.subagent(thread) {
                let summary = record.result.map { "。它的收尾:\n" + String($0.prefix(600)) } ?? ""
                postToMain("后台工作「\(record.name)」已完成" + summary)
            }
        case .stopped(let thread):
            chat.dismissCards(.child(thread))
            updateSubagent(chat, thread) { record in
                record.state = .stopped
                record.endedAt = Date()
                record.current = nil
                if record.failure == nil { record.failure = "已停止" }
            }
        case .failed(let thread, let message):
            chat.dismissCards(.child(thread))
            updateSubagent(chat, thread) { record in
                record.state = .failed
                record.endedAt = Date()
                record.current = nil
                record.failure = message
            }
            if chat.role == .main, let record = chat.subagent(thread) {
                postToMain("后台工作「\(record.name)」失败了：\(String(message.prefix(300)))")
            }
        case .kernelTurnStarted(let stream):
            if let ticket = chat.ticketID, botCluster.ticket(ticket)?.ended != nil {
                chat.agent.interrupt()
                return
            }
            adoptKernelTurn(chat, stream: stream)
        case .commandEnded(let step):
            backgroundTasks.observe(step, in: chat)
            backgroundCommandEnded(chat, step: step)
        case .execReport(let report):
            guard backgroundTasks.apply(report, in: chat) else { return }
            chat.pendingExecReports.append(report)
        case .processEnded:
            chat.dismissCards(.processRestarting)
            chat.pendingKernelTurns.removeAll()
            if chat.role == .job { stopJob(chat, status: .interrupted); return }
            interruptBackgroundCommands(chat)
            for record in chat.subagents where record.state.isActive {
                updateSubagent(chat, record.id) {
                    $0.state = .stopped
                    $0.endedAt = Date()
                    $0.current = nil
                    $0.failure = "内核已重启，子智能体中断了"
                }
            }
            // bot 的进程意外退出:转成休眠,下次有输入照常 thread/resume 接上。
            if chat.role == .bot, !chat.isDormant {
                Task { @MainActor [weak self, weak chat] in
                    guard let self, let chat, !chat.isDormant, !chat.isBusy else { return }
                    self.hibernate(chat)
                    self.botCluster.bump()
                }
            }
        case .approval(let thread, let request):
            let name = chat.subagent(thread)?.name ?? "后台工作"
            let reason = request.reason.map { "来自后台工作「\(name)」：\($0)" } ?? "来自后台工作「\(name)」"
            updateSubagent(chat, thread) { if $0.state == .running { $0.state = .waiting } }
            let wrapped = ApprovalRequest(kind: request.kind, command: request.command, cwd: request.cwd,
                                          reason: reason, subject: request.subject, preview: request.preview,
                                          owner: .subagent(thread)) { [weak self, weak chat] approve in
                request.respond(approve: approve)
                Task { @MainActor in
                    guard let self, let chat else { return }
                    self.updateSubagent(chat, thread) { if $0.state == .waiting { $0.state = .running } }
                }
            }
            MobileBridgeHub.shared.publishApproval(wrapped, chat: chat)
            if chat.present(wrapped) {
                playSessionSound(.approval, for: chat)
                NotificationManager.shared.notifyApproval(
                    command: wrapped.command,
                    sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                    sessionIsBackground: !isOnScreen(chat))
                if isForeground(chat) { attend(chat, .card) } else { chat.unread = true }
            }
        case .userInput(let thread, let request):
            let name = chat.subagent(thread)?.name ?? "后台工作"
            updateSubagent(chat, thread) { if $0.state == .running { $0.state = .waiting } }
            let questions = request.questions.map {
                UserInputQuestion(id: $0.id, header: "⚙ \(name)：\($0.header)", question: $0.question,
                                  isSecret: $0.isSecret, options: $0.options)
            }
            let wrapped = UserInputRequest(
                questions: questions,
                owner: .subagent(thread),
                credential: request.credential
            ) { [weak self, weak chat] answers in
                request.respond(answers)
                Task { @MainActor in
                    guard let self, let chat else { return }
                    self.updateSubagent(chat, thread) { if $0.state == .waiting { $0.state = .running } }
                }
            }
            MobileBridgeHub.shared.publishUserInput(wrapped, chat: chat)
            if chat.present(wrapped) {
                playSessionSound(.approval, for: chat)
                NotificationManager.shared.notifyUserInput(
                    question: questions.first?.question ?? "",
                    sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                    sessionIsBackground: !isOnScreen(chat))
                if isForeground(chat) { attend(chat, .card) } else { chat.unread = true }
            }
        }
        refreshDock(chat)
        if chat.pendingReconfiguration, !chat.hasRunningBackgroundWork { continueAfterSettle(chat) }
        if chat.role == .job, !chat.hasRunningBackgroundWork {
            deferredJobTurnEnded(chat, told: [], error: nil)
        }
    }

    // MARK: - 子智能体记录与会话区投影

    /// 改一条子智能体记录(没有就新建),随后投影到会话区派出它的那一步。
    func updateSubagent(_ chat: ChatSession, _ thread: String, _ mutate: (inout SubagentRecord) -> Void) {
        var record = chat.subagent(thread) ?? SubagentRecord(id: thread)
        let before = record
        mutate(&record)
        if record.spawnStepID == nil { linkSpawnStep(chat, &record) }
        guard record != before || chat.subagent(thread) == nil else { return }
        if let index = chat.subagents.firstIndex(where: { $0.id == thread }) {
            chat.subagents[index] = record
        } else {
            chat.subagents.append(record)
        }
        project(record, in: chat)
    }

    /// 主轮推来「派出子智能体」那一步时调用:建立/接上记录,并把记录的实时状态叠到这一步上。
    /// 子线程事件可能早于派出调用完成到达,两边谁先来都能接上。
    func mergeSpawnStep(_ chat: ChatSession, messageID: UUID, _ step: inout AgentStep) {
        guard let link = step.subagent, let thread = link.threadID else { return }
        var record = chat.subagent(thread) ?? SubagentRecord(id: thread, startedAt: link.startedAt ?? Date())
        record.spawnStepID = step.id
        record.messageID = messageID
        if record.prompt == nil { record.prompt = link.prompt }
        if record.model == nil { record.model = link.model }
        if record.effort == nil { record.effort = link.effort }
        if let index = chat.subagents.firstIndex(where: { $0.id == thread }) {
            chat.subagents[index] = record
        } else {
            chat.subagents.append(record)
        }
        record.apply(to: &step)
        dockSubagent(chat, thread)
    }

    /// 记录还没接上派出那一步:到会话里找带同一子线程的那一步。
    private func linkSpawnStep(_ chat: ChatSession, _ record: inout SubagentRecord) {
        for message in chat.messages.reversed() {
            if let step = message.steps.first(where: { $0.subagent?.threadID == record.id }) {
                record.spawnStepID = step.id
                record.messageID = message.id
                if record.prompt == nil { record.prompt = step.subagent?.prompt }
                if record.model == nil { record.model = step.subagent?.model }
                if record.effort == nil { record.effort = step.subagent?.effort }
                return
            }
        }
    }

    private func project(_ record: SubagentRecord, in chat: ChatSession) {
        guard let messageID = record.messageID, let stepID = record.spawnStepID else { return }
        chat.transcript.updateMessage(id: messageID) { message in
            guard let index = message.steps.firstIndex(where: { $0.id == stepID }) else { return false }
            var step = message.steps[index]
            record.apply(to: &step)
            guard step != message.steps[index] else { return false }
            message.steps[index] = step
            return true
        }
    }

    // MARK: - 输入框顶部任务卡

    private func dockSubagent(_ chat: ChatSession, _ thread: String) {
        chat.dockHideTask?.cancel()
        chat.dockHideTask = nil
        if !chat.dockedSubagents.contains(thread) { chat.dockedSubagents.append(thread) }
    }

    /// 卡上全部结束:没有失败的几秒后自动收起,有失败的留着等用户看。
    private func refreshDock(_ chat: ChatSession) {
        let docked = chat.dockedSubagents.compactMap { chat.subagent($0) }
        guard !docked.isEmpty, !docked.contains(where: { $0.state.isActive }) else { return }
        guard !docked.contains(where: { $0.state == .failed }), chat.dockHideTask == nil else { return }
        chat.dockHideTask = Task { @MainActor [weak chat] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let chat, !Task.isCancelled else { return }
            chat.dockHideTask = nil
            let stillDone = !chat.dockedSubagents.compactMap { chat.subagent($0) }.contains { $0.state.isActive }
            if stillDone { chat.dockedSubagents = [] }
        }
    }

    func dismissSubagentDock(_ chat: ChatSession) {
        chat.dockHideTask?.cancel()
        chat.dockHideTask = nil
        chat.dockedSubagents = []
        if chat.role == .main { dismissTicketDock() }
    }

    /// 单独叫停一个子智能体;状态等内核回 interrupted 再改。
    func stopSubagent(_ chat: ChatSession, _ thread: String) {
        guard let bridge = chat.agent as? AppServerBridge,
              let record = chat.subagent(thread), record.state.isActive else { return }
        bridge.interruptChild(thread: thread, turnID: record.turnID)
    }

    /// 会话区滚到派出它的那一步所在的消息。
    func revealSubagent(_ chat: ChatSession, _ thread: String) {
        guard let messageID = chat.subagent(thread)?.messageID else { return }
        NotificationCenter.default.post(name: .islandTranscriptRevealMessage, object: messageID)
    }
}
