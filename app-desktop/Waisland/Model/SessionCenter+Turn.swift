import Foundation

/// 一轮 agent turn 的流式机制:状态全部写进 `chat`;展开、已读等界面副作用只对选中它的界面执行,
/// 没有界面选中时改为置未读 + 通知/音效。
@MainActor
extension SessionCenter {

    /// 跑一轮 agent turn 的通用机制（普通发送与「教我做」in-session 蒸馏共用）：
    /// 落「用户气泡 + 空助手气泡」→ 把 `agent.reply` 的事件流渲染进助手气泡。
    /// 调用方负责发送音效、清空输入、进 turn 前的展开/收起；本方法只管气泡与流式收尾。
    /// `userBubble` 是展示给用户看的文字，`agentInput` 是真正发给模型的整串（可不同）。
    /// `islandNotice` = 岛投递的通知/任务轮:只进模型上下文,不落用户气泡;正文不上屏,
    /// 模型调 tell_user 才对用户开口,一句没说就整轮撤掉、不响铃。`userBubble` 此时只作回复的反馈归属。
    /// `completion` 在本轮结束(含中止、流断)时带这一轮的文字回调一次。
    func runAgentTurn(on chat: ChatSession, userBubble: String, agentInput: [AgentInputItem],
                      imagePaths: [String] = [], filePaths: [String] = [], islandNotice: Bool = false,
                      reusing reusedReply: ChatMessage? = nil,
                      adopting kernelStream: AsyncStream<AgentEvent>? = nil,
                      completion: ChatSession.TurnCompletion? = nil) {
        guard !chat.isBusy, !chat.isReconfiguring else { return }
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
        if !islandNotice { chat.queueParked = false }   // 用户又起了一轮:停止留下的排队条恢复自动发送
        chat.activity = nil     // reset live status; first item will set it
        chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
        chat.pendingChunk = ""  // 清掉上一轮(被中止时)可能残留的缓冲,防串气泡
        chat.pendingSteers = []; chat.steerReplyID = nil
        chat.lastActivityAt = Date()
        if isFirstSideUserTurn {
            maybeGenerateSideChatTitle(for: chat, userText: userBubble,
                                       imagePaths: imagePaths, filePaths: filePaths)
        }

        chat.streamTask = Task { [agent = chat.agent] in
            // 本轮的报错原文(同文案只记一次),挂在回复末尾的报错卡上,不进正文
            var errorRaws: [String] = []
            // 插话交接后报错落在占位回复上,原样重发首条输入就不对了:那时不给重试
            var retryInput = retryInput
            // 本轮最后一条报错原文,收尾时交给回调
            var errorMessage: String?
            // 本轮的内核 turn id:技能用过之后的修订按它去 runs.jsonl 查这一轮用了哪些技能。
            var startedTurnID: String?
            // 插话被内核吸走后流式目标换成占位回复(见 applySteer)。
            var replyID = replyID
            // 内核给的正文是整轮的:增量接在整轮已出的字后面,权威正文是整轮全文。
            // 插话交接时记下整轮已出的字,之后只把这以后的部分写进占位回复,
            // 否则占位回复开头多出段间空行、权威正文还会把交接前的几段再写一遍,与它自己的封板段对不上。
            var turnText = ""
            var handedOffText = ""
            var dropsSeparator = false
            // 本轮首条输入的回显可能晚于第一条插话登记;原文相同时别把它认成插话。
            var initialEchoPending = true
            // 走到过 .done:流尾收尾据此区分正常收轮与流半路断掉。
            var reachedDone = false
            // tell_user 交出的话(按顺序);普通轮里的接在这一轮回复末尾
            var told: [String] = []
            var toldAtEnd: [String] = []
            // 最后一段正文:主会话收尾轮的交接写在这里
            var lastSegment = ""
            var publishedSealedCount = 0
            let initialText: String? = { if case .text(let t)? = agentInput.first { return t } else { return nil } }()
            for await incoming in kernelStream ?? agent.reply(inputItems: agentInput) {
                if Task.isCancelled { break }
                var event = incoming
                switch incoming {
                case .token(let chunk):
                    turnText += chunk
                    // 交接后第一段增量带着接在上一段后面的段间空行,它不属于占位回复
                    if dropsSeparator {
                        dropsSeparator = false
                        if chunk.hasPrefix("\n\n") { event = .token(String(chunk.dropFirst(2))) }
                    }
                case .replaceText(let text):
                    turnText = text
                    dropsSeparator = false
                    event = .replaceText(Self.replyText(text, after: handedOffText))
                default:
                    break
                }
                // token 攒缓冲 + 定时冲刷;其余事件先冲刷再处理,保证上屏顺序与事件序一致。
                if case .token(let chunk) = event {
                    chat.lastItemAt = Date()
                    if chat.noticeTurn { continue }   // 通知轮的正文不上屏
                    chat.pendingChunk += chunk
                    if chat.chunkFlushTask == nil {
                        chat.chunkFlushTask = Task {
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            guard !Task.isCancelled else { return }
                            chat.chunkFlushTask = nil
                            self.flushPendingChunk(chat, into: replyID)
                        }
                    }
                    continue
                }
                chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
                flushPendingChunk(chat, into: replyID)
                chat.lastItemAt = Date()
                switch event {
                case .token:
                    break                      // 已在上方缓冲处理
                case .replaceText where chat.noticeTurn:
                    break                      // 通知轮的正文不上屏
                case .replaceText(let text):
                    // item/completed 是权威正文，包含已解析的引用链接
                    setReply(chat, replyID, text)
                    if let msg = chat.messages.first(where: { $0.id == replyID }), !msg.pendingNotice {
                        let tail = MobileBridgeHub.liveSegmentTail(fullText: text, sealedSegments: msg.sealedSegments)
                        if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            MobileBridgeHub.shared.publishAssistantSegment(
                                chat: chat,
                                segmentId: "\(replyID.uuidString)#\(msg.sealedSegments.count)",
                                text: tail,
                                sealed: false
                            )
                        }
                    }
                    if chat.role == .bot { botMessageCompleted(chat, text: text) }
                case .image(let path):
                    attachImage(chat, replyID, path)  // generated picture → render inline
                case .status(let s):
                    if chat.activity != s {
                        chat.activity = s
                        MobileBridgeHub.shared.publishActivity(chat: chat, text: s)
                    }
                    // 「操作屏幕…」= 该会话正在 computer-use:闸空着就补登记(正常已在内核申请时登记)。
                    if AppServerBridge.isComputerStatus(s) { claimComputerLease(chat) }
                case .approval(let req):
                    // 工单与定时任务不在前台:卡挂到用户正看着的会话上。
                    if chat.role == .bot || chat.role == .job, !isForeground(chat) { forwardBotApproval(chat, req); break }
                    revealNotice(chat, replyID)   // 卡片要有上下文:通知轮的回复带着已做的步骤出现
                    MobileBridgeHub.shared.publishApproval(req, chat: chat)
                    guard chat.present(req) else { break }   // 槽里已有卡:排队,答完再弹
                    playSessionSound(.approval, for: chat)
                    NotificationManager.shared.notifyApproval(
                        command: req.command,
                        sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                        sessionIsBackground: !isOnScreen(chat))
                    if isForeground(chat) { attend(chat, .approval) } else { chat.unread = true }
                case .userInput(let req):
                    if chat.role == .bot || chat.role == .job, !isForeground(chat) { forwardBotUserInput(chat, req); break }
                    revealNotice(chat, replyID)
                    MobileBridgeHub.shared.publishUserInput(req, chat: chat)
                    guard chat.present(req) else { break }   // 答完 turn 继续（仍处于 busy）
                    playSessionSound(.approval, for: chat)
                    NotificationManager.shared.notifyUserInput(
                        question: req.questions.first?.question ?? "",
                        sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                        sessionIsBackground: !isOnScreen(chat))
                    if isForeground(chat) { attend(chat, .card) } else { chat.unread = true }
                case .step(let step):
                    backgroundTasks.observe(step, in: chat)
                    if refillBackgroundStep(chat, step: step) { break }
                    upsertStep(chat, replyID, step)   // 处理过程行:同 id 覆盖(running→终态)
                    MobileBridgeHub.shared.publishStep(chat: chat, step: step)
                    if chat.role == .bot { botCluster.bump() }   // 主会话任务卡上的「正在…/第几步」
                case .segmentSealed(let segment):
                    lastSegment = segment
                    if chat.noticeTurn { break }          // 通知轮的正文不上屏
                    sealSegment(chat, replyID, segment)   // 正文段封板:固化为独立块
                    if let msg = chat.messages.first(where: { $0.id == replyID }), !msg.pendingNotice {
                        let idx = max(0, msg.sealedSegments.count - 1)
                        publishedSealedCount = msg.sealedSegments.count
                        MobileBridgeHub.shared.publishAssistantSegment(
                            chat: chat,
                            segmentId: "\(replyID.uuidString)#\(idx)",
                            text: segment,
                            sealed: true
                        )
                    }
                case .tellUser(let text):
                    told.append(text)
                    if chat.noticeTurn {
                        appendToldSegment(chat, replyID, text)   // 通知轮里开口:这条回复从此可见
                        if let msg = chat.messages.first(where: { $0.id == replyID }) {
                            let idx = max(0, msg.sealedSegments.count - 1)
                            publishedSealedCount = msg.sealedSegments.count
                            MobileBridgeHub.shared.publishAssistantSegment(
                                chat: chat,
                                segmentId: "\(replyID.uuidString)#\(idx)",
                                text: text,
                                sealed: true
                            )
                        }
                    } else {
                        toldAtEnd.append(text)   // 普通轮:正文由内核整段改写,接在这一轮回复末尾
                    }
                case .userMessage(let text):
                    chat.transcript.updateMessage(id: replyID) {
                        $0.inputRecorded = true
                        return false   // 重试判定用,不参与渲染
                    }
                    if chat.role == .bot { botUserEcho(chat, text: text) }
                    if initialEchoPending, text.trimmingCharacters(in: .whitespacesAndNewlines)
                        == initialText?.trimmingCharacters(in: .whitespacesAndNewlines) {
                        initialEchoPending = false
                        break
                    }
                    // 插话交接:上一段正文与步骤都已落在旧气泡,封掉它,从这一刻起流进占位回复。
                    if let next = applySteer(chat, echoedText: text) {
                        finalizeSteps(chat, replyID)
                        chat.transcript.finishStreamingReply(id: replyID)
                        dropHiddenOrEmptyReply(chat, replyID)
                        chat.noticeTurn = false   // 用户接话了:这一轮余下部分按普通轮显示
                        replyID = next
                        publishedSealedCount = 0
                        handedOffText = turnText
                        dropsSeparator = !turnText.isEmpty
                        errorRaws = []
                        retryInput = nil
                        chat.transcript.beginStreamingReply(id: replyID)
                    }
                case .contextUsage(let active, let window):
                    chat.contextTokens = active
                    if let window { chat.contextWindow = window }
                case .compaction(let event):
                    renderCompaction(event, in: chat, before: replyID)
                case .execReport(let report):
                    backgroundTasks.apply(report)
                    // 后台命令的报告注入了通知轮:模型接下来干的是用户的活,余下部分按普通轮显示。
                    // 已经开过口的回复留着,接着的活写进一条新回复(正文由内核整段改写,不能和 tell_user 的段混写)。
                    if chat.noticeTurn {
                        chat.noticeTurn = false
                        if told.isEmpty {
                            revealNotice(chat, replyID)
                        } else {
                            finalizeSteps(chat, replyID)
                            chat.transcript.finishStreamingReply(id: replyID)
                            let next = ChatMessage(role: .assistant, text: "", feedbackIntent: userBubble)
                            chat.transcript.append(next)
                            replyID = next.id
                            publishedSealedCount = 0
                            errorRaws = []
                            retryInput = nil
                            chat.transcript.beginStreamingReply(id: replyID)
                        }
                        handedOffText = turnText
                        dropsSeparator = !turnText.isEmpty
                    }
                    // 内核把后台命令的结束报告交给了模型:在交到的位置留一行起因
                    chat.transcript.updateMessage(id: replyID) {
                        $0.receipts.append(CardReceipt(id: UUID(), body: .execReport(report), at: Date(),
                                                       segment: $0.sealedSegments.count))
                        return true
                    }
                case .turnStarted(let threadID, let turnID):
                    startedTurnID = turnID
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
                    chat.transcript.updateMessage(id: replyID) {
                        $0.threadID = threadID
                        $0.turnID = turnID
                        return false   // 归属信息不参与渲染
                    }
                case .error(let message):
                    // 已流出的正文保留,报错挂成回复末尾的报错卡;error 通知与 turn/failed 可能同文案连发,只记一次
                    errorMessage = message
                    revealNotice(chat, replyID)
                    if !errorRaws.contains(message) { errorRaws.append(message) }
                    markTurnFailed(chat, replyID, model: model, raw: errorRaws.joined(separator: "\n\n"),
                                   retry: retryInput)
                    // 定时任务报错由首页报错卡与主会话的通知交代,不另响铃
                    if chat.role != .job {
                        playSessionSound(.error, for: chat)
                        NotificationManager.shared.notifyError(
                            message: message,
                            sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                            sessionIsBackground: !isOnScreen(chat))
                    }
                    if !isForeground(chat) { chat.unread = true }
                case .done:
                    reachedDone = true
                    let ended = chat.endTurn()
                    requeueUnappliedSteers(chat)   // 内核没来得及吸走的插话回到排队条
                    finalizeSteps(chat, replyID)   // 残留 running 步骤收敛,树里不留永转的圈
                    for text in toldAtEnd { appendToldSegment(chat, replyID, text) }
                    chat.transcript.finishStreamingReply(id: replyID)
                    chat.lastActivityAt = Date()
                    releaseComputerLease(endedBy: chat)   // turn 结束 → 收虚拟光标 + 释放互斥闸
                    let streamed = chat.messages.first(where: { $0.id == replyID })?.text ?? ""
                    let result = ChatSession.TurnText(body: turnText, told: told, lastSegment: lastSegment)
                    if chat.role == .main, errorMessage == nil { mainTurnDidSucceed() }
                    ended.completion?(result, errorMessage)
                    if chat.role == .bot {
                        // 工单汇报照旧带上报错原文(正文里已不拼报错);bot 的通知轮只有技能修订,不看正文
                        botTurnDidEnd(chat, reply: Self.withError(ended.wasNotice ? "" : streamed, errorMessage),
                                      outcome: errorMessage == nil ? .completed : .error)
                    }
                    mirrorResearchTurnOutcome(on: chat, wasNotice: ended.wasNotice,
                                              replyText: streamed, error: errorMessage)
                    if chat.role == .research, let err = errorMessage, chat.backgroundCommands.isEmpty {
                        _ = try? chat.researchStore?.markTurnInterrupted(reason: err)
                    }
                    // 通知轮一句没对用户说(没调 tell_user、没弹卡、没报错):整轮撤掉,不响铃不留痕。
                    let finalMsg = chat.messages.first(where: { $0.id == replyID })
                    let stillHidden = finalMsg?.pendingNotice ?? false
                    if !stillHidden {
                        if let finalMsg, !finalMsg.sealedSegments.isEmpty {
                            // 补发收尾阶段追加的 tellUser 段与任何未封板尾部，保证与桌面端一致。
                            if publishedSealedCount < finalMsg.sealedSegments.count {
                                for idx in publishedSealedCount..<finalMsg.sealedSegments.count {
                                    let seg = finalMsg.sealedSegments[idx]
                                    if !seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        MobileBridgeHub.shared.publishAssistantSegment(
                                            chat: chat,
                                            segmentId: "\(replyID.uuidString)#\(idx)",
                                            text: seg,
                                            sealed: true
                                        )
                                    }
                                }
                            }
                            let tail = MobileBridgeHub.liveSegmentTail(
                                fullText: finalMsg.text,
                                sealedSegments: finalMsg.sealedSegments
                            )
                            if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                MobileBridgeHub.shared.publishAssistantSegment(
                                    chat: chat,
                                    segmentId: "\(replyID.uuidString)#\(finalMsg.sealedSegments.count)",
                                    text: tail,
                                    sealed: true
                                )
                            }
                        } else {
                            let finalText = (ended.wasNotice && !told.isEmpty) ? result.toldText : streamed
                            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                MobileBridgeHub.shared.publishAssistantSegment(
                                    chat: chat,
                                    segmentId: "\(replyID.uuidString)#0",
                                    text: finalText,
                                    sealed: true
                                )
                            }
                        }
                        MobileBridgeHub.shared.publishTurnEnded(chat: chat, error: errorMessage)
                    }
                    if stillHidden {
                        chat.transcript.remove(ids: [replyID])
                        continueAfterSettle(chat)
                        continue
                    }
                    dropEmptyReply(chat, replyID)
                    // 只因卡片或报错露出来的通知轮回复:卡片和报错已各自响过,不另响结束音
                    let spoke = !ended.wasNotice || !told.isEmpty
                    // 仅对草稿期技能或本轮出现失败步骤的技能跑当场修订，避免成熟技能顺跑时每轮空检。
                    let hadFailedStep = chat.messages.first(where: { $0.id == replyID })?
                        .steps.contains(where: { $0.state == .failed }) ?? false
                    let usedSkills = (!ended.wasNotice && errorMessage == nil)
                        ? Self.skillsNeedingRevision(
                            Self.usedWaiSkills(thread: chat.threadID, turn: startedTurnID),
                            hadFailedStep: hadFailedStep)
                        : []
                    // 排队的用户消息优先于岛自己的通知/任务/技能修订。
                    let dispatched = continueAfterSettle(chat, islandWork: usedSkills.isEmpty)
                    // 不在前台的工单与定时任务,结果由主会话转述,不另响铃发系统通知。
                    if spoke, (chat.role != .bot && chat.role != .job) || isForeground(chat) {
                        playSessionSound(.done, for: chat)
                        NotificationManager.shared.notifyDone(
                            summary: told.isEmpty ? streamed : result.toldText,
                            sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                            sessionIsBackground: !isOnScreen(chat))
                    }
                    if !spoke {
                        // 只因卡片或报错露出来:未读已在卡片与报错那里置过
                    } else if isForeground(chat) {
                        SessionReadMarks.markViewed(chat.threadID)   // 前台完成即已读
                        // 让最终 text + isStreaming=false 先进入常驻展开 Host 的 SwiftUI 事务；
                        // 随后的窗口协调器会透明预布局固定宽度内容，再开始纯外壳动画。
                        await Task.yield()
                        guard chat.turnGeneration == generation else { continue }
                        attend(chat, .turnDone)     // 岛:弹开看结果,几秒后收回
                    } else {
                        chat.unread = true          // 后台完成 → 列表蓝点 / 通知已在上面发过
                    }
                    if !dispatched, !usedSkills.isEmpty { runSkillRevision(chat, slugs: usedSkills) }
                }
            }
            guard chat.turnGeneration == generation else { return }
            chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
            flushPendingChunk(chat, into: replyID)   // 流结束(或被取消)时冲刷尾部缓冲
            let ended = chat.endTurn()   // safety net if the stream ended without an explicit .done
            if !reachedDone, !Task.isCancelled { revealNotice(chat, replyID) }   // 要挂报错卡,通知轮的回复也得露出来
            requeueUnappliedSteers(chat)             // 流半路断:没被吸走的插话回排队条,占位一并撤
            finalizeSteps(chat, replyID)             // 中止/异常收尾同样收敛 running 步骤
            chat.transcript.finishStreamingReply(id: replyID)
            // 流半路断掉又没报过错:照样挂报错卡,别让它连同空气泡一起悄悄消失。
            if !reachedDone, !Task.isCancelled, errorMessage == nil {
                markTurnFailed(chat, replyID, model: model, raw: "这一轮没有正常结束", retry: retryInput)
            }
            let fallbackText = chat.messages.first(where: { $0.id == replyID })?.text ?? ""
            dropHiddenOrEmptyReply(chat, replyID)
            releaseComputerLease(endedBy: chat)
            // 流没走到 .done 就结束(取消/异常):本轮的回调照样收尾,不能挂到下一轮上
            // (侧聊收尾整理靠它关进程或休眠)。
            ended.completion?(ChatSession.TurnText(body: turnText, told: told, lastSegment: lastSegment),
                              errorMessage ?? (Task.isCancelled ? nil : "这一轮没有正常结束"))
            if !reachedDone, !Task.isCancelled {
                let reason = errorMessage ?? "这一轮没有正常结束"
                mirrorResearchTurnOutcome(on: chat, wasNotice: ended.wasNotice,
                                          replyText: fallbackText,
                                          error: reason)
                if chat.role == .research, chat.backgroundCommands.isEmpty {
                    _ = try? chat.researchStore?.markTurnInterrupted(reason: reason)
                }
            }
            if chat.role == .bot {
                let text = chat.messages.first(where: { $0.id == replyID })?.text ?? ""
                botTurnDidEnd(chat, reply: Self.withError(text, errorMessage ?? (Task.isCancelled ? nil : "这一轮没有正常结束")),
                              outcome: Task.isCancelled ? .aborted : .error)
            }
        }
    }

    /// 将科研会话主控回合回复与报错镜像进事件流，使工作区 Board 实时可见。
    private func mirrorResearchTurnOutcome(on chat: ChatSession, wasNotice: Bool,
                                           replyText: String, error: String?) {
        guard chat.role == .research, let store = chat.researchStore else { return }
        let stage = store.activeStageID.rawValue
        let trimmedReply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wasNotice, !trimmedReply.isEmpty {
            _ = try? store.appendEvent(
                stage: stage,
                actor: ResearchMemberDetail.coordinatorID,
                kind: "coordinator_reply",
                title: "主控回复",
                detail: trimmedReply
            )
        }
        if let trimmedErr = error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedErr.isEmpty {
            _ = try? store.appendEvent(
                stage: stage,
                actor: ResearchMemberDetail.coordinatorID,
                kind: "turn_failed",
                title: "主控执行出错",
                detail: trimmedErr,
                verdict: "fail"
            )
        }
    }

    // MARK: - Transcript mutation (by id, so concurrent edits stay safe)

    /// 把攒着的流式文本一次性追加进回复气泡(token 合并的冲刷点)。
    private func flushPendingChunk(_ chat: ChatSession, into id: UUID) {
        guard !chat.pendingChunk.isEmpty else { return }
        appendToReply(chat, id, chat.pendingChunk)
        chat.pendingChunk = ""
        if let msg = chat.messages.first(where: { $0.id == id }), !msg.pendingNotice {
            let tail = MobileBridgeHub.liveSegmentTail(fullText: msg.text, sealedSegments: msg.sealedSegments)
            if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MobileBridgeHub.shared.publishAssistantSegment(
                    chat: chat,
                    segmentId: "\(id.uuidString)#\(msg.sealedSegments.count)",
                    text: tail,
                    sealed: false
                )
            }
        }
    }

    private func appendToReply(_ chat: ChatSession, _ id: UUID, _ chunk: String) {
        chat.transcript.updateMessage(id: id) {
            guard !chunk.isEmpty else { return false }
            $0.text += chunk
            $0.stepsTextMark = $0.steps.count   // 正文增长 = 当前 circle 的工具期结束
            return true
        }
    }

    private func attachImage(_ chat: ChatSession, _ id: UUID, _ path: String) {
        chat.transcript.updateMessage(id: id) { message in
            guard !message.imagePaths.contains(path) else { return false }
            message.imagePaths.append(path)
            return true
        }
    }

    private func setReply(_ chat: ChatSession, _ id: UUID, _ text: String) {
        chat.transcript.updateMessage(id: id) {
            guard $0.text != text else { return false }
            $0.text = text
            if !text.isEmpty { $0.stepsTextMark = $0.steps.count }   // 同 appendToReply 的水位语义
            return true
        }
    }

    /// 处理过程行入档:同 id 覆盖(started 的 running 行被 completed 的终态行替换),
    /// 新步骤按事件顺序追加。内容未变则不触发行刷新。
    private func upsertStep(_ chat: ChatSession, _ id: UUID, _ step: AgentStep) {
        var step = step
        // 派出子智能体那一步:接上子智能体记录,叠上它的实时状态(调用自己的 completed 不算它跑完)。
        if step.subagent != nil {
            if step.subagent?.threadID == nil,
               let existing = chat.messages.first(where: { $0.id == id })?.steps.first(where: { $0.id == step.id }),
               existing.subagent?.threadID != nil {
                step.subagent = existing.subagent
            }
            mergeSpawnStep(chat, messageID: id, &step)
        }
        chat.transcript.updateMessage(id: id) {
            // 开始时刻沿用第一次收到的那份,收尾那一刻补上耗时
            if let index = $0.steps.firstIndex(where: { $0.id == step.id }) {
                let timed = step.timed(after: $0.steps[index])
                guard $0.steps[index] != timed else { return false }
                $0.steps[index] = timed
            } else {
                $0.steps.append(step.timed(after: nil))
            }
            return true
        }
    }

    /// 正文段封板入档(顺序即 circle 序号)。同步钉下该段的步骤水位 ——
    /// 封板即 circle 收口,此刻的 steps.count 就是这一批的右边界。
    /// tell_user 的话作为一段封板正文接进回复(与前文空一行),回复从此可见。
    private func appendToldSegment(_ chat: ChatSession, _ id: UUID, _ text: String) {
        chat.transcript.updateMessage(id: id) {
            if !$0.text.isEmpty { $0.text += "\n\n" }
            $0.text += text
            $0.sealedSegments.append(text)
            $0.segmentStepMarks.append($0.steps.count)
            $0.stepsTextMark = $0.steps.count
            $0.pendingNotice = false
            return true
        }
    }

    /// 通知轮的回复露出来(弹卡、报错、转成普通轮时)。
    func revealNotice(_ chat: ChatSession, _ id: UUID) {
        chat.transcript.updateMessage(id: id) {
            guard $0.pendingNotice else { return false }
            $0.pendingNotice = false
            return true
        }
    }

    /// 交接或收尾时:通知轮还没露出来的回复连同步骤撤掉,其余照 `dropEmptyReply`。
    func dropHiddenOrEmptyReply(_ chat: ChatSession, _ id: UUID) {
        if chat.messages.first(where: { $0.id == id })?.pendingNotice == true {
            chat.transcript.remove(ids: [id])
        } else {
            dropEmptyReply(chat, id)
        }
    }

    private func sealSegment(_ chat: ChatSession, _ id: UUID, _ segment: String) {
        chat.transcript.updateMessage(id: id) {
            $0.sealedSegments.append(segment)
            $0.segmentStepMarks.append($0.steps.count)
            return true
        }
    }

    /// turn 收尾或交接后,回复气泡一样东西都没有(正文、步骤、图片、文件、回执)就撤掉,
    /// 不在会话里留一个没有内容的空壳。
    func dropEmptyReply(_ chat: ChatSession, _ id: UUID) {
        guard let m = chat.messages.first(where: { $0.id == id }), m.role == .assistant,
              m.compactionEvent == nil, m.turnError == nil,
              m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              m.steps.isEmpty, m.imagePaths.isEmpty, m.filePaths.isEmpty, m.receipts.isEmpty
        else { return }
        chat.transcript.remove(ids: [id])
    }

    /// turn 收尾(完成/失败/中止)后,把仍处于 running 的步骤收敛为 done ——
    /// 树里不留永远转圈的行;真正失败的步骤在 completed 快照里已是 failed。
    /// 带进程编号的命令转到后台(`.background`),等内核的结束事件回填(见 `backgroundCommandEnded`)。
    func finalizeSteps(_ chat: ChatSession, _ id: UUID) {
        var backgrounded: [String] = []
        chat.transcript.updateMessage(id: id) {
            var changed = false
            // 子智能体那一步不随主轮收尾:它的状态由子线程自己的终态驱动。
            for index in $0.steps.indices where $0.steps[index].state == .running
                && $0.steps[index].subagent?.threadID == nil {
                $0.steps[index].settle()
                if $0.steps[index].state == .background { backgrounded.append($0.steps[index].id) }
                changed = true
            }
            return changed
        }
        guard !backgrounded.isEmpty else { return }
        chat.backgroundCommands.formUnion(backgrounded)
        for step in chat.messages.first(where: { $0.id == id })?.steps ?? [] where backgrounded.contains(step.id) {
            backgroundTasks.observe(step, in: chat, backgrounded: true)
        }
    }

    /// 整轮权威正文里属于插话交接后那条回复的部分:去掉交接前已出的字和紧跟的段间空行。
    /// 前缀对不上(交接前的段被改写,理论不可达)就原样给整轮。
    static func replyText(_ turnText: String, after handedOff: String) -> String {
        guard !handedOff.isEmpty, turnText.hasPrefix(handedOff) else { return turnText }
        let rest = turnText.dropFirst(handedOff.count)
        return String(rest.hasPrefix("\n\n") ? rest.dropFirst(2) : rest)
    }

    /// 工单汇报用:正文后面接上「⚠️ 报错原文」
    private static func withError(_ text: String, _ error: String?) -> String {
        guard let error, !error.isEmpty else { return text }
        return text.isEmpty ? "⚠️ " + error : text + "\n\n⚠️ " + error
    }

    /// 把这一轮的报错挂到回复上(报错卡);带着重跑用的输入的,卡上有重试
    private func markTurnFailed(_ chat: ChatSession, _ id: UUID, model: String, raw: String,
                                retry: TurnRetryInput?) {
        chat.transcript.updateMessage(id: id) {
            $0.retryInput = retry
            $0.turnError = TurnFailure(model: model, raw: raw, canRetry: retry != nil)
            return true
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
            guard !chat.isBusy, !chat.isReconfiguring else { reply.turnError?.retrying = false; return }
            self.runAgentTurn(on: chat, userBubble: input.userBubble, agentInput: input.agentInput,
                              imagePaths: input.imagePaths, filePaths: input.filePaths,
                              islandNotice: input.islandNotice, reusing: reply)
        }
    }
}
