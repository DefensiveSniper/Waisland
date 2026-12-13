import AppKit
import QuartzCore
import SwiftUI

/// 离屏性能探针:`WAI_PERF=transcript` 量主窗口会话区滚动每帧主线程耗时,
/// `WAI_PERF=home` 量首页时间线滚动每帧主线程耗时,
/// `WAI_PERF=launch` 量启动时接回主会话与列侧聊各步的耗时(只读本机会话记录)。
/// 窗口全透明不上屏,数据全是合成的;只打印统计,不写文件。
@MainActor
enum PerfProbe {
    static func run(_ scenario: String) {
        KeychainStore.bypass = true
        switch scenario {
        case "transcript": transcript()
        case "launch": launch()
        case "home": home()
        case "deck": deck()
        case "scroll": scrollFrames()
        default: print("unknown WAI_PERF scenario: \(scenario)")
        }
    }

    // MARK: - 启动加载

    private static func launch() {
        func time<T>(_ name: String, _ body: () -> T) -> T {
            let t0 = CACurrentMediaTime()
            let value = body()
            print(String(format: "%@ %.0f ms", name, (CACurrentMediaTime() - t0) * 1000))
            return value
        }
        if let id = UserDefaults.standard.string(forKey: SettingsKeys.mainThreadID) {
            let summary = time("主会话:按文件名找记录") { SessionLookup.summary(forThread: id) }
            if let summary {
                let recent = time("主会话:先读最近几轮") { TranscriptTail.recentTurns(of: summary.fileURL) }
                let messages = time("主会话:解析整份 \(summary.fileSize / 1024) KB") { SessionStore.transcript(of: summary.fileURL) }
                let full = time("主会话:重建 \(messages.count) 条消息") { SessionCenter.rebuildTranscript(messages) }
                if let recent {
                    // 两段拼起来要和整份解析一致:对齐点之后的条数、正文逐条相同
                    let shown = SessionCenter.rebuildTranscript(recent)
                    let split = shown.first.flatMap { TranscriptTail.splitIndex(full: full, firstShown: $0) }
                    let rest = split.map { Array(full[$0...]) } ?? []
                    let same = rest.count == shown.count && zip(rest, shown).allSatisfy {
                        $0.text == $1.text && $0.role == $1.role && $0.turnID == $1.turnID
                            && $0.createdAt == $1.createdAt && $0.steps.count == $1.steps.count
                    }
                    print("主会话:最近 \(shown.count) 条,补前面 \(split ?? -1) 条,与整份一致 \(same)")
                }
            }
        }
        _ = time("全部线程标题(旧)") { ThreadTitleStore.titles() }
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("wai-perf-sidechats-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: index) }
        let cold = SideChatScanner(indexURL: index)
        var firstBatchAt: Double?
        let t0 = CACurrentMediaTime()
        let first = time("侧聊:冷扫描(无存档)") {
            cold.scan(excluding: []) { _ in firstBatchAt = firstBatchAt ?? (CACurrentMediaTime() - t0) * 1000 }
        }
        print(String(format: "侧聊:冷扫描先交出最近一批 %.0f ms", firstBatchAt ?? -1))
        _ = time("侧聊:同进程再扫 \(first.count) 条") { cold.scan(excluding: []) }
        let warm = SideChatScanner(indexURL: index)
        let preload = time("侧聊:启动同步读存档") { warm.cachedEntries(excluding: []) }
        _ = time("侧聊:启动后重扫 \(preload.count) 条") { warm.scan(excluding: []) }
        // 点开大侧聊:先读最近几轮 vs 整份
        let big = first.compactMap { SessionLookup.summary(forThread: $0.id) }
            .filter { $0.fileSize > TranscriptTail.threshold }.sorted { $0.fileSize > $1.fileSize }.prefix(3)
        for summary in big {
            let mb = String(format: "%.1f MB", Double(summary.fileSize) / 1e6)
            let recent = time("点开侧聊 \(mb):先读最近几轮") { TranscriptTail.recentTurns(of: summary.fileURL)?.count ?? -1 }
            _ = time("点开侧聊 \(mb):整份(原来) → 最近 \(recent) 条") { SessionStore.transcript(of: summary.fileURL).count }
        }
    }

    // MARK: - 会话区滚动

    private static func transcript() {
        let ticketsDir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = sampleMessages(count: 120)
        let surface = SurfaceState(center: center)
        let root = DesktopRootView(surface: surface, navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        let window = hostWindow(root)
        settle(1.5)

        guard let scroll = largestScrollView(in: window.contentView) else { return print("no scroll view") }
        let clip = scroll.contentView
        let docHeight = scroll.documentView?.frame.height ?? 0
        print(String(format: "transcript: document %.0fpt, viewport %.0fpt", docHeight, clip.bounds.height))
        // 底↔顶来回,每步 24pt(约等于触控板中速滚动的一帧);WAI_PERF_PASSES 控制来回次数,便于挂 sample
        let passes = Int(ProcessInfo.processInfo.environment["WAI_PERF_PASSES"] ?? "1") ?? 1
        let bottom = max(0, docHeight - clip.bounds.height)
        var samples: [Double] = []
        for pass in 0..<passes {
            let (from, to): (CGFloat, CGFloat) = pass % 2 == 0 ? (bottom, 0) : (0, bottom)
            var y = from
            while y != to {
                y = from > to ? max(to, y - 24) : min(to, y + 24)
                samples.append(frame(window) {
                    clip.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(clip)
                })
            }
        }
        report("transcript scroll", samples)
        window.orderOut(nil)
    }

    // MARK: - 凭证回执叠牌开合

    /// 一条很长的回复(叠牌在靠前,下面还有几十段正文),前面再垫 40 条历史:点开、收起各逐帧推进 0.6 秒,
    /// 量每帧主线程耗时(含改写占位行、重排正文、SwiftUI 重新量高),并核对走完后的高度与静止时一致。
    private static func deck() {
        let ticketsDir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-perf-deck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ticketsDir) }
        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.mainChat.messages = sampleMessages(count: 40)
            + [ChatMessage(role: .user, text: "测一下 web-1 上 gemini 3.8 能不能用"),
               SnapshotRenderer.receiptDeckReply(
                tailParagraphs: Int(ProcessInfo.processInfo.environment["WAI_PERF_TAIL"] ?? "60") ?? 60)]
        MarkdownReceiptOverlay.manualClock = true
        let root = DesktopRootView(surface: SurfaceState(center: center), navigation: DesktopNavigation()) { _ in }
            .environmentObject(DesktopServices())
        let window = hostWindow(root)
        settle(1.5)
        guard let tv = textViews(in: window.contentView).first(where: { $0.receiptOverlayForProbe.count > 0 }) else {
            return print("deck: 没找到挂着回执的正文")
        }
        // 叠牌放到视口中间偏上,贴底跟随之外也看得见
        if let scroll = tv.enclosingScrollView {
            let y = max(0, tv.convert(NSPoint.zero, to: scroll.documentView).y - 120)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        settle(0.3)
        let overlay = tv.receiptOverlayForProbe
        let rounds = Int(ProcessInfo.processInfo.environment["WAI_PERF_PASSES"] ?? "1") ?? 1
        for (name, _) in Array(repeating: [("expand", true), ("collapse", false)], count: rounds).flatMap({ $0 }) {
            let before = tv.frame.height
            guard overlay.toggleFirstDeckForProbe() != nil else { return print("deck: 没有叠牌") }
            RunLoop.current.run(mode: .default, before: Date())   // 让 SwiftUI 吃下开合状态,浮层开始走
            let t0 = CACurrentMediaTime()
            var samples: [Double] = []
            for f in 0..<72 {
                let now = t0 + Double(f) / 120
                samples.append(frame(window) { overlay.advance(to: now) })
            }
            settle(0.3)
            print(String(format: "deck %@: 正文高 %.0f → %.0f", name, before, tv.frame.height))
            let worst = samples.enumerated().sorted { $0.element > $1.element }.prefix(4)
                .map { String(format: "#%d %.1fms", $0.offset, $0.element) }.joined(separator: "  ")
            print("deck \(name) 最慢几帧: \(worst)")
            report("deck \(name)", samples)
        }
        // 展开着又来一张凭证回执:新卡叠进同一摞、停在展开位置,占位行等于展开高度
        overlay.toggleFirstDeckForProbe()
        RunLoop.current.run(mode: .default, before: Date())
        overlay.advance(to: CACurrentMediaTime() + 5)
        settle(0.3)
        if let reply = center.mainChat.messages.last, let first = reply.receipts.first {
            reply.receipts.append(CardReceipt(id: UUID(), body: first.body, at: Date(), segment: first.segment))
        }
        settle(0.5)
        print("deck grow: \(overlay.deckCheckForProbe())")
        window.orderOut(nil)
    }

    static func textViews(in view: NSView?) -> [SelectableMarkdownTextView] {
        guard let view else { return [] }
        return (view as? SelectableMarkdownTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
    }

    // MARK: - 首页时间线滚动

    private static func home() {
        // 往日存档指到临时目录:探针灌的合成条目与首页每秒的记账都不碰用户真实的存档
        setenv("WAI_SNAPSHOT_DIR", FileManager.default.temporaryDirectory.path, 1)
        let ticketsDir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-perf-home-\(UUID().uuidString)")
        let suite = "wai.perf.home.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: ticketsDir)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let window = hostWindow(SnapshotRenderer.perfHomeRoot(ticketsDir: ticketsDir, suite: suite))
        settle(2)
        guard let scroll = largestScrollView(in: window.contentView) else { return print("no scroll view") }
        let clip = scroll.contentView
        let docHeight = scroll.documentView?.frame.height ?? 0
        print(String(format: "home: document %.0fpt, viewport %.0fpt", docHeight, clip.bounds.height))
        // 不滚动、不改任何东西,按 60fps 空转 2 秒:量出常驻动画与每秒重算本身的开销
        var idle: [Double] = []
        let idleFrames = Int(ProcessInfo.processInfo.environment["WAI_PERF_IDLE_FRAMES"] ?? "120") ?? 120
        for _ in 0..<idleFrames {
            let t0 = CACurrentMediaTime()
            idle.append(frame(window) {})
            let spent = CACurrentMediaTime() - t0
            if spent < 1.0 / 60 { RunLoop.current.run(until: Date().addingTimeInterval(1.0 / 60 - spent)) }
        }
        report("home idle", idle)
        let passes = Int(ProcessInfo.processInfo.environment["WAI_PERF_PASSES"] ?? "2") ?? 2
        let bottom = max(0, docHeight - clip.bounds.height)
        var samples: [Double] = []
        let started = CACurrentMediaTime()
        for pass in 0..<passes {
            let (from, to): (CGFloat, CGFloat) = pass % 2 == 0 ? (bottom, 0) : (0, bottom)
            var y = from
            while y != to {
                y = from > to ? max(to, y - 24) : min(to, y + 24)
                let t0 = CACurrentMediaTime()
                samples.append(frame(window) {
                    clip.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(clip)
                })
                // 按 60fps 的节拍走,每秒一次的整页重算会落在其中几帧里
                let spent = CACurrentMediaTime() - t0
                if spent < 1.0 / 60 { RunLoop.current.run(until: Date().addingTimeInterval(1.0 / 60 - spent)) }
            }
        }
        print(String(format: "home: scrolled %.1fs", CACurrentMediaTime() - started))
        report("home scroll", samples)
        window.orderOut(nil)
    }

    static func sampleMessages(count: Int) -> [ChatMessage] {
        let paragraph = "这一段起一个无界面的工单，等它进入空闲后插一句话，确认内核把插话并进了下一次模型请求。随后读回会话记录，核对步骤顺序与收尾状态；中途任何一步超时都会打印当时的进程表与最后几行日志。"
        let code = "```swift\nfunc refresh() {\n    guard loading == nil else { loadAgain = true; return }\n    loading = Task { await load() }\n}\n```"
        let table = "| 模块 | 状态 | 测试 |\n|---|---|---|\n| 项目区 | 已合并 | 15 |\n| 设置 | 已合并 | 31 |\n| 调度台 | 已合并 | 8 |"
        return (0..<count).map { i in
            if i % 2 == 0 { return ChatMessage(role: .user, text: "第 \(i / 2 + 1) 轮:\(paragraph.prefix(30))?") }
            var parts = [paragraph, "- 第一点:\(paragraph.prefix(40))\n- 第二点:`tools/ticket-smoke.py` 按阶段拆开\n- 第三点:读回记录"]
            if i % 3 == 1 { parts.append(code) }
            if i % 5 == 1 { parts.append(table) }
            parts.append(paragraph)
            return ChatMessage(role: .assistant, text: parts.joined(separator: "\n\n"))
        }
    }

    // MARK: - 工具

    private static func hostWindow<V: View>(_ view: V) -> MainWindow {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        SnapshotRenderer.hideFromScreen(window)
        window.orderFrontRegardless()
        return window
    }

    private static func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// 一帧的主线程活:改动 → 跑一轮 runloop(SwiftUI 更新)→ 布局 → 画 → 提交图层树
    private static func frame(_ window: NSWindow, _ change: () -> Void) -> Double {
        let start = CACurrentMediaTime()
        change()
        RunLoop.current.run(mode: .default, before: Date())
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        return (CACurrentMediaTime() - start) * 1000
    }

    static func largestScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView,
               (s.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(view)
        return best
    }

    private static func report(_ name: String, _ ms: [Double]) {
        guard !ms.isEmpty else { return print("\(name): no samples") }
        let sorted = ms.sorted()
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let over = ms.filter { $0 > 16.7 }.count
        print(String(format: "%@: n=%d p50=%.1fms p90=%.1fms p99=%.1fms max=%.1fms over16.7ms=%d",
                     name, ms.count, pct(0.5), pct(0.9), pct(0.99), sorted.last!, over))
    }
}
