import AppKit
import CEFBridge
import SwiftUI
import WebKit

extension SnapshotRenderer {
    /// 右侧面板(文件预览、内置浏览器)的离屏图,产物名以 `panel-` 开头
    @MainActor
    static func snapshotRightPanel(dir: URL) {
        snapshotPathSlugs(dir: dir)
        snapshotPageReply(dir: dir)
        snapshotBrowserSuggestions(dir: dir)
        snapshotFileMenus(dir: dir)
        if wanted("panel-download-menus") {
            let downloads = BrowserDownloads()
            for (index, name) in ["说明.md", "资料归档与项目说明文件.zip"].enumerated() {
                let item = WAICEFDownload()
                item.identifier = UInt32(index)
                item.path = name
                item.isComplete = true
                downloads.update(item)
            }
            let items = BrowserToolbarMenus.downloadItems(session: BrowserSession(url: nil), downloads: downloads)
            captureView(name: "panel-download-menus", dir: dir, size: CGSize(width: DeskMenu.width(items) * 2 + 48, height: 210)) {
                HStack(spacing: 16) {
                    DeskMenu(items: items)
                    DeskMenu(items: items, highlighted: items[2].id, hovered: items[2].id)
                }
                .padding(16)
            }
        }
        let names = ["panel-file-code", "panel-file-markdown", "panel-browser-local", "panel-browser-control"]
        // 知识库投稿总览与单份详情:读本机真实事件流,要等子进程回来
        capturePanel(name: "panel-wiki-submissions", dir: dir, expectsWebView: false, settle: 3) { model in
            model.open(.detail(.wikiSubmissions))
        }
        if let id = ProcessInfo.processInfo.environment["WAI_SNAPSHOT_WIKI_ID"] {
            capturePanel(name: "panel-wiki-submission", dir: dir, expectsWebView: false, settle: 3) { model in
                model.open(.detail(.wikiSubmissions))
                model.open(.detail(.wikiSubmission(WikiSubmissionRef(id: id, title: id))))
            }
        }
        // 没有标签:三个上下排的大入口
        capturePanel(name: "panel-empty", dir: dir, expectsWebView: false) { _ in }
        if wanted("panel-terminal") {
            let size = CGSize(width: 460, height: 800)
            let model = RightPanelModel()
            let session = TerminalSession.preview(sampleOutput: "$ uname -sm\r\nDarwin arm64\r\n$ ")
            let host = TerminalPaneNSView(session: session, model: model, tabID: session.tabID, surface: nil)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds),
               let out = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
                RightPanelNSInk.panel.setFill()
                host.bounds.fill()
                rep.draw(in: host.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                if let png = out.representation(using: .png, properties: [:]) {
                    try? png.write(to: dir.appendingPathComponent("panel-terminal.png"))
                }
            }
        }
        guard names.contains(where: wanted)
            || ["panel-file-proposal", "panel-file-edit", "panel-file-folder", "panel-file-html", "panel-file-markdown-html"]
                .contains(where: wanted) else { return }
        let root = URL(fileURLWithPath: AppPaths.devRoot)
        let code = root.appendingPathComponent("app-desktop/Waisland/Views/RightPanel/RightPanelModel.swift")
        let markdown = root.appendingPathComponent("README.zh-CN.md")
        let fixtures = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-panel-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let page = writeBrowserFixture(in: fixtures)

        // 网页与文件使用同一排标签，操作态额外展示当前控制权。
        let picks: [String: RightPanelTab.Kind] = ["panel-file-code": .file(code),
                                                   "panel-file-markdown": .file(markdown),
                                                   "panel-browser-local": .web(page)]
        for name in names {
            capturePanel(name: name, dir: dir, expectsWebView: true, settle: 1.2) { model in
                model.open(.file(code))
                model.open(.file(markdown))
                model.open(.web(page))
                if let pick = picks[name], let tab = model.tabs.first(where: { $0.kind.dedupeKey == pick.dedupeKey }) {
                    model.select(tab.id)
                }
                if name == "panel-browser-control", let tab = model.selectedTab {
                    _ = try? model.browserSession(for: tab).control.begin("填写表单", caller: UUID())
                }
            }
        }
        // 编辑中、改了没存:标签与列表行上的圆点、底栏的光标位置与「未保存」
        capturePanel(name: "panel-file-edit", dir: dir, expectsWebView: false, settle: 1.5) { model in
            model.open(.file(code))
            guard let tab = model.tabs.last else { return }
            let session = model.fileSession(for: tab)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                session.mode = .edit
                try? await Task.sleep(for: .milliseconds(300))
                session.editorDidChange(session.text + "\n")
            }
        }
        // HTML 在文件标签里预览:显示渲染出来的页面,不是源码
        capturePanel(name: "panel-file-html", dir: dir, expectsWebView: true, settle: 1.5) { model in
            model.open(.file(page))
        }
        // 只浏览一个文件夹,左边还没选文件
        capturePanel(name: "panel-file-folder", dir: dir, expectsWebView: false, settle: 1.2) { model in
            model.open(.file(root.appendingPathComponent("app-desktop/Waisland/Views")))
        }
        if wanted("panel-file-proposal") {
            // 知识库待确认的投稿:YAML 头在正文上方成一块键值表
            try? FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
            let proposal = fixtures.appendingPathComponent("demo-lint-1.md")
            try? """
                ---
                agent: wai-lint
                op: revise
                target: wiki/projects/示例项目.md
                related: [wiki/topics/示例主题.md]
                id: demo-lint-1
                ---
                体检:对照本页与 [[topics/示例主题]],检查是否有相互矛盾或明显过时的说法。
                """.write(to: proposal, atomically: true, encoding: .utf8)
            capturePanel(name: "panel-file-proposal", dir: dir, expectsWebView: true) { model in
                model.open(.file(proposal))
            }
        }
        if wanted("panel-file-markdown-html") {
            let docsDir = fixtures.appendingPathComponent("docs", isDirectory: true)
            try? FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
            let bannerSVG = """
                <svg xmlns="http://www.w3.org/2000/svg" width="380" height="72" viewBox="0 0 380 72">
                  <rect width="380" height="72" rx="10" fill="#1E293B"/>
                  <text x="190" y="42" fill="#7CC4EE" font-family="sans-serif" font-size="18" font-weight="600" text-anchor="middle">Local Banner SVG</text>
                </svg>
                """
            let badgeA = """
                <svg xmlns="http://www.w3.org/2000/svg" width="96" height="20" viewBox="0 0 96 20">
                  <rect width="96" height="20" rx="4" fill="#1A73E8"/>
                  <text x="48" y="14" fill="#FFFFFF" font-family="sans-serif" font-size="11" text-anchor="middle">Hub · v1.0</text>
                </svg>
                """
            let badgeB = """
                <svg xmlns="http://www.w3.org/2000/svg" width="84" height="20" viewBox="0 0 84 20">
                  <rect width="84" height="20" rx="4" fill="#65A30D"/>
                  <text x="42" y="14" fill="#FFFFFF" font-family="sans-serif" font-size="11" text-anchor="middle">MIT License</text>
                </svg>
                """
            try? bannerSVG.write(to: docsDir.appendingPathComponent("banner.svg"), atomically: true, encoding: .utf8)
            try? badgeA.write(to: docsDir.appendingPathComponent("badge-a.svg"), atomically: true, encoding: .utf8)
            try? badgeB.write(to: docsDir.appendingPathComponent("badge-b.svg"), atomically: true, encoding: .utf8)
            try? "# English\n".write(to: fixtures.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            let sample = fixtures.appendingPathComponent("README.zh-CN.md")
            try? """
                <p align="center">
                  <img src="docs/banner.svg" alt="banner" width="360">
                </p>

                <h1 align="center">项目说明标题</h1>

                <p align="center"><strong>Version 1.1.71</strong></p>

                <p align="center">
                  <a href="https://example.com/a"><img src="docs/badge-a.svg" alt="Hub"></a>
                  <a href="https://example.com/b"><img src="docs/badge-b.svg" alt="MIT"></a>
                </p>

                <p align="center">
                  <a href="README.md">English</a> | <a href="README.zh-CN.md">中文</a>
                </p>

                > 引用块说明文字：**加粗重点** 与 `inline_code`。

                <details open>
                <summary><strong>展开安装步骤</strong></summary>

                执行命令 `/rules list | use <id>`：

                ```sh
                dsh plugin --profile desktop add dsh-purge
                ```

                </details>
                """.write(to: sample, atomically: true, encoding: .utf8)
            capturePanel(name: "panel-file-markdown-html", dir: dir, expectsWebView: true, settle: 1.2) { model in
                model.open(.file(sample))
            }
        }
    }

    /// 本地网页夹具:样式放在同目录的独立文件里,图上样式生效即说明「只放开所在文件夹」的读权限够用。
    static func writeBrowserFixture(in folder: URL) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let css = """
            body { margin: 0; padding: 18px 16px; background: #0B0B0B; color: rgba(255,255,255,.86);
                   font: 13px/1.6 -apple-system, "PingFang SC", sans-serif; }
            h1 { font-size: 15px; margin: 0; } .tag { font-size: 10px; font-weight: 400; color: rgba(255,255,255,.56);
                   border: 1px solid rgba(255,255,255,.12); border-radius: 10px; padding: 1px 6px; }
            p { margin: 8px 0 14px; font-size: 12px; color: rgba(255,255,255,.6); }
            h2 { font-size: 12px; padding-top: 10px; border-top: 1px solid rgba(255,255,255,.08); }
            .cmp { display: flex; gap: 10px; } .card { flex: 1; height: 150px; border-radius: 6px; display: flex;
                   border: 1px solid rgba(255,255,255,.1); background: #101820; }
            .side { width: 30%; border-right: 1px solid rgba(255,255,255,.08); padding: 8px 5px; display: grid; gap: 5px; align-content: start; }
            .side i { height: 6px; border-radius: 2px; background: rgba(255,255,255,.18); } .side i.on { background: rgba(65,143,222,.6); }
            .cap { display: flex; gap: 10px; margin-top: 6px; font-size: 10.5px; color: rgba(255,255,255,.6); } .cap span { flex: 1; }
            """
        let html = """
            <!doctype html>
            <html lang="zh-CN"><head><meta charset="utf-8"><title>桌面外壳设计稿</title>
            <link rel="stylesheet" href="style.css"></head><body>
            <h1>桌面外壳 · 主窗口设计稿 <span class="tag">第 1 轮</span></h1>
            <p>主窗口与灵动岛同一个 app、同一个进程。侧边栏是主会话、工单与侧聊。</p>
            <h2>设计对比</h2>
            <div class="cmp"><div class="card"><div class="side"><i></i><i class="on"></i><i></i><i></i></div></div>
            <div class="card"><div class="side"><i></i><i></i><i></i></div></div></div>
            <div class="cap"><span>方案 A · 单行混排 · 已选定</span><span>方案 B · 双行 + 筛选</span></div>
            </body></html>
            """
        try? css.write(to: folder.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        let page = folder.appendingPathComponent("desktop-shell.html")
        try? html.write(to: page, atomically: true, encoding: .utf8)
        return page
    }

    /// 面板按设计稿尺寸放进离屏窗口。WKWebView 在独立进程里绘制,cacheDisplay 拍不到,
    /// 所以等导航结束(有上限)后单独 takeSnapshot,再叠到整张图的对应位置。
    @MainActor
    /// 文件列表:三种右键菜单、新建时的输入行、名字重复时的报错
    static func snapshotFileMenus(dir: URL) {
        guard ["panel-file-menus", "panel-file-naming", "panel-file-naming-error"].contains(where: wanted) else { return }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-file-menu-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("docs"), withIntermediateDirectories: true)
        for name in ["README.md", "go.mod", "start.sh", "未命名.txt"] {
            try? Data("x\n".utf8).write(to: folder.appendingPathComponent(name))
        }
        let session = FileTabSession(url: folder)
        captureView(name: "panel-file-menus", dir: dir, size: CGSize(width: 540, height: 340)) {
            HStack(alignment: .top, spacing: 16) {
                DeskMenu(items: FileListMenu.blank(session: session, readable: true))
                DeskMenu(items: FileListMenu.folder(folder.appendingPathComponent("docs"), session: session))
                DeskMenu(items: FileListMenu.file(folder.appendingPathComponent("go.mod"), session: session))
            }
            .padding(16)
        }
        capturePanel(name: "panel-file-naming", dir: dir, expectsWebView: false, settle: 1) { model in
            model.open(.file(folder))
            guard let tab = model.tabs.last else { return }
            model.fileSession(for: tab).beginCreate(folder: false, in: folder)
        }
        capturePanel(name: "panel-file-naming-error", dir: dir, expectsWebView: false, settle: 1.2) { model in
            model.open(.file(folder))
            guard let tab = model.tabs.last else { return }
            let session = model.fileSession(for: tab)
            session.beginCreate(folder: false, in: folder)
            session.namingTextDidChange("go.mod")
            session.commitNaming(leaving: false)
        }
    }

    /// 合成历史和联想响应，离屏渲染不读取用户浏览记录。
    @MainActor
    private static func snapshotBrowserSuggestions(dir: URL) {
        let name = "panel-browser-suggestions"
        guard wanted(name) else { return }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let surface = SurfaceState(center: SessionCenter(botCluster: BotCluster(directory: scratch)))
        let session = BrowserSession(url: nil)
        let pane = BrowserPaneNSView(session: session, surface: surface)
        pane.frame = NSRect(x: 0, y: 0, width: 520, height: 450)
        pane.wantsLayer = true
        pane.layer?.backgroundColor = RightPanelNSInk.panel.cgColor
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = pane
        hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        session.load(RightPanelTab.blankPage)
        session.isEditingAddress = true
        session.address = "swift"
        guard let panel = pane.subviews.compactMap({ $0 as? BrowserSuggestionPanel }).first else { return }
        let history = [BrowserHistory.Entry(url: URL(string: "https://www.swift.org/")!,
                                            title: "Swift Programming Language", visitedAt: Date())]
        panel.update("swift", history: history) { _ in
            Data(#"["swift",["swift 教程","swift language","swiftui","swift playgrounds"]]"#.utf8)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        _ = panel.handle(#selector(NSResponder.moveDown(_:)))
        if let png = renderWindow(window)?.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent(name + ".png"))
        }
    }

    @MainActor
    static func capturePanel(name: String, dir: URL, expectsWebView: Bool, settle: TimeInterval = 0.8,
                             size: CGSize = CGSize(width: 460, height: 800),
                             configure: (RightPanelModel) -> Void) {
        guard wanted(name) else { return }
        let model = RightPanelModel()
        configure(model)
        let host = RightPanelNSView(model: model, surface: nil)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        let start = Date()
        while Date().timeIntervalSince(start) < 8 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let webViews = visibleWebViews(in: host)
            let settled = webViews.allSatisfy { $0.url != nil && !$0.isLoading }
            if Date().timeIntervalSince(start) > settle, settled, !expectsWebView || !webViews.isEmpty { break }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()

        // CEF 的合成表面不会进入 AppKit 离屏位图。将该帧放回网页层，保留原生浮层的层级。
        if name == "panel-browser-control", let tab = model.selectedTab {
            let session = model.browserSession(for: tab)
            if let web = session.browser?.hostView, let container = web.superview {
                var finished = false
                let capture = Task { @MainActor in
                    defer { finished = true }
                    guard let shot = try? await BrowserDriver(cdp: session.cdp).capture(),
                          let image = NSImage(data: shot.png), !Task.isCancelled else { return }
                    let content = NSImageView(frame: web.frame)
                    content.image = image
                    content.imageScaling = .scaleAxesIndependently
                    container.addSubview(content, positioned: .above, relativeTo: web)
                }
                let limit = Date().addingTimeInterval(3)
                while !finished && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
                capture.cancel()
            }
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        for webView in visibleWebViews(in: host) {
            guard let image = takeSnapshot(of: webView) else {
                FileHandle.standardError.write("\(name): WKWebView 快照为空\n".data(using: .utf8)!)
                continue
            }
            var rect = webView.convert(webView.bounds, to: host)
            if host.isFlipped { rect.origin.y = host.bounds.height - rect.maxY }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }

    @MainActor
    static func visibleWebViews(in view: NSView) -> [WKWebView] {
        var found: [WKWebView] = []
        for subview in view.subviews where !subview.isHidden {
            if let webView = subview as? WKWebView {
                if !webView.bounds.isEmpty { found.append(webView) }
            } else {
                found += visibleWebViews(in: subview)
            }
        }
        return found
    }

    @MainActor
    static func takeSnapshot(of webView: WKWebView) -> NSImage? {
        final class Box { var image: NSImage?; var done = false }
        let box = Box()
        webView.takeSnapshot(with: nil) { image, _ in
            box.image = image
            box.done = true
        }
        let deadline = Date().addingTimeInterval(5)
        while !box.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return box.image
    }
}

extension SnapshotRenderer {
    /// 会话正文、用户气泡与输入框里的路径小标签:真有的文件变带类型图标的蓝色小标签,找不到的、`Array.map` 这类不变
    @MainActor
    static func snapshotPathSlugs(dir: URL) {
        let root = URL(fileURLWithPath: AppPaths.devRoot)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-slug-snap-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        for name in ["report.pdf", "spec.docx", "budget.xlsx", "deck.pptx", "diagram.png", "config.json", "deploy.sh"] {
            FileManager.default.createFile(atPath: tmp.appendingPathComponent(name).path, contents: Data())
        }
        let router = TranscriptLinkRouter(baseDirectories: [root, tmp], panel: RightPanelModel())
        let markdown = """
            改动在 `app-desktop/Waisland/Views/RightPanel/FileTab/FileTabView.swift` 里，\
            目录 `app-desktop/`、`.agents/`，文档 `README.md`、`report.pdf`、`spec.docx`、`budget.xlsx`、`deck.pptx`、`config.json`、`deploy.sh`。
            这个不存在：`docs/没有这个文件.md`，这个不是路径：`Array.map`。
            """
        let draft = "看看 \(root.path)/README.md \(root.path)/app-desktop \(tmp.path)/report.pdf \(tmp.path)/spec.docx \(tmp.path)/budget.xlsx"
        let userText = "\(root.path)/app-desktop这个目录是存在的目的是什么？顺便看下 \(tmp.path)/report.pdf、\(tmp.path)/spec.docx 和 \(tmp.path)/budget.xlsx"
        captureView(name: "composer-path-slug", dir: dir, size: CGSize(width: 560, height: 80)) {
            GrowingTextView(text: .constant(draft), contentHeight: .constant(44), maxLines: 3)
                .frame(height: 44)
                .padding(12)
        }
        captureView(name: "user-bubble-path-slug", dir: dir, size: CGSize(width: 560, height: 90)) {
            PlainSelectableText(text: userText, opacity: 0.9)
                .environment(\.transcriptLinkRouter, router)
                .environment(\.markdownTypography, .desktop)
                .padding(16)
        }
        captureView(name: "md-path-slug", dir: dir, size: CGSize(width: 560, height: 140)) {
            MarkdownTextView(tail: markdown)
                .environment(\.transcriptLinkRouter, router)
                .environment(\.markdownTypography, .desktop)
                .padding(16)
        }
    }

    @MainActor
    static func captureView<Content: View>(name: String, dir: URL, size: CGSize, settle: TimeInterval = 0.8,
                                           @ViewBuilder content: () -> Content) {
        guard wanted(name) else { return }
        let host = NSHostingView(rootView: content()
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(red: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255))
            .environment(\.colorScheme, .dark))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }
}
