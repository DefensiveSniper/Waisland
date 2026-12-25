import Foundation

@MainActor
extension SessionCenter {
    // MARK: - Transcript mutation (by id, so concurrent edits stay safe)

    /// 把攒着的流式文本一次性追加进回复气泡(token 合并的冲刷点)。
    func flushPendingChunk(_ chat: ChatSession, into id: UUID) {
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

    func attachImage(_ chat: ChatSession, _ id: UUID, _ path: String) {
        chat.transcript.updateMessage(id: id) { message in
            guard !message.imagePaths.contains(path) else { return false }
            message.imagePaths.append(path)
            return true
        }
    }

    func setReply(_ chat: ChatSession, _ id: UUID, _ text: String) {
        chat.transcript.updateMessage(id: id) {
            guard $0.text != text else { return false }
            $0.text = text
            if !text.isEmpty { $0.stepsTextMark = $0.steps.count }   // 同 appendToReply 的水位语义
            return true
        }
    }

    // 插话可能切换了回复目标，按工具调用 ID 找到原来的消息。
    func attachStepParent(_ chat: ChatSession, child: String, parent: String) {
        guard let message = chat.messages.last(where: { $0.steps.contains { $0.id == child } }),
              let index = message.steps.firstIndex(where: { $0.id == child }),
              message.steps[index].parentID == nil else { return }
        chat.transcript.updateMessage(id: message.id) {
            $0.steps[index].parentID = parent
            return true
        }
        MobileBridgeHub.shared.publishStep(chat: chat, step: message.steps[index])
    }

    /// 处理过程行入档:同 id 覆盖(started 的 running 行被 completed 的终态行替换),
    /// 新步骤按事件顺序追加。内容未变则不触发行刷新。
    func upsertStep(_ chat: ChatSession, _ id: UUID, _ step: AgentStep) {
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

    /// tell_user 封存当前正文并记录步骤边界，让通知回复可见。
    func appendToldSegment(_ chat: ChatSession, _ id: UUID, _ text: String) {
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

    /// 静默时只留工具步骤，截图仍归步骤详情，独立附件须随可见回复展示。
    func finishReplyVisibility(_ chat: ChatSession, _ id: UUID) {
        guard let message = chat.messages.first(where: { $0.id == id }), message.pendingNotice else {
            dropEmptyReply(chat, id)
            return
        }
        guard !message.steps.isEmpty else {
            chat.transcript.remove(ids: [id])
            return
        }
        chat.transcript.updateMessage(id: id) {
            $0.imagePaths = []
            $0.pendingNotice = false
            return true
        }
    }

    func sealSegment(_ chat: ChatSession, _ id: UUID, _ segment: String) {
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

    /// 普通步骤随回合结束，有进程编号的命令等待后台结果回填。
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

    /// 把这一轮的报错挂到回复上(报错卡);带着重跑用的输入的,卡上有重试
    func markTurnFailed(_ chat: ChatSession, _ id: UUID, model: String, raw: String,
                                retry: TurnRetryInput?) {
        chat.transcript.updateMessage(id: id) {
            $0.retryInput = retry
            $0.turnError = TurnFailure(model: model, raw: raw, canRetry: retry != nil)
            return true
        }
    }
}
