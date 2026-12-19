#if DEBUG
import Foundation

/// README 图集用的虚构数据：带 `-WaiGalleryDemo` 启动时，iPhone 与手表不连中转，直接回放这组事件。
public enum GalleryDemo {
    public static let launchArgument = "-WaiGalleryDemo"

    public static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    public static let mainTargetId = "main"

    public static func events(nowMs: Int64) -> [IslandEvent] {
        func ago(_ minutes: Double) -> Int64 { nowMs - Int64(minutes * 60_000) }
        let sessions = [
            BridgeSessionInfo(targetId: mainTargetId, role: .main, title: "主会话", busy: false, phase: "idle",
                              preview: "周三晚上留给游泳，周四去看展", updatedAtMs: ago(3)),
            BridgeSessionInfo(targetId: "ticket-pottery", role: .bot, title: "陶艺体验课", busy: false,
                              phase: "awaitingUser", preview: "等你确认给陶艺教室的邮件",
                              ticketId: "T-0412", ticketStage: "needs_you/answer", updatedAtMs: ago(6)),
            BridgeSessionInfo(targetId: "research-hiking", role: .research, title: "周末徒步路线", busy: true,
                              phase: "running", preview: "四个成员在查，已读 23 个网页", updatedAtMs: ago(1)),
            BridgeSessionInfo(targetId: "side-kyoto", role: .side, title: "京都旅行", busy: false,
                              phase: "awaitingUser", preview: "住河原町还是祇园？", updatedAtMs: ago(12)),
            BridgeSessionInfo(targetId: "side-headphones", role: .side, title: "降噪耳机对比", busy: false,
                              phase: "idle", preview: "三款的对比表整理好了", unread: true, updatedAtMs: ago(42)),
            BridgeSessionInfo(targetId: "job-digest", role: .job, title: "每日简报", busy: false, phase: "idle",
                              preview: "今天有 3 封要回的邮件", updatedAtMs: ago(180)),
        ]
        let approval = BridgeApprovalDTO(
            id: UUID(uuidString: "5E1A0C1E-0000-4000-8000-000000000001")!, kind: "mcp",
            command: "发送邮件", emailPreview: BridgeEmailPreview(
                to: ["hi@example.org"], subject: "周六的陶艺课", bodyExcerpt: "下午场还有两个名额吗？"),
            targetId: "ticket-pottery", sourceName: "陶艺体验课", createdAtMs: ago(6))
        let question = BridgeUserInputDTO(
            id: UUID(uuidString: "5E1A0C1E-0000-4000-8000-000000000002")!, targetId: "side-kyoto",
            sourceName: "京都旅行",
            questions: [BridgeUserInputQuestion(
                id: "stay", header: "四月京都行程", question: "住河原町还是祇园？",
                options: [
                    BridgeUserInputOption(label: "河原町", description: "离车站近，晚上吃饭方便"),
                    BridgeUserInputOption(label: "祇园", description: "清晨散步去八坂神社和花见小路"),
                ])],
            createdAtMs: ago(12))
        let held = BridgeWikiHeldDTO(
            id: "held-1", target: "pages/topics/京都散步路线.md", title: "京都散步路线",
            agent: "claude-code", summaryExcerpt: "补充了沿鸭川散步的路线和沿途的咖啡店",
            changedLater: false, createdAtMs: ago(25))
        let external = BridgeExternalAgentDTO(
            id: "ext-1", source: "codex", agentName: "Codex", place: "相册", waitingFor: "等你确认重复照片")
        let run = BridgeLiveRunDTO(
            key: "run-inbox", targetId: "job-digest", title: "整理收件箱", outcome: "running",
            line: "正在读第 12 封邮件", lockLine: "整理收件箱：第 12 封邮件", stepCount: 14,
            startedAtMs: ago(4), stalled: false)
        let snapshot = BridgeSnapshot(
            sessions: sessions,
            needsYou: BridgeNeedsYouSnapshot(approvals: [approval], questions: [question], stuckTickets: [],
                                             wikiHeld: [held], external: [external]),
            liveRuns: [run], serverTimeMs: nowMs)
        let history = [
            BridgeHistoryMessage(role: "user", text: "周三晚上还能去看展吗？", createdAtMs: ago(9)),
            BridgeHistoryMessage(role: "assistant", text: "周三 19:00 有游泳课。周四晚上空着，要把看展安排在周四吗？",
                                 createdAtMs: ago(7)),
            BridgeHistoryMessage(role: "user", text: "好，周四六点半。", createdAtMs: ago(4)),
            BridgeHistoryMessage(role: "assistant", text: "已把看展加到周四 **18:30**。周三晚上留给游泳。",
                                 createdAtMs: ago(3)),
        ]
        let archive = [
            BridgeArchiveEntry(threadId: "a1", title: "西湖边的咖啡店", subtitle: "安静、有露台的三家",
                               updatedAtMs: ago(60 * 26), live: false),
            BridgeArchiveEntry(threadId: "a2", title: "春季书单", subtitle: "从上个月的读书笔记里选了五本",
                               updatedAtMs: ago(60 * 50), live: false),
            BridgeArchiveEntry(threadId: "a3", title: "周末露营装备清单", subtitle: "按重量排好了",
                               updatedAtMs: ago(60 * 98), live: false),
        ]
        return [
            .snapshot(snapshot),
            .history(targetId: mainTargetId, messages: history),
            .activity(targetId: "research-hiking", title: nil, phase: "running",
                      text: "四个成员在查，已读 23 个网页", lockText: nil),
            .archiveList(archive, firstPage: true, hasMore: false),
        ]
    }
}
#endif
