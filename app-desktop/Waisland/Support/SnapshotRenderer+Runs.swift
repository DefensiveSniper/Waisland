import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 右侧运行详情的五种样子,产物名以 `panel-run-` 开头:主会话任务在跑、刚启动、跑完、
    /// 没跑成(带重试)、中途停了。数据全是合成的,不读任务表。
    @MainActor
    static func snapshotRuns(dir: URL) {
        let now = Date()
        let shots: [(String, LiveRun)] = [
            ("panel-run-job-running", sampleJobRun(now: now, startedAt: now.addingTimeInterval(-161))),
            ("panel-run-starting", sampleStartingRun(now: now)),
            ("panel-run-done", sampleDoneRun(now: now)),
            ("panel-run-failed", sampleFailedRun(now: now)),
            ("panel-run-stopped", sampleStoppedRun(now: now)),
        ]
        guard shots.contains(where: { wanted($0.0) }) else { return }
        RunTracker.shared.preview(shots.map(\.1))
        for (name, run) in shots {
            capturePanel(name: name, dir: dir, expectsWebView: false, settle: 1.2) { model in
                model.open(.detail(.run(key: run.key, title: run.title)))
            }
        }
    }

    /// 一步:用内核推来的 item 原样成行,与岛同一套词表
    private static func step(_ item: [String: Any], completed: Bool, at: Date) -> RunStep? {
        AppServerBridge.stepSnapshot(forItem: item, completed: completed).map { RunStep($0, at: at) }
    }

    private static func thinking(_ id: String, _ text: String, at: Date) -> RunStep? {
        step(["type": "reasoning", "id": id, "summary": [text], "content": [String]()], completed: true, at: at)
    }

    private static func mcp(_ id: String, tool: String, args: [String: Any], completed: Bool, failed: Bool = false,
                            at: Date) -> RunStep? {
        step(["type": "mcpToolCall", "id": id, "server": "wai", "tool": tool, "arguments": args,
              "status": failed ? "failed" : (completed ? "completed" : "inProgress")], completed: completed, at: at)
    }

    private static func command(_ id: String, _ text: String, at: Date) -> RunStep? {
        step(["type": "commandExecution", "id": id, "command": text, "status": "completed", "exitCode": 0],
             completed: true, at: at)
    }

    /// 主会话上的「主动检查」:想过一次、读过活动,正在查日历
    static func sampleJobRun(now: Date, startedAt: Date) -> LiveRun {
        var run = LiveRun(key: LiveRun.jobKey(jobID: ScheduledJob.proactiveCheckID, startedAt: startedAt), kind: .job,
                          title: "主动检查", model: "gemini-4-hydrogen-xhigh", startedAt: startedAt,
                          outcome: .running, lastProgressAt: now.addingTimeInterval(-22))
        run.steps = [
            thinking("j1", "先看最近两小时在做什么", at: startedAt.addingTimeInterval(3)),
            mcp("j2", tool: "activity_recent", args: ["hours": 2], completed: true, at: startedAt.addingTimeInterval(12)),
            thinking("j3", "下午有组会，看看今天的日程", at: startedAt.addingTimeInterval(31)),
            mcp("j4", tool: "calendar_list", args: ["range": "today"], completed: false, at: now.addingTimeInterval(-22)),
        ].compactMap { $0 }
        run.activity = run.steps.last.map { .tool($0.summary) }
        run.prompt = "看最近的活动和日程，有值得说的才用 tell_user 开口；没有就直接结束。要给下次留笔记就改这条任务的 scratch。"
        return run
    }

    static func sampleStartingRun(now: Date) -> LiveRun {
        var run = LiveRun(key: LiveRun.jobKey(jobID: "fixture-start", startedAt: now.addingTimeInterval(-4)), kind: .job,
                          title: "每日论文速递", model: "gemini-4-hydrogen-xhigh",
                          startedAt: now.addingTimeInterval(-4), outcome: .running, lastProgressAt: now)
        run.activity = .starting
        return run
    }

    static func sampleDoneRun(now: Date) -> LiveRun {
        let start = now.addingTimeInterval(-3600)
        var run = LiveRun(key: LiveRun.jobKey(jobID: "fixture-done", startedAt: start), kind: .job, title: "主动检查",
                          model: "gemini-4-hydrogen-xhigh", startedAt: start, finishedAt: start.addingTimeInterval(185),
                          outcome: .done, lastProgressAt: start.addingTimeInterval(185))
        var steps: [RunStep] = []
        for index in 0..<9 {
            let at = start.addingTimeInterval(Double(index) * 20)
            let tool = index % 2 == 0 ? "calendar_list" : "activity_recent"
            let made: RunStep? = index % 3 == 0
                ? thinking("d\(index)", "看看下一步要查什么", at: at)
                : mcp("d\(index)", tool: tool, args: [:], completed: true, at: at)
            if let made { steps.append(made) }
        }
        run.steps = steps
        run.reply = "下午 2 点的组会还没准备材料。上周的实验数据在 results/ 里，要我先整理成两页吗？"
        run.prompt = "看最近的活动和日程，有值得说的才用 tell_user 开口；没有就直接结束。"
        return run
    }

    static func sampleFailedRun(now: Date) -> LiveRun {
        let start = now.addingTimeInterval(-20 * 60)
        var run = LiveRun(key: LiveRun.jobKey(jobID: "fixture-papers", startedAt: start), kind: .job,
                          title: "每日论文速递", model: "gemini-4-hydrogen-xhigh", startedAt: start,
                          finishedAt: start.addingTimeInterval(41), outcome: .failed, lastProgressAt: start.addingTimeInterval(41))
        run.steps = [
            step(["type": "webSearch", "id": "f1", "query": "arxiv cs.CL today"], completed: true, at: start.addingTimeInterval(9)),
            mcp("f2", tool: "web_fetch", args: ["url": "https://arxiv.org/list/cs.CL/new"], completed: true,
                at: start.addingTimeInterval(27)),
            mcp("f3", tool: "summarize", args: [:], completed: true, failed: true, at: start.addingTimeInterval(41)),
        ].compactMap { $0 }
        run.error = "unexpected status 503 Service Unavailable: auth_unavailable: no auth available (providers=antigravity)"
        return run
    }

    static func sampleStoppedRun(now: Date) -> LiveRun {
        let start = now.addingTimeInterval(-2 * 3600)
        var run = LiveRun(key: LiveRun.jobKey(jobID: "fixture-stopped", startedAt: start), kind: .job,
                          title: "整理下载文件夹", model: "gemini-4-hydrogen-xhigh", startedAt: start, outcome: .stopped,
                          lastProgressAt: start.addingTimeInterval(23 * 60 + 10))
        run.steps = [
            command("s1", "ls ~/Downloads", at: start.addingTimeInterval(2)),
            thinking("s2", "按扩展名分好类，先列个清单给你看", at: start.addingTimeInterval(40)),
            command("s3", "mkdir -p ~/Downloads/归档", at: start.addingTimeInterval(23 * 60 + 10)),
        ].compactMap { $0 }
        run.stoppedByUser = true
        return run
    }
}
