import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 右侧面板的四个入口(`desktop-panel-entries`)与「后台任务」面板(`desktop-bg-tasks`,从后台命令卡点进来的样子)
    @MainActor
    static func snapshotBackgroundTasks(dir: URL) {
        let names = ["desktop-panel-entries", "desktop-bg-tasks"]
        guard names.contains(where: wanted) else { return }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("wai-bg-tasks-\(UUID().uuidString)", isDirectory: true)
        let threadID = "snapshot-\(UUID().uuidString)"
        guard let testLog = BackgroundTaskLog.url(threadID: threadID, processID: "1001"),
              let waitLog = BackgroundTaskLog.url(threadID: threadID, processID: "1002") else { return }
        defer {
            try? fm.removeItem(at: scratch)
            try? fm.removeItem(at: testLog.deletingLastPathComponent())
        }
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try? fm.createDirectory(at: testLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "running 1284 tests\ntest config::load ... ok\ntest session::input_queue ... ok\ntest session::turn ... ok\n"
            .write(to: testLog, atomically: true, encoding: .utf8)
        try? "已下载 17.9 GB，共 31.2 GB\r已下载 18.4 GB，共 31.2 GB".write(to: waitLog, atomically: true, encoding: .utf8)

        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        defaults.set(DesktopRightDock.defaultWidth, forKey: DesktopRightDock.widthKey)
        defer { defaults.set(savedWidth, forKey: DesktopRightDock.widthKey) }

        let center = SessionCenter(botCluster: BotCluster(directory: scratch.appendingPathComponent("workers")))
        let chat = center.mainChat
        chat.dormantThreadID = threadID
        let now = Date()
        func ended(_ id: String, _ title: String, _ command: String, _ session: String, ago: TimeInterval,
                   took: TimeInterval, _ status: BackgroundTaskRecord.Status, tail: String?) -> BackgroundTaskRecord {
            var record = BackgroundTaskRecord(id: id, title: title, command: command, sessionTitle: session,
                                              startedAt: now.addingTimeInterval(-ago - took))
            record.endedAt = now.addingTimeInterval(-ago)
            record.duration = took
            record.status = status
            record.exitCode = status == .failed ? 1 : 0
            record.stoppedByUser = status == .stopped
            record.tail = tail
            return record
        }
        let past = [
            ended("e1", "打包应用", "./build-app.sh", "主会话", ago: 900, took: 111, .completed, tail: "Build complete"),
            ended("e2", "同步训练数据", "rsync -av data/ server:/data/", "模型部署", ago: 2600, took: 8, .failed,
                  tail: "rsync: connection unexpectedly closed"),
            ended("e3", "本地预览服务", "npm run dev", "网页改版", ago: 9000, took: 750, .stopped,
                  tail: "Local: http://localhost:5173/"),
            ended("e4", "等待接口恢复", "until curl -sf localhost:3000; do sleep 5; done", "主会话", ago: 88000, took: 600,
                  .timeout, tail: nil),
        ]
        let file = scratch.appendingPathComponent("records.json")
        try? JSONEncoder().encode(past).write(to: file)
        center.backgroundTasks.attach(file: file)

        func running(_ id: String, _ title: String, _ command: String, pid: String, ago: TimeInterval) -> AgentStep {
            var step = AgentStep(id: id, title: title, detail: command, state: .background)
            step.kind = .command
            step.processID = pid
            step.startedAt = now.addingTimeInterval(-ago)
            return step
        }
        let steps = [
            running("b2", "等待模型下载完成", "until test -f model.done; do sleep 5; done", pid: "1002", ago: 1512),
            running("b1", "运行完整测试", "cargo test --profile release-fast -p wai-core --lib", pid: "1001", ago: 46),
        ]
        chat.messages = [ChatMessage(role: .user, text: "跑一遍完整测试，模型下载好了告诉我"),
                         ChatMessage(role: .assistant, text: "两条命令都放到后台了，跑完我会接着处理。", steps: steps)]
        chat.backgroundCommands = ["b1", "b2"]
        for step in steps { center.backgroundTasks.observe(step, in: chat, backgrounded: true) }

        BackgroundCommandDockNSView.forceExpandForSnapshot = true
        defer { BackgroundCommandDockNSView.forceExpandForSnapshot = false }
        let navigation = DesktopNavigation()
        let controller = DesktopWindowViewController(surface: SurfaceState(center: center), navigation: navigation,
                                                     services: DesktopServices()) { _ in }
        let window = MainWindow.make(contentViewController: controller)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func shot(_ name: String) {
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            guard wanted(name), let frame = window.contentView?.superview,
                  let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        navigation.rightPanel.isCollapsed = false
        shot(names[0])
        navigation.rightPanel.openBackgroundTasks(focus: BackgroundTaskStore.key("b1", in: chat))
        shot(names[1])
    }
}
