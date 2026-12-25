import Foundation

/// 一轮 agent turn 的流式机制:状态全部写进 `chat`;展开、已读等界面副作用只对选中它的界面执行,
/// 没有界面选中时改为置未读 + 通知/音效。
@MainActor
extension SessionCenter {

    /// 三种结束路径在释放回合资源后才调用业务回调，寄放的审批仍归来源会话所有。
    @discardableResult
    func settleTurn(_ chat: ChatSession, reply: UUID?, reason: ChatSession.EndReason)
        -> (wasNotice: Bool, completion: ChatSession.TurnCompletion?) {
        let ended = chat.endTurn(reason)
        chat.chunkFlushTask?.cancel()
        chat.chunkFlushTask = nil
        chat.streamTask = nil
        restoreUnappliedSteers(chat)
        if let reply {
            finalizeSteps(chat, reply)
            chat.transcript.finishStreamingReply(id: reply)
        }
        chat.lastActivityAt = Date()
        releaseComputerLease(endedBy: chat)
        chat.dismissCards(.turnStopped)
        return ended
    }

    /// 发起一轮对话并在结束或中止时回调一次。展示文字与模型输入分开传递。
    /// 通知轮隐藏输入和内部正文，只展示执行步骤、交互卡、报错与 tell_user 的消息。
    func runAgentTurn(on chat: ChatSession, userBubble: String, agentInput: [AgentInputItem],
                      imagePaths: [String] = [], filePaths: [String] = [], islandNotice: Bool = false,
                      reusing reusedReply: ChatMessage? = nil,
                      adopting kernelStream: AsyncStream<AgentEvent>? = nil,
                      panelResult: InternalRollContext.Snapshot? = nil,
                      completion: ChatSession.TurnCompletion? = nil) {
        guard !isShuttingDown, !chat.isBusy, !chat.isReconfiguring else { return }
        let isFirstSideUserTurn = chat.role == .side && !islandNotice && kernelStream == nil
            && reusedReply == nil && !chat.transcript.messages.contains(where: { $0.role == .user })
        // 内核自己起的一轮(后台命令结束报告)不出用户气泡,但它是模型接着干活:正文照常上屏,
        // 你这时发的话照常插进去,不按通知轮处理。
        let notice = islandNotice && kernelStream == nil
        if !islandNotice, chat.role == .main { noteMainUserTurnForSignals() }
        if chat.role == .main { deliverMainHandoff() }   // 换线程后的交接随这一轮带给模型
        wake(chat)   // 休眠的先接回进程与后台订阅,不留「休眠却在跑」
        if chat.role == .bot { botTurnWillStart(chat, userBubble: userBubble, islandNotice: islandNotice) }
        // 哨兵：有历史却没线程 = 内核这轮要新开会话，模型看不到上文。切权限与进程重启都已
        // 保住线程 id，走到这里属预期外状态，宁可吵一句也不静默丢上下文。
        // 主会话静置轮换后新开线程是预期内的(交接已带给模型),不提示。
        if chat.threadID == nil, !chat.transcript.messages.isEmpty, !chat.expectsNewThread {
            chat.transcript.append(ChatMessage(
                role: .assistant,
                text: "⚠️ 没接上原会话线程，从这轮起在新线程上继续——上面的对话不会带给模型。"))
        }
        // 只有会话最后一轮的报错卡带重试:又起了一轮,之前的按钮收掉
        for message in chat.messages where message.turnError?.canRetry == true && message !== reusedReply {
            message.turnError?.canRetry = false
            message.retryInput = nil
        }
        let reply: ChatMessage
        if let reusedReply {
            // 报错卡重试:失败的那一轮已从内核撤掉,这一轮写回同一条回复
            reusedReply.text = ""
            reusedReply.sealedSegments = []
            reusedReply.segmentStepMarks = []
            reusedReply.steps = []
            reusedReply.stepsTextMark = 0
            reusedReply.receipts = []
            reusedReply.imagePaths = []
            reusedReply.finishedAt = nil
            reusedReply.turnID = nil
            reusedReply.inputRecorded = false   // 这次没记下输入就又失败的,下次重试不能去撤上一轮
            reusedReply.turnError = nil
            reusedReply.retryInput = nil
            reusedReply.pendingNotice = notice
            reply = reusedReply
        } else {
            reply = ChatMessage(role: .assistant, text: "", feedbackIntent: userBubble)
            reply.pendingNotice = notice
            if islandNotice {
                chat.transcript.append(reply)
            } else {
                let userMessage = ChatMessage(role: .user, text: userBubble,
                                              imagePaths: imagePaths, filePaths: filePaths,
                                              isPrivateMessage: !chat.memoryEnabled)
                chat.transcript.append(contentsOf: [userMessage, reply])
                MobileBridgeHub.shared.publishUserText(chat: chat, text: userBubble)
            }
        }
        let replyID = reply.id
        // 计划模式下记进历史的后台命令报告:这一轮回复顶部留起因行(通知轮的回复不一定露出来,留给下一条)
        if !notice {
            for report in chat.pendingExecReports {
                reply.receipts.append(CardReceipt(id: UUID(), body: .execReport(report), at: Date(), segment: 0))
            }
            chat.pendingExecReports = []
        }
        // 报错卡:标题写这一轮用的模型;主会话与侧聊能原样重跑(内核自己起的那一轮没有输入可重发)
        let model = chat.posture.model
        let retryInput: TurnRetryInput? = kernelStream == nil
            && (chat.role == .main || chat.role == .side || chat.role == .research)
            ? TurnRetryInput(userBubble: userBubble, agentInput: agentInput, imagePaths: imagePaths,
                             filePaths: filePaths, islandNotice: islandNotice)
            : nil
        chat.transcript.beginStreamingReply(id: replyID)
        let generation = chat.beginTurn(notice: notice, completion: completion)

        chat.activity = nil     // reset live status; first item will set it
        chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
        chat.pendingChunk = ""  // 清掉上一轮(被中止时)可能残留的缓冲,防串气泡
        chat.pendingSteers = []; chat.steerReplyID = nil
        chat.lastActivityAt = Date()
        if isFirstSideUserTurn {
            maybeGenerateSideChatTitle(for: chat, userText: userBubble,
                                       imagePaths: imagePaths, filePaths: filePaths)
        }

        let context = notice ? panelResult : BrowserTools.panel?.context(for: chat)
        if !islandNotice, kernelStream == nil, context != nil {
            BrowserTools.panel?.roll.consumeChanges(chat.id)
        }
        chat.streamTask = Task { [agent = chat.agent] in
            guard chat.turnGeneration == generation, !Task.isCancelled else { return }
            let stream: AsyncStream<AgentEvent>
            if let kernelStream {
                stream = kernelStream
            } else if let bridge = agent as? AppServerBridge {
                stream = bridge.reply(inputItems: agentInput, roll: context)
            } else {
                stream = agent.reply(inputItems: agentInput)
            }
            let initialText: String?
            if case .text(let text)? = agentInput.first { initialText = text } else { initialText = nil }
            await consumeTurn(stream, on: chat, generation: generation, model: model,
                              userBubble: userBubble, initialText: initialText,
                              replyID: replyID, retryInput: retryInput)
        }
    }

    /// 报错卡上点了重试:先把失败的这一轮从内核上下文里撤掉,再原样重发,结果写回同一条回复。
    func retryFailedTurn(_ messageID: UUID) {
        guard let chat = chatSessions.first(where: { $0.messages.contains { $0.id == messageID } }),
              let reply = chat.messages.first(where: { $0.id == messageID }),
              let input = reply.retryInput, let failure = reply.turnError,
              failure.canRetry, !failure.retrying, !chat.isBusy, !chat.isReconfiguring else { return }
        reply.turnError?.retrying = true
        // 内核把这一轮的输入记进历史才撤。轮前压缩失败这类轮次有 turn id 却没有输入,
        // 内核按用户消息数轮,这时撤一轮撤掉的是上一轮真实对话。撤不掉也照样重跑,顶多上文里多一遍同一句话
        let recorded = reply.inputRecorded
        wake(chat)
        Task { [weak self] in
            if recorded {
                do {
                    try await chat.agent.awaitResume()
                    try await chat.agent.rollbackTurns(1)
                } catch {
                    NSLog("WAI retry: rollback failed: \(error)")
                }
            }
            guard let self, reply.turnError?.retrying == true else { return }
            guard !isShuttingDown, !chat.isBusy, !chat.isReconfiguring else { reply.turnError?.retrying = false; return }
            self.runAgentTurn(on: chat, userBubble: input.userBubble, agentInput: input.agentInput,
                              imagePaths: input.imagePaths, filePaths: input.filePaths,
                              islandNotice: input.islandNotice, reusing: reply)
        }
    }
}
