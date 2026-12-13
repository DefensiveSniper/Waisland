import Foundation

/// 锁屏与灵动岛实时活动阶段（严格映射 WAI Pantone 四状态语义色）。
public enum WaiLiveActivityPhase: String, Codable, Hashable, Sendable {
    case waitingApproval
    case waitingInput
    case waitingAttention
    case running
    case done
    case failed
}

/// 锁屏与灵动岛解锁后的可执行快捷动作（仅含最小标识与短文案，不含命令行或敏感路径）。
public enum WaiLiveActivityQuickAction: Codable, Hashable, Sendable {
    case none
    case approval(id: UUID, isResolving: Bool)
    case twoChoice(requestId: UUID, questionId: String, optionA: String, optionB: String)
    case wikiHeld(id: String, isResolving: Bool)
}

/// 跨进程共享的脱敏实时活动快照：由主 App 归约下发，Widget Extension 零网络直接渲染。
public struct WaiLiveActivitySnapshot: Codable, Hashable, Sendable {
    public let phase: WaiLiveActivityPhase
    public let caption: String
    public let lockLine: String
    public let pendingCount: Int
    public let runningCount: Int
    public let startedAt: Date
    public let quickAction: WaiLiveActivityQuickAction

    public init(
        phase: WaiLiveActivityPhase,
        caption: String,
        lockLine: String,
        pendingCount: Int,
        runningCount: Int,
        startedAt: Date,
        quickAction: WaiLiveActivityQuickAction
    ) {
        self.phase = phase
        self.caption = caption
        self.lockLine = lockLine
        self.pendingCount = pendingCount
        self.runningCount = runningCount
        self.startedAt = startedAt
        self.quickAction = quickAction
    }

    public static let terminalLingerSeconds: TimeInterval = 120

    /// 按统一优先级（审批 > 问答/凭证 > 受阻工单 > 待收录投稿 > 运行中）派生锁屏脱敏快照。
    public static func derive(
        inbox: BridgeInboxState,
        transcripts: BridgeTranscriptReducer,
        now: Date = Date(),
        existingStartedAt: Date? = nil
    ) -> WaiLiveActivitySnapshot? {
        let pending = inbox.pendingCount
        let runningRuns = inbox.liveRuns.filter { $0.outcome == "running" }
        let busySessions = inbox.sessions.filter { $0.busy && $0.role != .job }
        let runningCount = runningRuns.count + busySessions.count
        let start = existingStartedAt ?? now

        if let approval = inbox.approvals.first {
            let lockLine: String
            if approval.emailPreview != nil {
                lockLine = "等待邮件发送审批"
            } else if approval.kind == "command" {
                lockLine = "等待命令执行审批"
            } else {
                lockLine = "等待操作权限审批"
            }
            return WaiLiveActivitySnapshot(
                phase: .waitingApproval,
                caption: sanitizeShort(approval.sourceName, fallback: "WAI 主会话", maxLength: 18),
                lockLine: lockLine,
                pendingCount: pending,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .approval(id: approval.id, isResolving: inbox.isResolvingApproval(approval.id))
            )
        }

        if let question = inbox.visibleQuestions.first {
            let caption = sanitizeShort(question.sourceName, fallback: "WAI 主会话", maxLength: 18)
            if question.restrictedOnMobile {
                return WaiLiveActivitySnapshot(
                    phase: .waitingInput,
                    caption: caption,
                    lockLine: "需要回 Mac 安全输入凭证",
                    pendingCount: pending,
                    runningCount: runningCount,
                    startedAt: start,
                    quickAction: .none
                )
            }
            if question.questions.count == 1,
               let q = question.questions.first,
               q.options.count == 2 {
                let optA = sanitizeShort(q.options[0].label, fallback: "选项一", maxLength: 12)
                let optB = sanitizeShort(q.options[1].label, fallback: "选项二", maxLength: 12)
                return WaiLiveActivitySnapshot(
                    phase: .waitingInput,
                    caption: caption,
                    lockLine: "等待你做出二选一决策",
                    pendingCount: pending,
                    runningCount: runningCount,
                    startedAt: start,
                    quickAction: .twoChoice(requestId: question.id, questionId: q.id, optionA: optA, optionB: optB)
                )
            }
            let count = max(1, question.questions.count)
            return WaiLiveActivitySnapshot(
                phase: .waitingInput,
                caption: caption,
                lockLine: count > 1 ? "等待回答 \(count) 个问题" : "等待你的回复",
                pendingCount: pending,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .none
            )
        }

        if let ticket = inbox.stuckTickets.first {
            return WaiLiveActivitySnapshot(
                phase: .waitingAttention,
                caption: sanitizeShort(ticket.title, fallback: "工单受阻", maxLength: 18),
                lockLine: "工单需要你的介入",
                pendingCount: pending,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .none
            )
        }

        if let held = inbox.wikiHeld.first {
            return WaiLiveActivitySnapshot(
                phase: .waitingAttention,
                caption: sanitizeShort(held.title, fallback: "知识库投稿", maxLength: 18),
                lockLine: inbox.wikiHeld.count > 1 ? "有 \(inbox.wikiHeld.count) 条知识库投稿待收录" : "等待确认知识库收录",
                pendingCount: pending,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .wikiHeld(id: held.id, isResolving: inbox.isResolvingWikiHeld(held.id))
            )
        }

        if let ext = inbox.externalAgents.first {
            return WaiLiveActivitySnapshot(
                phase: .waitingAttention,
                caption: sanitizeShort(ext.agentName, fallback: "外部智能体", maxLength: 18),
                lockLine: "外部智能体等待回 Mac 处理",
                pendingCount: pending,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .none
            )
        }

        if let run = runningRuns.first {
            return WaiLiveActivitySnapshot(
                phase: .running,
                caption: sanitizeShort(run.title, fallback: "定时任务", maxLength: 18),
                lockLine: sanitizeLockStep(run.line, fallback: "后台任务执行中"),
                pendingCount: 0,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .none
            )
        }

        if let session = busySessions.first {
            let transcript = transcripts.transcript(for: session.targetId)
            let runningStepIdx = transcript.steps.lastIndex(where: { $0.state == "running" })
            let stepLine: String
            if let idx = runningStepIdx {
                let title = sanitizeLockStep(transcript.steps[idx].title, fallback: "执行工具中")
                stepLine = "第 \(idx + 1) 步：\(title)"
            } else {
                stepLine = session.ticketStage == "working" ? "工单执行中" : "正在思考与处理"
            }
            return WaiLiveActivitySnapshot(
                phase: .running,
                caption: sanitizeShort(session.title, fallback: "WAI 主会话", maxLength: 18),
                lockLine: stepLine,
                pendingCount: 0,
                runningCount: runningCount,
                startedAt: start,
                quickAction: .none
            )
        }

        return nil
    }

    public static func terminal(
        caption: String,
        failed: Bool,
        startedAt: Date
    ) -> WaiLiveActivitySnapshot {
        WaiLiveActivitySnapshot(
            phase: failed ? .failed : .done,
            caption: sanitizeShort(caption, fallback: "WAI", maxLength: 18),
            lockLine: failed ? "执行遇到异常，点此查看" : "任务已完成",
            pendingCount: 0,
            runningCount: 0,
            startedAt: startedAt,
            quickAction: .none
        )
    }

    // 剥离路径与多余空白，避免锁屏摘要暴露本机目录结构或命令行参数。
    public static func sanitizeLockStep(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        if trimmed.contains("/") || trimmed.contains("~") || trimmed.contains(" --") || trimmed.contains("sudo ") {
            return fallback
        }
        return sanitizeShort(trimmed, fallback: fallback, maxLength: 22)
    }

    private static func sanitizeShort(_ raw: String, fallback: String, maxLength: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return fallback }
        if singleLine.count <= maxLength { return singleLine }
        return String(singleLine.prefix(maxLength - 1)) + "…"
    }
}
