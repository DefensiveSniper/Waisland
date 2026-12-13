import AppKit

/// L3 · Skysight-lite — **passive activity memory**.
///
/// A lightweight always-on observer that samples *what the user is doing*
/// (frontmost app + window title) and appends a compact event stream to
/// `~/.wai/evolve/skysight/events.jsonl`. An offline roller (`app-desktop/tools/skysight/rollup.py`)
/// turns that stream into rolling 10-minute / 6-hour summaries; the newest
/// summary is injected as **passive context** so WAI knows what you were just
/// working on without being told. This is the layer that turns "a tool you
/// summon" into "an assistant aware of your day".
///
/// Privacy by construction (Codex 式，见方案 §6.1)：records app names + window titles
/// + focused-window AX context (focus element / bounded visible text / document path)
/// — never keystrokes, never screenshots; secure-text fields are masked at source.
/// Runs entirely on-device, writes only under `~/.wai`, gated behind a user setting.
/// Raw content is ephemeral: rollup `prune()` shrinks already-summarized rows to
/// `{ts,app}`; the summarizer prompt drops URLs/sensitive/instructions — mirroring
/// Codex's Skysight safety design (filter at the summary boundary, not at capture).
///
/// We observe via NSWorkspace activation notifications (no polling loop) plus a
/// slow title re-check timer, and dedupe so a stream of focus changes collapses
/// to "what changed". Frontmost app + focused window title come from the
/// public AX API for the active app only.
@MainActor
final class ActivityObserver {
    static let shared = ActivityObserver()

    private var timer: Timer?
    private var lastApp = ""
    private var lastTitle = ""
    private var lastDoc = ""
    private var lastWriteAt: Date = .distantPast
    private var rollupAt: Date = .distantPast
    /// 「观察空窗」标记是否已写(人离开 / 切到排除 app 期间只写一次,回来后复位)。
    private var pauseMarked = false

    private let root = AppPaths.skysightRoot
    private var eventsURL: URL { root.appendingPathComponent("events.jsonl") }

    /// Min seconds the same app/title must persist before we log it again — keeps
    /// alt-tab flurries from flooding the stream.
    private let minInterval: TimeInterval = 8
    /// 心跳重采周期:同一窗口(app/title/doc 不变)持续聚焦时,每隔这么久**也**重采一条——否则
    /// 「同一终端/文件/网页内演进的命令、输出、选区、动态内容」不会被记录,稳定聚焦的 10min 桶
    /// 会空(P1b 应有的"焦点窗口持续采样")。仅在用户活跃时发(idle>150s 已在 sample 开头 return)。
    private let heartbeat: TimeInterval = 90
    /// 触发频率:每隔多久把事件流交给独立后台 app-server 归纳一次。用户可在
    /// 「设置 ▸ 学到的关于我」改(10/30/45/60 分钟),这里每拍实时读取,改完下一拍即生效、
    /// 无需重启;非法/未设值回落 10 分钟。
    private var rollupInterval: TimeInterval {
        let m = UserDefaults.standard.integer(forKey: SettingsKeys.skysightIntervalMinutes)
        let allowed: Set<Int> = [10, 30, 45, 60]
        return TimeInterval((allowed.contains(m) ? m : 10) * 60)
    }

    private init() {}

    /// 启动时与设置页打开总开关时都会调:已经在观察就不重复挂计时与通知。
    func startIfEnabled() {
        guard timer == nil, UserDefaults.standard.bool(forKey: SettingsKeys.skysightEnabled) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(self, selector: #selector(appChanged),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)

        // Re-check the focused window's title periodically: switching documents or
        // tabs inside the same app doesn't fire an activation notification.
        let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample(reason: "tick") }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        sample(reason: "launch")
    }

    func stop() {
        timer?.invalidate(); timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// AX 读取都是同步跨进程 IPC(读一次焦点窗口标题实测 16–40ms,扫窗口文本更久),
    /// 绝不能在主线程做:切 app 往往正是岛在收起的那一刻,主线程一卡就掉好几帧。
    private let axQueue = DispatchQueue(label: "wai.skysight.ax", qos: .utility)
    /// 采样在后台进行中:新的触发直接丢弃(下一拍/下次激活会再采)。
    private var sampleInFlight = false
    /// 激活通知去抖:⌘Tab 连切只采最后落定的那个 app,也避开切换瞬间的转场动画。
    private var pendingActivation: DispatchWorkItem?

    @objc private func appChanged(_ note: Notification) {
        pendingActivation?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.sample(reason: "activate") }
        }
        pendingActivation = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    // MARK: - Sampling

    private func sample(reason: String) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.skysightEnabled) else { return }
        guard !sampleInFlight, let app = NSWorkspace.shared.frontmostApplication else { return }
        let name = app.localizedName ?? app.bundleIdentifier ?? "?"
        let pid = app.processIdentifier
        // 人不在(键鼠空闲 >150s):B4 语义修正——有系统声音在放/画面仍在演进 = 被动观看
        // (低频心跳采样),真·无声且静止才记「观察空窗」。wai 自己 post_to_pid 的合成事件
        // 不会重置这个空闲计数(hid-pollution-probe 实证),wai 替你干活不会被误判成"你回来了"。
        let idle = Self.userIdleSeconds() > 150
        // 排除名单(内置密码管理器 + 用户自配):切到这些 app = 观察空窗,不记名、不记题。
        if Self.isExcluded(name) {
            markObservationPause()
            return
        }
        sampleInFlight = true
        axQueue.async { [weak self] in
            // 便宜取 focus + doc(每拍;doc 进去重键)。焦点窗口文本扫描昂贵,**仅在真要写事件时**做。
            let title = Self.focusedWindowTitle(pid: pid)
            let ctx = idle ? [:] : (AXContextSnapshot.focusedContext(pid: pid) ?? [:])
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if idle {
                        self.sampleInFlight = false
                        self.handleIdle(app: app, name: name, title: title)
                    } else {
                        self.handleActive(name: name, pid: pid, title: title, ctx: ctx)
                    }
                }
            }
        }
    }

    /// 活跃态采样的落账(主线程):去重判定在这里,需要写事件时再回后台扫一次窗口文本。
    private func handleActive(name: String, pid: pid_t, title: String, ctx: [String: Any]) {
        pauseMarked = false
        let doc = (ctx["doc"] as? String) ?? ""
        let now = Date()
        let sinceWrite = now.timeIntervalSince(lastWriteAt)
        let changed = name != lastApp || title != lastTitle || doc != lastDoc
        // 写事件两种触发:①切换——app/title/doc 变(过 8s 去重 floor 或换了 app);②心跳——同窗口
        // 稳定聚焦每 heartbeat 周期重采一次(捕获同窗口内演进的命令/输出/选区/动态内容,修 issue 3)。
        guard (changed && (sinceWrite > minInterval || name != lastApp)) || sinceWrite > heartbeat else {
            sampleInFlight = false
            maybeRollup(now: now)
            return
        }
        // 先占位去重基线,防止文本扫描期间同一窗口又被判成「变了」重复写。
        lastApp = name; lastTitle = title; lastDoc = doc; lastWriteAt = now
        axQueue.async { [weak self] in
            let text = AXContextSnapshot.focusedWindowText(pid: pid)   // 焦点在密码框则不采
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sampleInFlight = false
                    var full = ctx
                    if let text { full["text"] = text }
                    self.append(app: name, title: title, ctx: full.isEmpty ? nil : full, at: now)
                    // P0-B 帧传感器钩子(B1):事件同时机后台抓焦点窗口帧;AX 文本已足量(≥40 字)时
                    // 只做关键帧不 OCR(OCR 是 AX 的补位不是替代,B2)。传感器关/三闸/D7 由其内部判。
                    let hasAXText = (text?.count ?? 0) >= 40
                    FrameSensor.shared.captureForEvent(pid: pid, appName: name,
                                                       title: title, hasAXText: hasAXText, at: now)
                    self.maybeRollup(now: now)
                }
            }
        }
    }

    /// B4 idle 语义修正:键鼠空闲 >150s 不再一律记 away——系统音频在放(声音传感器电平)
    /// 或画面仍在演进(帧探针,盖住无声视频)= **被动观看**,降为 180s 心跳低频采样
    /// (只记 app/标题 + 帧/OCR,不扫 AX 文本);真·无声且画面静止才维持 away。
    /// 摘要侧对应规则:away 与 ♪/◎ 行并存解读为「在观看/收听」。看两小时课不再是空窗。
    private func handleIdle(app: NSRunningApplication, name: String, title: String) {
        var watching = false
        if #available(macOS 14.4, *), AudioTranscriber.shared.isAudibleRecently { watching = true }
        if !watching, FrameSensor.shared.contentEvolving { watching = true }
        // 探针常开(FrameSensor 内部 90s 节流):away 期间画面重新动起来,下一拍能翻回观看。
        FrameSensor.shared.kickIdleProbe(pid: app.processIdentifier, title: title)
        guard watching else {
            markObservationPause()
            return
        }
        pauseMarked = false
        let now = Date()
        if now.timeIntervalSince(lastWriteAt) > 180 {
            append(app: name, title: title, ctx: nil, at: now)
            FrameSensor.shared.captureForEvent(pid: app.processIdentifier, appName: name,
                                               title: title, hasAXText: false, at: now)
            lastApp = name; lastTitle = title; lastDoc = ""; lastWriteAt = now
        }
        maybeRollup(now: now)
    }

    /// Title of the active app's focused window, via the public AX API. Returns ""
    /// when AX is ungranted or the app exposes no title — non-fatal, we still log
    /// the app name.
    nonisolated private static func focusedWindowTitle(pid: pid_t) -> String {
        let appEl = AXUIElementCreateApplication(pid)
        // AX 是同步跨进程 IPC(实测每次 16–40ms)。现在跑在 axQueue 上,目标 app 无响应时
        // 也只拖住后台队列;仍收紧到 0.25s 封顶,免得采样积压。
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID()
        else { return "" }
        // swiftlint:disable:next force_cast
        let winEl = win as! AXUIElement
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winEl, kAXTitleAttribute as CFString, &titleRef) == .success,
              let t = titleRef as? String
        else { return "" }
        return String(t.prefix(160))
    }

    // MARK: - Idle / exclusion gates

    /// 用户键鼠已空闲多少秒(CombinedSessionState,任意输入,无需额外 TCC)。
    /// kCGAnyInputEventType(~0)在 Swift 的 CGEventType 枚举里没有 case,rawValue 构造
    /// 失败时退化为对四类典型输入各查一次取最小值——两条路径语义一致。
    private static func userIdleSeconds() -> TimeInterval {
        if let any = CGEventType(rawValue: ~0) {
            return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        }
        return [CGEventType.mouseMoved, .keyDown, .leftMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? 0
    }

    /// 内置排除:密码管理器/系统密码 app(与内核 hard_deny 同一批,永不观察)。
    private static let builtinExcluded: [String] = [
        "1password", "bitwarden", "keepassxc", "dashlane", "lastpass",
        "enpass", "proton pass", "keychain access", "钥匙串访问", "passwords", "密码",
        "securityagent", "loginwindow",   // 系统授权对话框/锁屏(真实事件流里实测出现过)
    ]

    /// 自己也不观察。名字短,按整名比,不做包含匹配,免得误伤名字里带这几个字母的 app。
    private static let selfName = (NSRunningApplication.current.localizedName ?? ProcessInfo.processInfo.processName)
        .lowercased()

    /// app 名是否命中排除名单(内置 + 用户自配,均为不区分大小写的包含匹配)。
    /// internal:各传感器的暂停闸复用同一份判定(排除语义必须全传感器一致,A5)。
    static func isExcluded(_ name: String) -> Bool {
        let n = name.lowercased()
        if n.isEmpty { return false }
        if n == selfName { return true }
        if builtinExcluded.contains(where: { n.contains($0) }) { return true }
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.skysightExcludedApps) ?? ""
        return raw.split(whereSeparator: { ",，、;\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .contains(where: { !$0.isEmpty && n.contains($0) })
    }

    /// 写一次「观察空窗」标记(idle 或排除期间的分段点):rollup 据此截断驻留时长、
    /// 在摘要证据里渲染为 (away/unobserved)。同一段空窗只写一条。
    private func markObservationPause() {
        guard !pauseMarked else { return }
        pauseMarked = true
        // 空窗打断 app 连续段:复位去重基线,回来后同一 app/标题也会重新记一条。
        lastApp = ""; lastTitle = ""; lastDoc = ""
        var obj: [String: Any] = ["ts": Self.tsFormatter.string(from: Date())]
        obj["idle"] = true
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: eventsURL) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: line); _ = try? h.close()
        } else {
            try? line.write(to: eventsURL)
        }
    }

    /// ISO8601 formatter 构造较贵,提为共享实例(仅本类使用,主线程串行访问)。
    private static let tsFormatter = ISO8601DateFormatter()

    private func append(app: String, title: String, ctx: [String: Any]?, at date: Date) {
        var obj: [String: Any] = [
            "ts": Self.tsFormatter.string(from: date),
            "app": app,
        ]
        if !title.isEmpty { obj["title"] = title }
        // 焦点上下文(focus/text/doc)。原始流内容的即弃(旧行缩水成 {ts,app})由 rollup.prune() 负责。
        if let ctx { for (k, v) in ctx { obj[k] = v } }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: eventsURL) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: line); _ = try? h.close()   // throwing API,不抛 NSException
        } else {
            try? line.write(to: eventsURL)
        }
    }

    // MARK: - Rollup trigger

    /// Periodically kick the offline roller (background, best-effort). It is
    /// idempotent (watermark in its own state), so over-calling is harmless; it
    /// no-ops when python3 or the script is missing.
    private func maybeRollup(now: Date) {
        guard now.timeIntervalSince(rollupAt) > rollupInterval else { return }
        rollupAt = now
        guard let script = AppPaths.toolScript("skysight/rollup.py") else { return }
        DispatchQueue.global(qos: .background).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, "--quiet"]
            // 后台工具启动独立 app-server,与前台会话的进程、事件流和身份隔离。
            var env = AppPaths.toolEnvironment()
            ToolModelEnvironment.applyBackgroundSummary(to: &env)
            // P1-A 帧上行开关(U1/U3):帧传感器开 + 「随摘要上行画面帧」开才为 1;
            // rollup 据此决定 10min 摘要是否附本桶关键帧(关 = 纯文本,OCR 字段仍在)。
            let d = UserDefaults.standard
            let framesUpload = d.bool(forKey: SettingsKeys.skysightFramesEnabled)
                && d.bool(forKey: SettingsKeys.skysightFramesUpload)
            env["WAI_SKYSIGHT_FRAMES_UPLOAD"] = framesUpload ? "1" : "0"
            // 先把已关闭窗口的关键帧拼成宫格:换桶时那一次可能没赶上(空闲、重启、帧还在写)。
            if framesUpload { FrameGrid.composePending(in: FrameSensor.framesDirectory) }
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            // 新的 NOTE 只在摘要成功后落盘:摘要一结束就过一遍信号漏斗。
            p.terminationHandler = { _ in ObservationSignals.runAfterRollup() }
            try? p.run()
        }
    }
}
