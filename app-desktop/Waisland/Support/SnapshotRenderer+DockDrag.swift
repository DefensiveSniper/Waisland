import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 拖右侧面板左缘到放大(`dock-drag`):按真的鼠标事件拖一遍,逐帧打印面板左缘、正文位置与是否放大,
    /// 并拍跟手、盖住、放大、拖回、弹回、还原各一张。数据全部写进临时目录。
    /// 离屏时网页报自己不可见,放大还原过几次后代码预览会拍成空白,不代表真窗口里是空的。
    @MainActor
    static func snapshotDockDrag(dir: URL) {
        guard wanted("dock-drag") else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-dock-drag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "wai-dock-drag-\(UUID().uuidString)"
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
        let panel = navigation.rightPanel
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
        window.setContentSize(NSSize(width: 1400, height: 860))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
        }
        func edge() -> NSView? {
            window.contentView.flatMap { findView(named: "EdgeView", in: $0) }
        }
        func shot(_ name: String) {
            window.repositionTrafficLights()
            guard let frameView = window.contentView?.superview else { return }
            frameView.layoutSubtreeIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("dock-drag-\(name).png"))
        }
        func report() -> String {
            guard let content = window.contentView else { return "" }
            let edgeX = edge().map { String(format: "%.1f", $0.convert($0.bounds, to: nil).minX) } ?? "无"
            let text = all(SubmittableTextView.self, in: content).first.map {
                let frame = $0.convert($0.bounds, to: nil)
                return String(format: "%.1f+%.0f", frame.minX, frame.width)
            } ?? "无"
            return "左缘 \(edgeX)  输入框 \(text)  存宽 \(Int(defaults.double(forKey: DesktopRightDock.widthKey)))"
                + (panel.isMaximized ? "  放大" : "") + (panel.coversMain ? " 盖满" : "")
        }
        func trace(_ label: String, _ seconds: Double) {
            let start = Date()
            var last = ""
            while Date().timeIntervalSince(start) < seconds {
                wait(1.0 / 60)
                window.contentView?.layoutSubtreeIfNeeded()
                let line = report()
                if line != last { print(String(format: "\(label) %.3f  ", Date().timeIntervalSince(start)) + line) }
                last = line
            }
        }
        var held: NSView?
        func send(_ type: NSEvent.EventType, x: CGFloat) {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 400), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: held = edge(); held?.mouseDown(with: event)
            case .leftMouseDragged: held?.mouseDragged(with: event)
            default: held?.mouseUp(with: event)
            }
        }
        func press() -> CGFloat {
            let x = edge().map { $0.convert($0.bounds, to: nil).minX } ?? 0
            send(.leftMouseDown, x: x)
            return x
        }
        func pull(_ label: String, from: CGFloat, to: CGFloat, step: CGFloat = 40) {
            var x = from
            while abs(x - to) > 0.5 {
                x += max(-step, min(step, to - x))
                send(.leftMouseDragged, x: x)
                wait(1.0 / 60)
                window.contentView?.layoutSubtreeIfNeeded()
                print("\(label) 鼠标 \(Int(x))  " + report())
            }
        }

        let leading = DesktopSidebar.width
        navigation.page = .session
        let router = TranscriptLinkRouter(baseDirectories: [URL(fileURLWithPath: AppPaths.devRoot)], panel: panel)
        _ = router.openInlineCode("tools/ticket-smoke.py")
        wait(1.5)
        print("开始 " + report())
        // 收展右侧面板:验证整块水平平移且会话区同帧联动,拍半程图核对
        panel.isCollapsed = true
        let slideStart = Date()
        var tookMid = false
        var lastSlide = ""
        while Date().timeIntervalSince(slideStart) < 0.45 {
            wait(1.0 / 120)
            window.contentView?.layoutSubtreeIfNeeded()
            let t = Date().timeIntervalSince(slideStart)
            let line = report()
            if line != lastSlide { print(String(format: "右收起 %.3f  ", t) + line) }
            lastSlide = line
            if !tookMid, t >= 0.14 {
                shot("0-slide-mid")
                tookMid = true
            }
        }
        panel.isCollapsed = false
        trace("右展开", 0.45)
        var x = press()
        pull("跟手", from: x, to: leading + 370)
        shot("1-follow")
        pull("盖住", from: leading + 370, to: leading + 190, step: 35)
        shot("2-cover")
        send(.leftMouseUp, x: leading + 190)
        trace("弹回", 0.4)
        shot("3-sprung")

        x = press()
        pull("再拖", from: x, to: leading + 120)
        trace("放大", 0.4)
        shot("4-maximized")
        pull("拖回", from: leading + 120, to: leading + 240, step: 30)
        trace("还原", 0.4)
        shot("5-dragged-back")
        pull("再放大", from: leading + 240, to: leading + 100)
        send(.leftMouseUp, x: leading + 100)   // 放大动画还没走完就松手
        trace("松手", 0.5)
        panel.isMaximized = false
        trace("点还原", 0.4)
        shot("6-restored")

        // 侧边栏收着时拖宽,再展开侧边栏:面板随展开让出来,不跳
        navigation.sidebarCollapsed = true
        wait(0.7)
        x = press()
        pull("收着拖", from: x, to: 340)
        send(.leftMouseUp, x: 340)
        wait(0.3)
        shot("7-collapsed-wide")
        navigation.sidebarCollapsed = false
        trace("展开侧边栏", 0.6)
        shot("8-sidebar-reopened")

        // 面板拉到头,其它三页都排得下
        for (page, name) in [(DesktopNavigation.Page.home, "home"), (.wiki, "wiki"), (.spaces, "spaces")] {
            navigation.page = page
            wait(1.0)
            print("\(name) " + report())
            shot("9-\(name)")
        }
    }

    private static func findView(named name: String, in view: NSView) -> NSView? {
        if String(describing: type(of: view)) == name { return view }
        for child in view.subviews {
            if let found = findView(named: name, in: child) { return found }
        }
        return nil
    }
}
