import Foundation

/// 首页的会话中心入口:派活栏交给主会话的那句话、「等你处理」里就地答卡、放大画布上对工单插话,
/// 以及「正在进行」画布的 WAI 一侧快照。
@MainActor
extension SessionCenter {

    /// 派活栏发给主会话的一句话:用户原文,由主会话开成工单,工作目录由它按任务定。
    struct BoardDispatch: Equatable {
        let text: String
    }

    /// 原文为空时返回 nil。
    nonisolated static func boardDispatch(task: String) -> BoardDispatch? {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return BoardDispatch(text: "开一张工单来做：\(trimmed)\n工作目录没指定，按任务决定要不要指定。")
    }

    /// 发给主会话:空闲就起一轮,忙就照输入框的规则插话。
    func sendBoardDispatch(_ dispatch: BoardDispatch) {
        let main = mainChat
        if main.isBusy || main.isReconfiguring || !main.isIdle {
            sendWhileBusy(text: dispatch.text, attached: [], on: main)
            return
        }
        let payload = agentPayload(text: dispatch.text, attached: [])
        runAgentTurn(on: main, userBubble: dispatch.text, agentInput: payload.input)
    }

    // MARK: - 就地答卡

    /// 在首页答一张审批卡:挂着它的会话都撤下,各自排队的下一张补上。
    func resolveCard(_ card: ApprovalRequest, approve: Bool) {
        if let shown = cardHost(approval: card.id) {
            recordReceipt(owner: card.owner, shownOn: shown) {
                CardReceipt.approval(card, approved: approve, segment: $0, at: Date())
            }
        }
        card.respond(approve: approve)
        MobileBridgeHub.shared.settleApproval(card.id, approved: approve, settledBy: "Mac")
        for chat in chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values) {
            chat.withdrawApproval(card.id)
        }
        botCluster.bump()
    }

    func resolveCard(_ card: UserInputRequest, answers: [String: [String]]) {
        if let shown = cardHost(userInput: card.id) {
            recordReceipt(owner: card.owner, shownOn: shown) {
                CardReceipt.question(card, answers: answers, segment: $0, at: Date())
            }
        }
        card.respond(answers)
        MobileBridgeHub.shared.settleUserInput(card.id)
        for chat in chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values) {
            chat.withdrawUserInput(card.id)
        }
        botCluster.bump()
    }

    // MARK: - 工单

    /// 用户在放大画布上对工单插话:等同点开它在输入框里说一句(在跑就插进这一轮,空闲就起新一轮)。
    func interjectTicket(_ id: String, text: String, rejected: (() -> Void)? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let chat = await ensureBotChat(id) else { rejected?(); return }
        if chat.isBusy || chat.isReconfiguring || !chat.isIdle {
            sendWhileBusy(text: trimmed, attached: [], on: chat, rejected: rejected)
        } else {
            startBotTurn(chat, text: trimmed, fromMain: false)
        }
    }

    /// 「正在进行」画布 WAI 一侧的快照。
    func dispatchTicketSources() -> [DispatchGraph.Sources.TicketSource] {
        botCluster.tickets.values.filter { $0.ended == nil }.map { t in
            let chat = botCluster.chat(t.id)
            let stage = botCluster.stage(t.id)
            let active = stage.isTurnActive
            var waitingFor: String?
            if let chat {
                if let card = chat.pendingApproval { waitingFor = NeedsYou.firstLine(card.command) }
                else if let ask = chat.pendingUserInput?.questions.first { waitingFor = NeedsYou.firstLine(ask.question) }
            }
            return DispatchGraph.Sources.TicketSource(
                ticket: t, stage: stage,
                steps: active && chat != nil
                    ? Self.botTurnSteps(chat!, from: botCluster.turnFirstMessage[t.id] ?? 0) : [],
                turnStartedAt: active ? (botCluster.turnStartedAt[t.id] ?? t.lastTurnStartedAt) : nil,
                waitingFor: waitingFor,
                subagents: chat?.subagents ?? [])
        }
    }
}
