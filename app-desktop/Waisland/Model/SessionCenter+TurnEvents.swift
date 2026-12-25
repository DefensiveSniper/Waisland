import Foundation

@MainActor
extension SessionCenter {
    // 只由当前流的消费任务持有。插话切换回复时沿用整轮正文。
    struct TurnStreamState {
        // 本轮的报错原文(同文案只记一次),挂在回复末尾的报错卡上,不进正文
        var errorRaws: [String] = []
        // 插话交接后报错落在占位回复上,原样重发首条输入就不对了:那时不给重试
        var retryInput: TurnRetryInput?
        // 本轮最后一条报错原文,收尾时交给回调
        var errorMessage: String?
        // 按内核回合 ID 查询本轮实际使用的技能。
        var startedTurnID: String?
        // 插话被内核吸走后流式目标换成占位回复(见 applySteer)。
        var replyID: UUID
        // 插话交接后按整轮前缀截取新正文，增量同时跳过段间空行。
        var turnText = ""
        var handedOffText = ""
        var dropsSeparator = false
        // 本轮首条输入的回显可能晚于第一条插话登记;原文相同时别把它认成插话。
        var initialEchoPending = true
        // tell_user 交出的话(按顺序);普通轮里的接在这一轮回复末尾
        var told: [String] = []
        var toldAtEnd: [String] = []
        // 最后一段正文:主会话收尾轮的交接写在这里
        var lastSegment = ""
        var publishedSealedCount = 0
    }

    func consumeTurn(_ stream: AsyncStream<AgentEvent>, on chat: ChatSession,
                     generation: UInt64, model: String, userBubble: String,
                     initialText: String?, replyID: UUID, retryInput: TurnRetryInput?) async {
        var run = TurnStreamState(retryInput: retryInput, replyID: replyID)
        for await incoming in stream {
            guard !Task.isCancelled, chat.turnGeneration == generation else { break }
            if case .interrupted = incoming {
                interruptTurnStream(chat, run: run, model: model, interrupted: true)
                return
            }
            if case .done = incoming {
                await finishTurn(chat, run: run, generation: generation)
                return
            }
            applyTurnEvent(incoming, to: chat, run: &run, model: model,
                           userBubble: userBubble, initialText: initialText)
        }
        guard chat.turnGeneration == generation else { return }
        interruptTurnStream(chat, run: run, model: model)
    }

    private func applyTurnEvent(_ incoming: AgentEvent, to chat: ChatSession,
                                run: inout TurnStreamState, model: String,
                                userBubble: String, initialText: String?) {
        var event = incoming
        switch incoming {
        case .token(let chunk):
            run.turnText += chunk
            // 交接后第一段增量带着接在上一段后面的段间空行,它不属于占位回复
            if run.dropsSeparator {
                run.dropsSeparator = false
                if chunk.hasPrefix("\n\n") { event = .token(String(chunk.dropFirst(2))) }
            }
        case .replaceText(let text):
            run.turnText = text
            run.dropsSeparator = false
            event = .replaceText(Self.replyText(text, after: run.handedOffText))
        default:
            break
        }
        // token 攒缓冲 + 定时冲刷;其余事件先冲刷再处理,保证上屏顺序与事件序一致。
        if case .token(let chunk) = event {
            chat.lastItemAt = Date()
            if chat.noticeTurn { return }   // 通知轮的正文不上屏
            chat.pendingChunk += chunk
            if chat.chunkFlushTask == nil {
                chat.chunkFlushTask = Task { [target = run.replyID] in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled else { return }
                    chat.chunkFlushTask = nil
                    self.flushPendingChunk(chat, into: target)
                }
            }
            return
        }
        chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
        flushPendingChunk(chat, into: run.replyID)
        chat.lastItemAt = Date()
        switch event {
        case .token:
            break                      // 已在上方缓冲处理
        case .replaceText where chat.noticeTurn:
            break                      // 通知轮的正文不上屏
        case .replaceText(let text):
            // item/completed 是权威正文，包含已解析的引用链接
            setReply(chat, run.replyID, text)
            if let msg = chat.messages.first(where: { $0.id == run.replyID }), !msg.pendingNotice {
                let tail = MobileBridgeHub.liveSegmentTail(fullText: text, sealedSegments: msg.sealedSegments)
                if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MobileBridgeHub.shared.publishAssistantSegment(
                        chat: chat,
                        segmentId: "\(run.replyID.uuidString)#\(msg.sealedSegments.count)",
                        text: tail,
                        sealed: false
                    )
                }
            }
            if chat.role == .bot { botMessageCompleted(chat, text: text) }
        case .image(let path):
            attachImage(chat, run.replyID, path)  // generated picture → render inline
        case .status(let s):
            if chat.activity != s {
                chat.activity = s
                MobileBridgeHub.shared.publishActivity(chat: chat, text: s)
            }
            // 「操作屏幕…」= 该会话正在 computer-use:闸空着就补登记(正常已在内核申请时登记)。
            if AppServerBridge.isComputerStatus(s) { claimComputerLease(chat) }
        case .approval(let req):
            surfaceApproval(req, in: chat, replyID: run.replyID)
        case .userInput(let req):
            if chat.role == .bot || chat.role == .job, !isForeground(chat) { forwardBotUserInput(chat, req); break }
            revealNotice(chat, run.replyID)
            MobileBridgeHub.shared.publishUserInput(req, chat: chat)
            guard chat.present(req) else { break }   // 答完 turn 继续（仍处于 busy）
            playSessionSound(.approval, for: chat)
            NotificationManager.shared.notifyUserInput(
                question: req.questions.first?.question ?? "",
                sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                sessionIsBackground: !isOnScreen(chat))
            if isForeground(chat) { attend(chat, .card) } else { chat.unread = true }
        case .panelObjects(let objects):
            BrowserTools.panel?.roll.received(objects, by: chat)
        case .stepParent(let child, let parent):
            attachStepParent(chat, child: child, parent: parent)
        case .step(let step):
            // 静默通知只展示实际执行的工具，内部思考不产生可见步骤。
            if chat.noticeTurn && step.isThinking { break }
            backgroundTasks.observe(step, in: chat)
            if refillBackgroundStep(chat, step: step) { break }
            upsertStep(chat, run.replyID, step)   // 处理过程行:同 id 覆盖(running→终态)
            MobileBridgeHub.shared.publishStep(chat: chat, step: step)
            if chat.role == .bot { botCluster.bump() }   // 主会话任务卡上的「正在…/第几步」
        case .segmentSealed(let segment):
            run.lastSegment = segment
            if chat.noticeTurn { break }          // 通知轮的正文不上屏
            sealSegment(chat, run.replyID, segment)   // 正文段封板:固化为独立块
            if let msg = chat.messages.first(where: { $0.id == run.replyID }), !msg.pendingNotice {
                let idx = max(0, msg.sealedSegments.count - 1)
                run.publishedSealedCount = msg.sealedSegments.count
                MobileBridgeHub.shared.publishAssistantSegment(
                    chat: chat,
                    segmentId: "\(run.replyID.uuidString)#\(idx)",
                    text: segment,
                    sealed: true
                )
            }
        case .tellUser(let text):
            run.told.append(text)
            if chat.noticeTurn {
                appendToldSegment(chat, run.replyID, text)   // 通知轮里开口:这条回复从此可见
                if let msg = chat.messages.first(where: { $0.id == run.replyID }) {
                    let idx = max(0, msg.sealedSegments.count - 1)
                    run.publishedSealedCount = msg.sealedSegments.count
                    MobileBridgeHub.shared.publishAssistantSegment(
                        chat: chat,
                        segmentId: "\(run.replyID.uuidString)#\(idx)",
                        text: text,
                        sealed: true
                    )
                }
            } else {
                run.toldAtEnd.append(text)   // 普通轮:正文由内核整段改写,接在这一轮回复末尾
            }
        case .userMessage(let text):
            chat.transcript.updateMessage(id: run.replyID) {
                $0.inputRecorded = true
                return false   // 重试判定用,不参与渲染
            }
            if chat.role == .bot { botUserEcho(chat, text: text) }
            if run.initialEchoPending, text.trimmingCharacters(in: .whitespacesAndNewlines)
                == initialText?.trimmingCharacters(in: .whitespacesAndNewlines) {
                run.initialEchoPending = false
                break
            }
            // 插话交接:上一段正文与步骤都已落在旧气泡,封掉它,从这一刻起流进占位回复。
            if let next = applySteer(chat, echoedText: text) {
                finalizeSteps(chat, run.replyID)
                chat.transcript.finishStreamingReply(id: run.replyID)
                finishReplyVisibility(chat, run.replyID)
                chat.noticeTurn = false   // 用户接话了:这一轮余下部分按普通轮显示
                run.replyID = next
                run.publishedSealedCount = 0
                run.handedOffText = run.turnText
                run.dropsSeparator = !run.turnText.isEmpty
                run.errorRaws = []
                run.retryInput = nil
                chat.transcript.beginStreamingReply(id: run.replyID)
            }
        case .contextUsage(let active, let window):
            chat.contextTokens = active
            if let window { chat.contextWindow = window }
        case .compaction(let event):
            renderCompaction(event, in: chat, before: run.replyID)
        case .execReport(let report):
            guard backgroundTasks.apply(report, in: chat) else { return }
            // 后台命令的报告注入了通知轮:模型接下来干的是用户的活,余下部分按普通轮显示。
            // 已经开过口的回复留着,接着的活写进一条新回复(正文由内核整段改写,不能和 tell_user 的段混写)。
            if chat.noticeTurn {
                chat.noticeTurn = false
                if run.told.isEmpty {
                    revealNotice(chat, run.replyID)
                } else {
                    finalizeSteps(chat, run.replyID)
                    chat.transcript.finishStreamingReply(id: run.replyID)
                    let next = ChatMessage(role: .assistant, text: "", feedbackIntent: userBubble)
                    chat.transcript.append(next)
                    run.replyID = next.id
                    run.publishedSealedCount = 0
                    run.errorRaws = []
                    run.retryInput = nil
                    chat.transcript.beginStreamingReply(id: run.replyID)
                }
                run.handedOffText = run.turnText
                run.dropsSeparator = !run.turnText.isEmpty
            }
            // 内核把后台命令的结束报告交给了模型:在交到的位置留一行起因
            chat.transcript.updateMessage(id: run.replyID) {
                $0.receipts.append(CardReceipt(id: UUID(), body: .execReport(report), at: Date(),
                                               segment: $0.sealedSegments.count))
                return true
            }
        case .turnStarted(let threadID, let turnID):
            run.startedTurnID = turnID
            if let paths = run.retryInput?.filePaths, !paths.isEmpty {
                BrowserTools.panel?.roll.received(paths.filter { $0.hasPrefix("/") }.map {
                    .file(URL(fileURLWithPath: $0).standardizedFileURL)
                }, by: chat)
            }
            if let ticket = chat.ticketID, !chat.noticeTurn { botCluster.acknowledgeRecovery(ticket) }
            if !threadID.isEmpty { chat.startedThreadID = threadID }
            if chat.role == .main, !threadID.isEmpty { Self.persistMainThreadID(threadID) }
            if chat.role == .side || chat.role == .research {
                SessionPostures.save(chat)
                syncPendingSideChatTitle(chat, threadID: threadID)
            }
            if chat.role == .research, !threadID.isEmpty {
                _ = try? chat.researchStore?.updateSessionMeta { meta in
                    meta.threadID = threadID
                    if let title = chat.customTitle, !title.isEmpty { meta.customTitle = title }
                }
            }
            if chat.role == .bot { botThreadStarted(chat, threadID: threadID) }
            if chat.role == .job { jobThreadStarted(chat, threadID: threadID) }
            chat.transcript.updateMessage(id: run.replyID) {
                $0.threadID = threadID
                $0.turnID = turnID
                return false   // 归属信息不参与渲染
            }
        case .error(let message):
            guard !run.errorRaws.contains(message) else { return }
            run.errorMessage = message
            revealNotice(chat, run.replyID)
            run.errorRaws.append(message)
            markTurnFailed(chat, run.replyID, model: model, raw: run.errorRaws.joined(separator: "\n\n"),
                           retry: run.retryInput)
            // 定时任务报错由首页报错卡与主会话的通知交代,不另响铃
            if chat.role != .job {
                playSessionSound(.error, for: chat)
                NotificationManager.shared.notifyError(
                    message: message,
                    sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                    sessionIsBackground: !isOnScreen(chat))
            }
            if !isForeground(chat) { chat.unread = true }
        case .done, .interrupted:
            break
        }
    }

    /// 本地工具与内核共用审批队列。返回实际展示的卡，供超时或关闭时撤回转发副本。
    @discardableResult
    func surfaceApproval(_ req: ApprovalRequest, in chat: ChatSession, replyID: UUID? = nil) -> ApprovalRequest {
        if chat.role == .bot || chat.role == .job, !isForeground(chat) {
            return forwardBotApproval(chat, req)
        }
        if let replyID { revealNotice(chat, replyID) }
        MobileBridgeHub.shared.publishApproval(req, chat: chat)
        guard chat.present(req) else { return req }
        playSessionSound(.approval, for: chat)
        NotificationManager.shared.notifyApproval(
            command: req.command,
            sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
            sessionIsBackground: !isOnScreen(chat))
        if isForeground(chat) { attend(chat, .approval) } else { chat.unread = true }
        return req
    }
}
