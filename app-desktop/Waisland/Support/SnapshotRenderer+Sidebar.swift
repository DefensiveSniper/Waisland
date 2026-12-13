import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 左侧面板收成胶囊(`sidebar-collapse`):真跑一遍收起与展开,打印每一帧会话记录与输入框的位置
    /// (首尾不该跳),再拍四个页面、右侧面板打开与放大、最窄窗口的收起样子。数据全部写进临时目录。
    @MainActor
    static func snapshotSidebarCollapse(dir: URL) {
        guard wanted("sidebar-collapse") else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-sidebar-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "wai-sidebar-snapshot-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        // 面板宽度钉在默认值,不读本机存档;拍完还原
        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        defaults.set(DesktopRightDock.defaultWidth, forKey: DesktopRightDock.widthKey)
        defer { defaults.set(savedWidth, forKey: DesktopRightDock.widthKey) }

        let now = Date()
        writeWikiFixture(root: scratch.appendingPathComponent("wiki"), now: now)
        writeSpacesFixture(root: scratch.appendingPathComponent("spaces"))
        let fixture = homeFixture(ticketsDir: scratch.appendingPathComponent("tickets"), suite: suite, now: now)
        fixture.center.mainChat.pendingApproval = nil
        fixture.center.mainChat.messages = dockTranscript(page: scratch)
        let surface = SurfaceState(center: fixture.center)
        surface.switchTo(fixture.center.mainChat)
        let navigation = DesktopNavigation()
        navigation.wikiLibrary.root = scratch.appendingPathComponent("wiki")
        navigation.wikiLibrary.refreshNow()
        navigation.spaces.root = scratch.appendingPathComponent("spaces")
        navigation.spaces.refreshNow()
        let root = DesktopRootView(surface: surface, navigation: navigation) { _ in }
            .environmentObject(fixture.services)
            .environment(\.homeBoardSources, homeSources(now: now))
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func shot(_ name: String) {
            window.repositionTrafficLights()
            guard let frameView = window.contentView?.superview else { return }
            frameView.layoutSubtreeIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("sidebar-collapse-\(name).png"))
        }
        func report() -> String {
            func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
                (view as? T).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
            }
            guard let content = window.contentView else { return "" }
            return all(NSTextView.self, in: content).filter { $0.bounds.width > 200 }.suffix(3).map {
                let frame = $0.convert($0.bounds, to: nil)
                return String(format: "%.1f+%.0f", frame.minX, frame.width)
            }.joined(separator: "  ")
        }
        func trace(_ label: String, seconds: Double, shots: [(Double, String)] = []) {
            let start = Date()
            var last = "", pending = shots
            while Date().timeIntervalSince(start) < seconds {
                wait(1.0 / 120)
                window.contentView?.layoutSubtreeIfNeeded()
                let line = report(), t = Date().timeIntervalSince(start)
                if line != last { print(String(format: "\(label) %.3f  ", t) + line) }
                last = line
                if let next = pending.first, t >= next.0 {
                    shot(next.1)
                    pending.removeFirst()
                }
            }
        }

        navigation.page = .session
        wait(1.0)
        shot("session-open")
        print("收起前 " + report())
        navigation.sidebarCollapsed = true
        trace("收起", seconds: 0.7)
        shot("session")
        navigation.sidebarCollapsed = false
        trace("展开", seconds: 0.7)
        shot("session-reopened")
        // 单独再跑一遍拍半程:截图会拖慢主线程,不混进上面的位置记录
        navigation.sidebarCollapsed = true
        trace("半程", seconds: 0.7, shots: [(0.1, "mid1"), (0.2, "mid2")])
        // 动画中途折返
        navigation.sidebarCollapsed = false
        trace("折返", seconds: 0.15)
        navigation.sidebarCollapsed = true
        trace("折返", seconds: 0.7)
        navigation.page = .home
        wait(1.0)
        shot("home")
        navigation.page = .wiki
        wait(0.8)
        shot("wiki")
        navigation.page = .spaces
        wait(0.8)
        shot("spaces")
        navigation.page = .session
        let router = TranscriptLinkRouter(baseDirectories: [URL(fileURLWithPath: AppPaths.devRoot)],
                                          panel: navigation.rightPanel)
        _ = router.openInlineCode("tools/ticket-smoke.py")
        wait(1.5)
        shot("dock")
        navigation.rightPanel.isMaximized = true
        wait(0.6)
        shot("dock-maximized")
        navigation.sidebarCollapsed = false
        wait(0.7)
        shot("dock-maximized-open")
        navigation.sidebarCollapsed = true
        wait(0.7)
        navigation.rightPanel.isMaximized = false
        navigation.isFullScreen = true
        wait(0.6)
        shot("fullscreen")
        navigation.isFullScreen = false
        navigation.rightPanel.isCollapsed = true
        window.setContentSize(MainWindow.minimumContentSize)
        wait(0.6)
        shot("narrow")
    }
}
