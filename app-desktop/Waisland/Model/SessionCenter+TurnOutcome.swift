import Foundation

@MainActor
extension SessionCenter {
    func finishTurn(_ chat: ChatSession, run: TurnStreamState, generation: UInt64) async {
        chat.chunkFlushTask?.cancel()
        chat.chunkFlushTask = nil
        flushPendingChunk(chat, into: run.replyID)
        chat.lastItemAt = Date()
        for text in run.toldAtEnd { appendToldSegment(chat, run.replyID, text) }
        let ended = settleTurn(chat, reply: run.replyID, reason: run.errorMessage == nil ? .success : .failed)
        let streamed = chat.messages.first(where: { $0.id == run.replyID })?.text ?? ""
        let result = ChatSession.TurnText(body: run.turnText, told: run.told, lastSegment: run.lastSegment)
        if chat.role == .main, run.errorMessage == nil { mainTurnDidSucceed() }
        ended.completion?(result, run.errorMessage)
        if chat.role == .job, chat.jobRun?.outcome != .running { return }
        if chat.role == .bot {
            // 工单汇报照旧带上报错原文(正文里已不拼报错);bot 的通知轮只有技能修订,不看正文
            botTurnDidEnd(chat, reply: Self.withError(ended.wasNotice ? "" : streamed, run.errorMessage),
                          outcome: run.errorMessage == nil ? .completed : .error)
        }
        mirrorResearchTurnOutcome(on: chat, wasNotice: ended.wasNotice,
                                  replyText: streamed, error: run.errorMessage)
        if chat.role == .research, let err = run.errorMessage, chat.backgroundCommands.isEmpty {
            _ = try? chat.researchStore?.markTurnInterrupted(reason: err)
        }
        // 通知轮一句没对用户说(没调 tell_user、没弹卡、没报错):整轮撤掉,不响铃不留痕。
        let finalMsg = chat.messages.first(where: { $0.id == run.replyID })
        let stillHidden = finalMsg?.pendingNotice ?? false
        if stillHidden {
            chat.transcript.remove(ids: [run.replyID])
            continueAfterSettle(chat)
            return
        }
        publishFinalReply(chat, run: run, finalMsg: finalMsg, streamed: streamed,
                          wasNotice: ended.wasNotice, result: result)
        dropEmptyReply(chat, run.replyID)
        // 只因卡片或报错露出来的通知轮回复:卡片和报错已各自响过,不另响结束音
        let announceCompletion = run.errorMessage == nil && (!ended.wasNotice || !run.told.isEmpty)
        // 仅对草稿期技能或本轮出现失败步骤的技能跑当场修订，避免成熟技能顺跑时每轮空检。
        let hadFailedStep = chat.messages.first(where: { $0.id == run.replyID })?
            .steps.contains(where: { $0.state == .failed }) ?? false
        let usedSkills = (chat.role != .job && !ended.wasNotice && run.errorMessage == nil)
            ? Self.skillsNeedingRevision(
                Self.usedWaiSkills(thread: chat.threadID, turn: run.startedTurnID),
                hadFailedStep: hadFailedStep)
            : []
        let dispatched = continueAfterSettle(chat)
        // 不在前台的工单与定时任务,结果由主会话转述,不另响铃发系统通知。
        if announceCompletion, (chat.role != .bot && chat.role != .job) || isForeground(chat) {
            playSessionSound(.done, for: chat)
            NotificationManager.shared.notifyDone(
                summary: run.told.isEmpty ? streamed : result.toldText,
                sessionTitle: notifySessionTitle(for: chat), threadID: chat.threadID,
                sessionIsBackground: !isOnScreen(chat))
        }
        if announceCompletion && isForeground(chat) {
            SessionReadMarks.markViewed(chat.threadID)   // 前台完成即已读
            // 让最终 text + isStreaming=false 先进入常驻展开 Host 的 SwiftUI 事务；
            // 随后的窗口协调器会透明预布局固定宽度内容，再开始纯外壳动画。
            await Task.yield()
            guard chat.turnGeneration == generation else { return }
            attend(chat, .turnDone)     // 岛:弹开看结果,几秒后收回
        } else if announceCompletion {
            chat.unread = true          // 后台完成 → 列表蓝点 / 通知已在上面发过
        }
        if !dispatched, !usedSkills.isEmpty { runSkillRevision(chat, slugs: usedSkills) }
    }

    private func publishFinalReply(_ chat: ChatSession, run: TurnStreamState, finalMsg: ChatMessage?,
                                   streamed: String, wasNotice: Bool, result: ChatSession.TurnText) {
        if let finalMsg, !finalMsg.sealedSegments.isEmpty {
            // 补发收尾阶段追加的 tellUser 段与任何未封板尾部，保证与桌面端一致。
            if run.publishedSealedCount < finalMsg.sealedSegments.count {
                for idx in run.publishedSealedCount..<finalMsg.sealedSegments.count {
                    let seg = finalMsg.sealedSegments[idx]
                    if !seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        MobileBridgeHub.shared.publishAssistantSegment(
                            chat: chat,
                            segmentId: "\(run.replyID.uuidString)#\(idx)",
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
                    segmentId: "\(run.replyID.uuidString)#\(finalMsg.sealedSegments.count)",
                    text: tail,
                    sealed: true
                )
            }
        } else {
            let finalText = (wasNotice && !run.told.isEmpty) ? result.toldText : streamed
            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MobileBridgeHub.shared.publishAssistantSegment(
                    chat: chat,
                    segmentId: "\(run.replyID.uuidString)#0",
                    text: finalText,
                    sealed: true
                )
            }
        }
        MobileBridgeHub.shared.publishTurnEnded(chat: chat, error: run.errorMessage)
    }

    func interruptTurnStream(_ chat: ChatSession, run: TurnStreamState, model: String, interrupted: Bool = false) {
        let reason = run.errorMessage ?? (interrupted ? "已中断" : "这一轮没有正常结束")
        chat.chunkFlushTask?.cancel(); chat.chunkFlushTask = nil
        flushPendingChunk(chat, into: run.replyID)   // 流结束(或被取消)时冲刷尾部缓冲
        let ended = settleTurn(chat, reply: run.replyID, reason: .interrupted)
        if !Task.isCancelled { revealNotice(chat, run.replyID) }
        // 流半路断掉又没报过错:照样挂报错卡,别让它连同空气泡一起悄悄消失。
        if !interrupted, !Task.isCancelled, run.errorMessage == nil {
            markTurnFailed(chat, run.replyID, model: model, raw: "这一轮没有正常结束", retry: run.retryInput)
        }
        if interrupted { MobileBridgeHub.shared.publishTurnEnded(chat: chat, error: reason) }
        let fallbackText = chat.messages.first(where: { $0.id == run.replyID })?.text ?? ""
        dropHiddenOrEmptyReply(chat, run.replyID)
        // 流没走到 .done 就结束(取消/异常):本轮的回调照样收尾,不能挂到下一轮上
        // (侧聊收尾整理靠它关进程或休眠)。
        ended.completion?(ChatSession.TurnText(body: run.turnText, told: run.told, lastSegment: run.lastSegment),
                          reason)
        if !Task.isCancelled {
            mirrorResearchTurnOutcome(on: chat, wasNotice: ended.wasNotice,
                                      replyText: fallbackText,
                                      error: reason)
            if chat.role == .research, chat.backgroundCommands.isEmpty {
                _ = try? chat.researchStore?.markTurnInterrupted(reason: reason)
            }
        }
        if chat.role == .bot {
            let text = chat.messages.first(where: { $0.id == run.replyID })?.text ?? ""
            botTurnDidEnd(chat, reply: Self.withError(text, reason),
                          outcome: interrupted || Task.isCancelled ? .aborted : .error)
        }
        if !chat.pendingKernelTurns.isEmpty { continueAfterSettle(chat) }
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

    /// 工单汇报用:正文后面接上「⚠️ 报错原文」
    private static func withError(_ text: String, _ error: String?) -> String {
        guard let error, !error.isEmpty else { return text }
        return text.isEmpty ? "⚠️ " + error : text + "\n\n⚠️ " + error
    }
}
