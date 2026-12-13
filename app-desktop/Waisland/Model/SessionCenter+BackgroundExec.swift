import Foundation

/// 后台命令:`exec_command` 转到后台、回合结束后还在跑的那条命令。
/// 回合收尾时那一步留在「后台运行中」;进程结束时内核发来迟到的结束事件,回填原来那一步。
/// 模型还不知道它结束了的,内核把 `<exec_report>` 交给模型:会话空闲时内核自己起一轮,
/// 岛按通知轮接住这条回复流;回复里在交到的位置留一行起因(见 `ExecReportCauseLine`)。
@MainActor
extension SessionCenter {

    /// 内核自己起的一轮。不出用户气泡,回复照常流式、响铃、留报错卡。
    func adoptKernelTurn(_ chat: ChatSession, stream: AsyncStream<AgentEvent>) {
        guard !chat.isBusy, !chat.isReconfiguring else { return }
        // 定时任务的会话:这一轮结束后看还有没有后台命令,没有了就把这次运行收掉
        let completion: ChatSession.TurnCompletion? = chat.role == .job
            ? { [weak self, weak chat] text, error in
                guard let self, let chat else { return }
                self.deferredJobTurnEnded(chat, told: text.told, error: error)
            }
            : nil
        runAgentTurn(on: chat, userBubble: "后台命令已结束", agentInput: [], islandNotice: true,
                     adopting: stream, completion: completion)
    }

    /// 推迟中的任务运行,最后一条后台命令也结束了:报告会叫醒一轮的,由那一轮收尾;
    /// 模型早已看到结果(没有报告)时,过一会儿还没起轮就直接收。
    private func settleDeferredJob(_ chat: ChatSession) {
        Task { @MainActor [weak self, weak chat] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, let chat, !chat.isBusy, chat.backgroundCommands.isEmpty else { return }
            self.deferredJobTurnEnded(chat, told: [], error: nil)
        }
    }

    /// 界面上停一条后台命令:内核停掉进程,结束时给模型报 `stopped`。
    func stopBackgroundCommand(_ chat: ChatSession, stepID: String) {
        guard let step = chat.messages.lazy.flatMap(\.steps).first(where: { $0.id == stepID && $0.state == .background }),
              let processID = step.processID,
              let bridge = chat.agent as? AppServerBridge else { return }
        backgroundTasks.markStoppedByUser(stepID)
        Task { try? await bridge.stopBackgroundTerminal(processID: processID) }
    }

    /// 「后台任务」面板上停一条:发起它的那一轮可能还没结束,所以不看步骤状态,按登记的会话与进程编号停。
    func stopBackgroundTask(_ id: String) {
        guard let (chat, processID) = backgroundTasks.owner(of: id),
              let bridge = chat.agent as? AppServerBridge else { return }
        backgroundTasks.markStoppedByUser(id)
        Task { try? await bridge.stopBackgroundTerminal(processID: processID) }
    }

    /// 转到后台的命令结束了:按 id 找回它原来那一步,换上结束快照(退出码、输出、耗时)。
    /// 找到并回填了返回 true。
    @discardableResult
    func backgroundCommandEnded(_ chat: ChatSession, step: AgentStep) -> Bool {
        chat.backgroundCommands.remove(step.id)
        if chat.role == .job, chat.backgroundCommands.isEmpty { settleDeferredJob(chat) }
        guard let message = chat.messages.last(where: { $0.steps.contains { $0.id == step.id } }) else { return false }
        return chat.transcript.updateMessage(id: message.id) { m in
            guard let index = m.steps.firstIndex(where: { $0.id == step.id }) else { return false }
            let previous = m.steps[index]
            var ended = step.timed(after: previous)
            ended.parentID = previous.parentID
            m.steps[index] = ended
            return true
        }
    }

    /// 回合里收到一步的结束快照,而这一步早先已被收成「后台运行中」(插话交接时旧回复收尾):回填那一步,
    /// 不在新回复里另起一行。
    func refillBackgroundStep(_ chat: ChatSession, step: AgentStep) -> Bool {
        guard step.kind == .command, step.state != .running,
              chat.messages.contains(where: { $0.steps.contains { $0.id == step.id && $0.state == .background } })
        else { return false }
        return backgroundCommandEnded(chat, step: step)
    }

    /// 内核进程没了(重配置、休眠、退出、换桥):还挂着「后台运行中」的命令等不到结束了。
    func interruptBackgroundCommands(_ chat: ChatSession) {
        backgroundTasks.interrupt(chat)
        let labels = backgroundCommandLabels(chat)
        if !labels.isEmpty { (chat.agent as? AppServerBridge)?.noteInterruptedBackground(labels) }
        chat.backgroundCommands.removeAll()
        for message in chat.messages where message.steps.contains(where: { $0.state == .background }) {
            chat.transcript.updateMessage(id: message.id) { m in
                for index in m.steps.indices { m.steps[index].markInterrupted() }
                return true
            }
        }
    }

    /// 会话里还在后台跑的命令,写进确认弹窗用:说明或命令原文。
    func backgroundCommandLabels(_ chat: ChatSession) -> [String] {
        chat.messages.flatMap(\.steps)
            .filter { $0.state == .background && chat.backgroundCommands.contains($0.id) }
            .map { $0.title.trimmingCharacters(in: .whitespaces) + ($0.detail.map { " " + $0 } ?? "") }
    }

    /// 有后台命令在跑时先问一句再做(关侧聊、叫停工单);没有就直接做。
    func confirmStoppingBackground(_ chat: ChatSession, verb: String, then action: @escaping () -> Void) {
        let labels = backgroundCommandLabels(chat)
        guard !labels.isEmpty, let requestConfirm else { return action() }
        let list = labels.prefix(5).map { "· " + String($0.prefix(80)) }.joined(separator: "\n")
        requestConfirm(ConfirmRequest(
            title: labels.count == 1 ? "还有 1 条命令在后台跑" : "还有 \(labels.count) 条命令在后台跑",
            message: "\(verb)会停掉它们，跑完的结果也收不到了。\n\(list)",
            confirmTitle: "仍要\(verb)",
            action: action))
    }

    /// 所有会话里还在后台跑的命令数(退出 App 前确认用)。
    var backgroundCommandTotal: Int {
        (chatSessions + Array(botCluster.chats.values)).reduce(0) { $0 + $1.backgroundCommands.count }
    }
}
