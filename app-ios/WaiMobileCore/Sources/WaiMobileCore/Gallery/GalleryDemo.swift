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
                              preview: "已提交 fix(export)：金额列固定两位小数", updatedAtMs: ago(3)),
            BridgeSessionInfo(targetId: "ticket-release-notes", role: .bot, title: "写发版说明", busy: false,
                              phase: "awaitingUser", preview: "等你确认 git push origin release/1.4",
                              ticketId: "T-0412", ticketStage: "needs_you/answer", updatedAtMs: ago(6)),
            BridgeSessionInfo(targetId: "research-pricing", role: .research, title: "竞品定价调研", busy: true,
                              phase: "running", preview: "四个成员在查，已读 23 个网页", updatedAtMs: ago(1)),
            BridgeSessionInfo(targetId: "side-kyoto", role: .side, title: "京都旅行", busy: false,
                              phase: "awaitingUser", preview: "住河原町还是祇园？", updatedAtMs: ago(12)),
            BridgeSessionInfo(targetId: "side-headphones", role: .side, title: "降噪耳机对比", busy: false,
                              phase: "idle", preview: "三款的对比表整理好了", unread: true, updatedAtMs: ago(42)),
            BridgeSessionInfo(targetId: "job-digest", role: .job, title: "每日简报", busy: false, phase: "idle",
                              preview: "今天有 3 封要回的邮件", updatedAtMs: ago(180)),
        ]
        let approval = BridgeApprovalDTO(
            id: UUID(uuidString: "5E1A0C1E-0000-4000-8000-000000000001")!, kind: "command",
            command: "git push origin release/1.4", cwd: "~/Projects/aurora",
            reason: "发版说明写好了，推到 release 分支触发构建",
            targetId: "ticket-release-notes", sourceName: "写发版说明", createdAtMs: ago(6))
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
            id: "held-1", target: "pages/projects/aurora iCloud 同步.md", title: "aurora iCloud 同步",
            agent: "claude-code", summaryExcerpt: "补充了冲突合并的规则和离线队列的上限",
            changedLater: false, createdAtMs: ago(25))
        let external = BridgeExternalAgentDTO(
            id: "ext-1", source: "codex", agentName: "Codex", place: "aurora", waitingFor: "等你确认是否升级依赖")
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
            BridgeHistoryMessage(role: "user", text: "aurora 导出 CSV 时，金额列偶尔会丢掉小数，帮我查一下",
                                 createdAtMs: ago(9)),
            BridgeHistoryMessage(role: "assistant", text: """
                找到了。`CSVWriter` 用的 `NumberFormatter` 没有固定小数位，金额是整数时会写成 `12`，\
                导入记账软件时这一列就被当成整数。

                改法是把小数位固定成两位：

                ```swift
                formatter.minimumFractionDigits = 2
                formatter.maximumFractionDigits = 2
                ```

                `swift test --filter CSVWriterTests` 已经全部通过。要提交吗？
                """, createdAtMs: ago(7)),
            BridgeHistoryMessage(role: "user", text: "提交吧", createdAtMs: ago(4)),
            BridgeHistoryMessage(role: "assistant", text: "已提交 **fix(export): 金额列固定两位小数**，一共改了 2 个文件。",
                                 createdAtMs: ago(3)),
        ]
        let archive = [
            BridgeArchiveEntry(threadId: "a1", title: "SwiftData 迁移方案", subtitle: "旧模型分三步迁移",
                               updatedAtMs: ago(60 * 26), live: false),
            BridgeArchiveEntry(threadId: "a2", title: "App Store 截图文案", subtitle: "五张图的标题与副标题",
                               updatedAtMs: ago(60 * 50), live: false),
            BridgeArchiveEntry(threadId: "a3", title: "周末露营装备清单", subtitle: "按重量排好了",
                               updatedAtMs: ago(60 * 98), live: false),
        ]
        return [
            .snapshot(snapshot),
            .history(targetId: mainTargetId, messages: history),
            .activity(targetId: "research-pricing", title: nil, phase: "running",
                      text: "四个成员在查，已读 23 个网页", lockText: nil),
            .archiveList(archive, firstPage: true, hasMore: false),
        ]
    }
}
#endif
