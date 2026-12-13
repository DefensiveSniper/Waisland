import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 主窗口右侧面板停靠与链接打开的离屏图,产物名以 `dock-` 开头。
    /// 窗口先收着面板排好,再经链接路由把面板打开(走真实的展开动画),依次拍代码文件与本地网页。
    @MainActor
    static func snapshotDock(dir: URL) {
        let names = ["dock-main-panel-code", "dock-main-panel-web"]
        guard names.contains(where: wanted) else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-dock-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let page = writeBrowserFixture(in: scratch.appendingPathComponent("page", isDirectory: true))

        // 面板宽度钉在默认值,不读本机存档;拍完还原
        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        defaults.set(DesktopRightDock.defaultWidth, forKey: DesktopRightDock.widthKey)
        defer { defaults.set(savedWidth, forKey: DesktopRightDock.widthKey) }

        let center = SessionCenter(botCluster: BotCluster(directory: scratch.appendingPathComponent("workers")))
        center.mainChat.messages = dockTranscript(page: page)
        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let controller = DesktopWindowViewController(surface: surface, navigation: navigation,
                                                     services: DesktopServices()) { _ in }
        let window = MainWindow.make(contentViewController: controller)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))

        // 与点击同一条路:行内代码按工作目录解析,网页链接进浏览器标签
        let router = TranscriptLinkRouter(baseDirectories: [URL(fileURLWithPath: AppPaths.devRoot)],
                                          panel: navigation.rightPanel)
        _ = router.openInlineCode("tools/ticket-smoke.py")
        captureDockFrame(window, name: names[0], dir: dir)
        _ = router.openLink(page)
        captureDockFrame(window, name: names[1], dir: dir)
    }

    /// 前几轮把会话撑过一屏:面板展开后最后一条仍贴底可见,说明让出宽度没把滚动位置带走。
    static func dockTranscript(page: URL) -> [ChatMessage] {
        let earlier = (1...3).flatMap { round -> [ChatMessage] in
            [ChatMessage(role: .user, text: "第 \(round) 轮:冒烟脚本这一段在测什么?"),
             ChatMessage(role: .assistant, text: """
                 这一段起一个无界面的工单,等它进入空闲后插一句话,确认内核把插话并进了下一次模型请求。
                 随后读回会话记录,核对步骤顺序与收尾状态;中途任何一步超时都会打印当时的进程表与最后几行日志,
                 方便定位是内核没起来、插话被拒,还是记录没写盘。
                 """)]
        }
        return earlier + [
            ChatMessage(role: .user, text: "把工单的冒烟脚本给我看一眼，再打开桌面外壳的设计稿"),
            ChatMessage(role: .assistant, text: """
                冒烟脚本在 `tools/ticket-smoke.py`，开头的说明写了怎么起无界面实例、怎么跑；\
                后面依次走开工单、插话、等结束、读记录、休眠后接上、中止和关闭。

                设计稿是本地文件 [desktop-shell.html](\(page.absoluteString))，点它会在右边的浏览器里打开。
                """),
        ]
    }

    /// 等面板动画与网页加载落定后拍整窗;WKWebView 在独立进程里绘制,单独快照后叠回原位。
    @MainActor
    private static func captureDockFrame(_ window: NSWindow, name: String, dir: URL) {
        guard let frameView = window.contentView?.superview else { return }
        let start = Date()
        while Date().timeIntervalSince(start) < 8 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            frameView.layoutSubtreeIfNeeded()
            let webViews = visibleWebViews(in: frameView)
            let settled = !webViews.isEmpty && webViews.allSatisfy { $0.url != nil && !$0.isLoading }
            if Date().timeIntervalSince(start) > 0.8, settled { break }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        frameView.layoutSubtreeIfNeeded()
        guard wanted(name), let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        for webView in visibleWebViews(in: frameView) {
            guard let image = takeSnapshot(of: webView) else {
                FileHandle.standardError.write("\(name): WKWebView 快照为空\n".data(using: .utf8)!)
                continue
            }
            var rect = webView.convert(webView.bounds, to: frameView)
            if frameView.isFlipped { rect.origin.y = frameView.bounds.height - rect.maxY }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }
}
