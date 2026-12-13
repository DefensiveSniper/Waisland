import AppKit
import OSLog
import QuartzCore
import SwiftUI

/// `WAI_PERF=scroll`:真实帧数。窗口留在屏幕合成链路里(近乎全透明、不接鼠标),跟着显示器的 vsync
/// 每帧给滚动视图喂一个滚轮事件(只发给这个视图,不进系统事件流,不动光标),走真实的滚动事件链。
/// 会话区读真实主会话、知识库读真实页面,都只读;首页用合成数据。只打印统计,不打印内容。
/// `WAI_PERF_SURFACE=session,home,wiki` 选页面,`WAI_PERF_SECONDS` 是每档速度跑几秒。
extension PerfProbe {
    static func scrollFrames() {
        let env = ProcessInfo.processInfo.environment
        let surfaces = (env["WAI_PERF_SURFACE"] ?? "session,home,wiki").split(separator: ",").map(String.init)
        let seconds = Double(env["WAI_PERF_SECONDS"] ?? "5") ?? 5
        // 和真实 App 的主线程同一优先级:命令行进程默认档低,机器一忙就被排到能效核,量出来不准
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        // 窗口的遮挡状态、合成都靠事件循环:不进 Dock,这里自己抽事件
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        print("display: \(NSScreen.main?.localizedName ?? "?") max \(NSScreen.main?.maximumFramesPerSecond ?? 0)Hz")
        setenv("WAI_SNAPSHOT_DIR", FileManager.default.temporaryDirectory.path, 1)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("wai-perf-scroll-\(UUID().uuidString)")
        let suite = "wai.perf.scroll.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: temp)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        for surface in surfaces {
            let window: MainWindow
            switch surface {
            case "session", "session-history", "side-history", "stream":
                let center = SessionCenter(botCluster: BotCluster(directory: temp.appendingPathComponent("session")))
                let state = SurfaceState(center: center)
                if surface == "side-history" { state.newConversation() }
                let chat = state.selectedChat
                chat.messages = realMainSession()
                let root = DesktopRootView(surface: state, navigation: DesktopNavigation()) { _ in }
                    .environmentObject(DesktopServices())
                window = visibleWindow(root)
                if surface == "session-history" || surface == "side-history" {
                    let transcript = chat.transcript
                    pumpEvents(for: 0.5)
                    for _ in 0..<5 where transcript.window.hasEarlier {
                        transcript.revealEarlierHistory()
                        pumpEvents(for: 0.1)
                    }
                    if let scroll = largestScrollView(in: window.contentView), let document = scroll.documentView {
                        let clip = scroll.contentView
                        clip.scroll(to: NSPoint(x: 0, y: max(0, document.frame.height - clip.bounds.height)))
                        scroll.reflectScrolledClipView(clip)
                    }
                    print("\(surface): 窗口内共 \(transcript.window.messages.count) 条消息")
                }
                if env["WAI_PERF_CHECK"] != nil {
                    pumpEvents(for: 2)
                    transcriptChecks(in: window)
                    window.orderOut(nil)
                    continue
                }
                if surface == "stream" {
                    pumpEvents(for: 2)
                    startSampler(surface, seconds: seconds)
                    streamFrames(center.mainChat, in: window, seconds: seconds)
                    window.orderOut(nil)
                    continue
                }
            case "home":
                window = visibleWindow(SnapshotRenderer.perfHomeRoot(ticketsDir: temp.appendingPathComponent("home"), suite: suite))
                if env["WAI_PERF_CHECK"] != nil {
                    pumpEvents(for: 2)
                    homeChecks(in: window)
                    window.orderOut(nil)
                    continue
                }
            case "wiki":
                let center = SessionCenter(botCluster: BotCluster(directory: temp.appendingPathComponent("wiki")))
                let navigation = DesktopNavigation()
                navigation.page = .wiki
                let model = navigation.wikiLibrary
                model.refreshNow()
                let size = { (p: WikiPageInfo) in (try? p.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
                if let longest = model.pages.filter({ $0.kind != .you }).max(by: { size($0) < size($1) }) {
                    model.select(longest.id)
                    print("wiki: longest page \(size(longest) / 1024) KB")
                }
                let root = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
                    .environmentObject(DesktopServices())
                window = visibleWindow(root)
            default:
                print("unknown surface \(surface)")
                continue
            }
            pumpEvents(for: 2)
            guard let scroll = target(surface, in: window) else {
                print("\(surface): no scroll view")
                window.orderOut(nil)
                continue
            }
            if env["WAI_PERF_VIEWS"] != nil, let top = window.contentView {
                var census: [String: Int] = [:]
                func walk(_ v: NSView) { census[String(describing: type(of: v)).prefix(44).description, default: 0] += 1; v.subviews.forEach(walk) }
                walk(top)
                print("views total \(census.values.reduce(0, +)):", census.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            }
            let doc = scroll.documentView?.frame.height ?? 0
            print(String(format: "%@: document %.0fpt, viewport %.0fpt, on screen %@", surface, doc,
                         scroll.contentView.bounds.height, window.occlusionState.contains(.visible) ? "yes" : "NO"))
            startSampler(surface, seconds: seconds * 2)
            for (label, speed) in [("中速 1500pt/s", 1500.0), ("快速 4000pt/s", 4000.0)] {
                ScrollRun(scroll: scroll, speed: speed, seconds: seconds).run(label: "\(surface) \(label)")
            }
            window.orderOut(nil)
        }
    }

    static func pumpEvents(for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: min(end, Date().addingTimeInterval(0.02)),
                                           inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }

    /// WAI_PERF_CHECK=1:行常驻、车道按视口挂载之后,功能有没有被改坏
    private static func transcriptChecks(in window: NSWindow) {
        guard let scroll = largestScrollView(in: window.contentView), let document = scroll.documentView else {
            return print("check: no scroll view")
        }
        let clip = scroll.contentView
        let missing = { textViews(in: window.contentView).reduce(0) { $0 + $1.stepLaneMissingForProbe } }
        let lanes = textViews(in: window.contentView).reduce(0) { $0 + $1.stepLaneCount }
        print(String(format: "打开时离底 %.0fpt(应为 0),文字视图 %d 个,车道 %d 条",
                     document.frame.height - clip.bounds.maxY, textViews(in: window.contentView).count, lanes))
        func go(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: max(0, min(y, document.frame.height - clip.bounds.height))))
            scroll.reflectScrolledClipView(clip)
            pumpEvents(for: 0.04)
        }
        var bad = 0, stops = 0
        for y in stride(from: document.frame.height, through: 0, by: -220) { go(y); bad += missing(); stops += 1 }
        for y in [0, document.frame.height, 0, document.frame.height / 2, document.frame.height, document.frame.height / 3] {
            go(y); bad += missing(); stops += 1
        }
        print("滚过 \(stops) 个位置(含大跨度跳转),视口里缺车道 \(bad) 处(应为 0)")
        // 点「更早」放出前一页:原来的首条要留在视口里原位
        go(0)
        pumpEvents(for: 0.2)
        let before = document.frame.height
        let first = textViews(in: window.contentView).filter { !$0.visibleRect.isEmpty }
            .min { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
        let y0 = first?.convert(NSPoint.zero, to: nil).y ?? 0
        guard let listener = wheelListener(in: window.contentView) else {
            return print("没找到会话区的滚轮监听")
        }
        // 走真实手势:在顶端往上拉过阈值再松手
        func pull(_ delta: Int32, _ phase: Int64) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: delta, wheel2: 0, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            if let event = NSEvent(cgEvent: cg) { listener.onScroll?(event) }
        }
        pull(0, 1)
        for _ in 0..<6 { pull(20, 2) }
        pull(0, 4)
        pumpEvents(for: 0.6)
        let y1 = first?.convert(NSPoint.zero, to: nil).y ?? 0
        print(String(format: "放出更早一页:内容 %.0f → %.0fpt,原首条在窗口里移动 %.1fpt,视口里缺车道 %d 处",
                     before, document.frame.height, abs(y1 - y0), missing()))
    }

    /// WAI_PERF_CHECK=1 (home):从底部一路往上滚到顶并来回跳转，验证跨天重名条目下文档高度稳定且无空白断层。
    private static func homeChecks(in window: NSWindow) {
        guard let scroll = largestScrollView(in: window.contentView), let document = scroll.documentView else {
            return print("home check: no scroll view")
        }
        let clip = scroll.contentView
        let initialGap = max(0, document.frame.height - clip.bounds.maxY)
        var emptyStops = 0
        var scrollHitOK = true
        func go(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: max(0, min(y, document.frame.height - clip.bounds.height))))
            scroll.reflectScrolledClipView(clip)
            pumpEvents(for: 0.03)
            let center = NSPoint(x: window.frame.width / 2, y: window.frame.height / 2)
            let hit = window.contentView?.hitTest(center)
            if !(hit === scroll || hit?.isDescendant(of: scroll) == true || hit?.enclosingScrollView === scroll) {
                scrollHitOK = false
            }
            let hasContent: Bool = {
                let bounds = clip.bounds
                guard let rep = clip.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
                clip.cacheDisplay(in: bounds, to: rep)
                guard let data = rep.bitmapData else { return false }
                let width = rep.pixelsWide, height = rep.pixelsHigh
                let bpp = rep.bitsPerPixel / 8, bpr = rep.bytesPerRow
                guard width > 0, height > 0, bpp >= 3 else { return false }
                let bgR = Int(data[0]), bgG = Int(data[1]), bgB = Int(data[2])
                for y in stride(from: 0, to: height, by: 6) {
                    let row = y * bpr
                    for x in stride(from: 0, to: width, by: 6) {
                        let p = row + x * bpp
                        if abs(Int(data[p]) - bgR) > 6 || abs(Int(data[p + 1]) - bgG) > 6
                            || abs(Int(data[p + 2]) - bgB) > 6 {
                            return true
                        }
                    }
                }
                return false
            }()
            if !hasContent { emptyStops += 1 }
        }
        for y in stride(from: max(0, document.frame.height - clip.bounds.height), through: 0, by: -180) {
            go(y)
        }
        go(0)
        var jumpHeights: Set<Int> = []
        for y in [document.frame.height, 0, document.frame.height / 2, document.frame.height] {
            go(y)
            jumpHeights.insert(Int(document.frame.height.rounded()))
        }
        print(String(format: "home check: 打开离底 %.0fpt(应为 0), 文档高度 %.0fpt, 跳转高度种数 %d(应为 1), 空白帧 %d(应为 0), 滚轮命中正常 %@",
                     initialGap, document.frame.height, jumpHeights.count, emptyStops, scrollHitOK ? "true" : "FALSE"))
    }

    private static func wheelListener(in view: NSView?) -> TranscriptWheelListener.ListenerView? {
        guard let view else { return nil }
        if let found = view as? TranscriptWheelListener.ListenerView { return found }
        for child in view.subviews {
            if let found = wheelListener(in: child) { return found }
        }
        return nil
    }

    /// WAI_PERF_SAMPLE=目录:测量期间挂系统 sample,调用树写到 <目录>/<页面>.sample.txt
    private static func startSampler(_ surface: String, seconds: Double) {
        guard let folder = ProcessInfo.processInfo.environment["WAI_PERF_SAMPLE"] else { return }
        let sampler = Process()
        sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sampler.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "\(max(1, Int(seconds) - 1))", "1",
                             "-mayDie", "-file", "\(folder)/\(surface).sample.txt"]
        sampler.standardOutput = FileHandle.nullDevice
        sampler.standardError = FileHandle.nullDevice
        try? sampler.run()
    }

    /// 流式输出时每帧的主线程开销:往最后一条回复里按 30 次/秒追加正文
    private static func streamFrames(_ chat: ChatSession, in window: NSWindow, seconds: Double) {
        guard let scroll = largestScrollView(in: window.contentView) else { return print("stream: no scroll view") }
        let reply = ChatMessage(role: .assistant, text: "", feedbackIntent: "")
        chat.transcript.append(reply)
        chat.transcript.beginStreamingReply(id: reply.id)
        pumpEvents(for: 0.3)
        let chunk = "这一段是流式写进来的正文，用来量写字时每帧的开销。"
        var count = 0
        ScrollRun(scroll: scroll, speed: 0, seconds: seconds) { frame in
            guard frame % 4 == 0 else { return }
            count += 1
            chat.transcript.updateMessage(id: reply.id) {
                $0.text += count % 12 == 0 ? chunk + "\n\n" : chunk
                return true
            }
        }.run(label: "stream 流式 30 次/秒")
        chat.transcript.finishStreamingReply(id: reply.id)
    }

    /// 真实会话(只读):主会话够长就用它;刚换过线程时,用最近两周里最大的一份会话记录。都没有才用合成的
    private static func realMainSession() -> [ChatMessage] {
        // 比较两个版本时钉死同一份会话,主会话还在长、测的内容不能跟着变
        if let path = ProcessInfo.processInfo.environment["WAI_PERF_TRANSCRIPT"] {
            let messages = SessionCenter.rebuildTranscript(SessionStore.transcript(of: URL(fileURLWithPath: path)))
            print("session: pinned transcript, \(messages.count) messages")
            return messages
        }
        let domain = ProcessInfo.processInfo.environment["WAI_PERF_DEFAULTS"] ?? Bundle.main.bundleIdentifier ?? "com.example.waisland"
        if let id = UserDefaults(suiteName: domain)?.string(forKey: SettingsKeys.mainThreadID),
           let summary = SessionLookup.summary(forThread: id) {
            let messages = SessionCenter.rebuildTranscript(SessionStore.transcript(of: summary.fileURL))
            if messages.count >= 20 {
                print("session: real main session, \(messages.count) messages, \(summary.fileSize / 1024) KB")
                return messages
            }
        }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let cutoff = Date().addingTimeInterval(-14 * 24 * 3600)
        var best: (url: URL, size: Int)?
        let files = FileManager.default.enumerator(at: SessionStore.sessionsRoot, includingPropertiesForKeys: Array(keys))
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "jsonl", let values = try? url.resourceValues(forKeys: keys),
                  let size = values.fileSize, (values.contentModificationDate ?? .distantPast) > cutoff,
                  size > (best?.size ?? 0) else { continue }
            best = (url, size)
        }
        if let best {
            let messages = SessionCenter.rebuildTranscript(SessionStore.transcript(of: best.url))
            if messages.count >= 20 {
                print("session: largest recent real session, \(messages.count) messages, \(best.size / 1024) KB")
                return messages
            }
        }
        print("session: synthetic")
        return sampleMessages(count: 120)
    }

    private static func target(_ surface: String, in window: NSWindow) -> NSScrollView? {
        guard surface == "wiki" else { return largestScrollView(in: window.contentView) }
        return textViews(in: window.contentView).max { $0.frame.height < $1.frame.height }?.enclosingScrollView
    }

    /// 真的在屏幕上(否则 vsync 不来),但几乎看不见、不接鼠标、不抢焦点
    private static func visibleWindow<V: View>(_ view: V) -> MainWindow {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        if let screen = NSScreen.main?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: screen.midX - window.frame.width / 2, y: screen.midY - window.frame.height / 2))
        }
        window.alphaValue = 0.06
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.orderFrontRegardless()
        let opened = CACurrentMediaTime()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        print(String(format: "首次布局并绘制 %.0f ms", (CACurrentMediaTime() - opened) * 1000))
        return window
    }
}

/// 当前线程累计执行的指令数(百万)。不受负载和调度影响,比较两个版本的开销用它。系统没有这个接口时为 0
@MainActor private let threadSelfCounts: (@convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32)? = {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts").map {
        unsafeBitCast($0, to: (@convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32).self)
    }
}()

@MainActor private func threadInstructions() -> Double {
    var counts: (UInt64, UInt64) = (0, 0)
    _ = withUnsafeMutableBytes(of: &counts) { threadSelfCounts?(1, $0.baseAddress!, $0.count) }
    return Double(counts.0) / 1e6
}

/// 跟着 vsync 滚几秒,记录相邻两帧的间隔和每帧主线程忙了多久
@MainActor
private final class ScrollRun: NSObject {
    private let scroll: NSScrollView
    private let speed: Double
    private let seconds: Double
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval?
    private var startedAt: CFTimeInterval?
    private var tickAt: CFTimeInterval?
    private var intervals: [Double] = []
    private var busy: [Double] = []
    /// 这一帧主线程真正占用的 CPU 时间:别的进程抢走的时间不算,机器忙的时候也能比
    private var cpu: [Double] = []
    private var tickCPU: UInt64 = 0
    private var instructions: [Double] = []
    private var tickInstructions = 0.0
    private var runInstructions = 0.0
    private var down = true
    private var began = false
    private var finished = false
    private var travelled: CGFloat = 0
    private var lastY: CGFloat?
    private var lastFromBottom: CGFloat?

    private let onFrame: ((Int) -> Void)?
    private var frameIndex = 0
    private var jumps = 0
    private var heights: Set<Int> = []

    init(scroll: NSScrollView, speed: Double, seconds: Double, onFrame: ((Int) -> Void)? = nil) {
        self.scroll = scroll
        self.speed = speed
        self.seconds = seconds
        self.onFrame = onFrame
    }

    /// Instruments 里按这两条日志切出每一段
    private static let marks = Logger(subsystem: "wai.perf", category: "scroll")

    func run(label: String) {
        Self.marks.notice("WAIPERF begin \(label, privacy: .public)")
        defer { Self.marks.notice("WAIPERF end \(label, privacy: .public)") }
        // 排在 Core Animation 提交之后:这一帧的布局、绘制、提交都算进去
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 3_000_000) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let t = self.tickAt else { return }
                self.busy.append((CACurrentMediaTime() - t) * 1000)
                self.cpu.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - self.tickCPU) / 1e6)
                self.instructions.append(threadInstructions() - self.tickInstructions)
                self.tickAt = nil
            }
        }
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let link = scroll.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        let startInstructions = threadInstructions()
        while !finished { PerfProbe.pumpEvents(for: 0.05) }
        runInstructions = threadInstructions() - startInstructions
        link.invalidate()
        if let observer = self.observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        if speed > 0 { send(delta: 0, phase: 4) }
        report(label)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        startedAt = startedAt ?? now
        let dt = last.map { now - $0 } ?? (1.0 / 120)
        if last != nil { intervals.append(dt * 1000) }
        last = now
        if now - (startedAt ?? now) >= seconds {
            finished = true
            return
        }
        tickAt = CACurrentMediaTime()
        tickCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        tickInstructions = threadInstructions()
        let clip = scroll.contentView
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        let before = clip.bounds.minY
        heights.insert(Int(scroll.documentView?.frame.height ?? 0))
        if let lastY {
            travelled += abs(before - lastY)
            // 一帧走得比该走的远一大截,或者方向反了,才算跳。贴底的列表上方的行量出实高时,
            // 内容变高、偏移跟着变,画面其实没动:从顶算和从底算都不对才算
            let expected = speed * dt
            let abnormal = { (moved: CGFloat, forward: Bool) in
                abs(moved) > expected * 2.5 + 12 || (forward ? moved < -12 : moved > 12)
            }
            if speed > 0, before > 2, before < maxY - 2, abnormal(before - lastY, down),
               abnormal((lastFromBottom ?? 0) - (maxY - before), down) { jumps += 1 }
        }
        lastY = before
        lastFromBottom = maxY - before
        if before <= 2 { down = true } else if before >= maxY - 2 { down = false }
        if speed > 0 {
            let pixels = max(1, (speed * dt).rounded())
            send(delta: down ? -pixels : pixels, phase: began ? 2 : 1)
            began = true
        }
        onFrame?(frameIndex)
        frameIndex += 1
    }

    /// 像素级连续滚轮事件,直接交给这个滚动视图
    private func send(delta: Double, phase: Int64) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(delta), wheel2: 0, wheel3: 0) else { return }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        if let event = NSEvent(cgEvent: cg) { scroll.scrollWheel(with: event) }
    }

    private func report(_ label: String) {
        guard !intervals.isEmpty else { return print("\(label): 没有帧(窗口不在屏幕上?)") }
        let total = intervals.reduce(0, +)
        let nominal = 1000.0 / 120
        let missed = intervals.reduce(0) { $0 + max(0, Int(($1 / nominal).rounded()) - 1) }
        let hitch = intervals.reduce(0) { $0 + max(0, $1 - nominal * 1.5) }
        func pct(_ values: [Double], _ p: Double) -> Double {
            let s = values.sorted()
            return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))]
        }
        print(String(format: "%@: %.1f fps, 掉帧 %d/%d (%.1f%%), 卡顿 %.1f ms/s, 帧间隔 p99=%.1f max=%.1fms, 主线程 p50=%.1f p90=%.1f p99=%.1f max=%.1fms, 超 8.3ms %.1f%%, CPU p50=%.1f p90=%.1f p99=%.1f max=%.1fms 超 8.3ms %.1f%%, 滚了 %.0fpt, 位置跳动 %d 次, 内容高度 %d 种, 主线程指令 每帧均值=%.2fM p50=%.2f p90=%.2f p99=%.2f max=%.2f",
                     label, Double(intervals.count) / total * 1000, missed, intervals.count + missed,
                     Double(missed) / Double(intervals.count + missed) * 100, hitch / total * 1000,
                     pct(intervals, 0.99), intervals.max() ?? 0, pct(busy, 0.5), pct(busy, 0.9), pct(busy, 0.99),
                     busy.max() ?? 0, Double(busy.filter { $0 > nominal }.count) / Double(max(busy.count, 1)) * 100,
                     pct(cpu, 0.5), pct(cpu, 0.9), pct(cpu, 0.99), cpu.max() ?? 0,
                     Double(cpu.filter { $0 > nominal }.count) / Double(max(cpu.count, 1)) * 100,
                     travelled, jumps, heights.count, runInstructions / Double(intervals.count),
                     pct(instructions, 0.5), pct(instructions, 0.9), pct(instructions, 0.99), instructions.max() ?? 0))
    }
}
