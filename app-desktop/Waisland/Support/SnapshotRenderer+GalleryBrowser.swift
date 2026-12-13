import AppKit
import CEFBridge

/// README 图集里的内置浏览器:主会话让 WAI 去看本地预览的定价页,右侧面板是真的 Chromium 标签。
/// 只在出图脚本给了临时资料目录与本地网页地址时出图;网页内容由内核自己的 DevTools 截图贴回标签区。
extension SnapshotRenderer {
    @MainActor
    static func galleryBrowser(dir: URL) {
        guard wanted("gallery-browser") else { return }
        guard BrowserRuntime.isSnapshotBrowser, WAICEFRuntime.isAvailable,
              let site = ProcessInfo.processInfo.environment["WAI_GALLERY_SITE"],
              let url = URL(string: site + "/pricing.html") else {
            FileHandle.standardError.write("gallery-browser: 缺浏览器内核或网页地址,跳过\n".data(using: .utf8)!)
            return
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-browser-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        defaults.set(560, forKey: DesktopRightDock.widthKey)
        defer { defaults.set(savedWidth, forKey: DesktopRightDock.widthKey) }

        let now = Date()
        let center = SessionCenter(botCluster: BotCluster(directory: scratch))
        center.mainChat.messages = galleryBrowserTranscript(now: now)
        let navigation = DesktopNavigation()
        let services = DesktopServices(liveAgents: LiveAgentRegistry(originatorReader: { _ in nil }),
                                       wikiHeld: WikiHeldQueue(sources: .fixed([]), items: []),
                                       sideChats: .fixed([]))
        let surface = SurfaceState(center: center)
        let controller = DesktopWindowViewController(surface: surface, navigation: navigation,
                                                     services: services) { _ in }
        let window = MainWindow.make(contentViewController: controller)
        // 会话栏留够宽,输入框底栏的模型名不被折叠
        window.setContentSize(NSSize(width: 1440, height: MainWindow.defaultContentSize.height))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        window.repositionTrafficLights()

        navigation.rightPanel.open(.web(url))
        guard let tab = navigation.rightPanel.tabs.last else { return }
        let session = navigation.rightPanel.browserSession(for: tab)
        let start = Date()
        while Date().timeIntervalSince(start) < 20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            if session.browser != nil, session.currentURL != nil, !session.isLoading,
               Date().timeIntervalSince(start) > 2 { break }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        guard let host = session.browser?.hostView, let page = galleryPageScreenshot(session) else {
            FileHandle.standardError.write("gallery-browser: 网页截图失败\n".data(using: .utf8)!)
            return
        }
        guard let frameView = window.contentView?.superview, let rep = renderWindow(window) else { return }
        var area = host.convert(host.bounds, to: frameView)
        if frameView.isFlipped { area.origin.y = frameView.bounds.height - area.maxY }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        page.draw(in: area)
        NSGraphicsContext.restoreGraphicsState()
        // 去掉侧边栏,只留会话与右侧面板
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let scale = CGFloat(rep.pixelsWide) / frameView.bounds.width
        let left = find(DesktopSessionPaneNSView.self, in: frameView).map { $0.convert($0.bounds, to: frameView).minX } ?? 0
        let crop = CGRect(x: left * scale, y: 0, width: CGFloat(rep.pixelsWide) - left * scale, height: CGFloat(rep.pixelsHigh))
        guard let image = rep.cgImage?.cropping(to: crop) else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent("gallery-browser.png"))
    }

    @MainActor
    private static func galleryPageScreenshot(_ session: BrowserSession) -> NSImage? {
        final class Box { var image: NSImage?; var done = false }
        let box = Box()
        Task { @MainActor in
            let result = try? await session.cdp.call("Page.captureScreenshot", ["format": "png"], timeout: 20)
            if let data = (result?["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                box.image = NSImage(data: data)
            }
            box.done = true
        }
        let deadline = Date().addingTimeInterval(25)
        while !box.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return box.image
    }

    private static func galleryBrowserTranscript(now: Date) -> [ChatMessage] {
        func at(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }
        let steps = [
            AgentStep(id: "w1", title: "打开 localhost 上的定价页", state: .done),
            AgentStep(id: "w2", title: "读取网页正文", state: .done),
            AgentStep(id: "w3", title: "读取 docs/定价页设计稿.md", state: .done),
        ]
        return [
            ChatMessage(role: .user, text: "本地预览的定价页改好了，帮我对一下设计稿", createdAt: at(4)),
            ChatMessage(role: .assistant, text: """
                对了一遍，有两处和设计稿不一样：

                1. 专业版年付写的是 **¥168 / 年**，设计稿是 **¥158 / 年**。
                2. 「省 20%」标签压在了价格上，设计稿里它在价格下面单独一行。

                其余的文案、三档顺序和按钮颜色都对得上。要我直接改 `pricing.html` 吗？
                """, steps: steps, createdAt: at(3), finishedAt: at(2)),
        ]
    }
}
