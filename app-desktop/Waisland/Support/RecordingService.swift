import AppKit

/// L2 · Record → Skill — capture a **user demonstration** and turn it into a
/// reusable skill.
///
/// When the user says "let me show you how to do X", WAI starts a recording; the
/// user performs the task by hand; WAI stops, then an offline distiller
/// (`app-desktop/tools/skysight/record_distill.py`) turns the trace into a semantic skill
/// draft — NOT a pixel replay. Mirrors Codex's Record & Replay: *"treat the
/// recording as evidence of the goal, not a requirement to reproduce each UI
/// action; prefer semantic targets and verification checks over coordinates."*
/// A user demo is the cleanest learning signal there is — far cleaner than the
/// agent's own struggle traces that the self-evolution loop mines.
///
/// Capture is **listen-only** (a passive `CGEventTap` that never modifies or
/// blocks input) of mouse-downs + key-downs, and each click is enriched with the
/// accessibility element under the pointer (app, role, title) so the trace is
/// semantic, not just coordinates. Privacy: explicitly user-initiated, short,
/// fully local under `~/.wai/recordings/`, gated behind a setting, and secure
/// text fields are masked (never records a password).
struct RecordingError: Error { let message: String }

@MainActor
final class RecordingService {
    static let shared = RecordingService()

    struct Active {
        let id: String
        let dir: URL
        let goal: String
        let startedAt: Date
        var eventCount: Int
        /// 已渲染的关键帧数,供 frames/step-<n>.png 命名。只有**无 AX 锚**(非 AX 应用)的动作才抓帧。
        var keyframeCount: Int = 0
    }

    /// 一张已抓好的关键帧原图 + 窗口屏幕矩形(渲染器据此映射坐标) + 被点 app pid + 被点**具体窗口** id
    /// (windowID 供「操作后」帧对准同一窗口读缓冲——多窗口应用不错位)。
    typealias Keyframe = (image: CGImage, rect: CGRect, pid: pid_t, windowID: CGWindowID)

    private(set) var active: Active?
    /// stop() 后的最终事件数(含 flushPending 补落的待定滚动/点击);finishTeach 在 stop 后读它判断是否蒸馏。
    private(set) var lastEventCount = 0
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var handle: FileHandle?
    /// SCK 视觉捕获会话:录制期常驻前台窗口捕获流、留最新帧,无 AX 锚动作即时读缓冲(Phase 2)。
    private let visualSession = VisualRecordingSession()

    /// 拖拽判定阈值:down→up 位移超过它算拖拽,否则算点击(pt)。
    private static let dragThreshold: CGFloat = 6
    /// 连续滚动手势的时间边界(s):距上一帧超过它 = 新手势(先 flush)。防止相隔很久的两次滚动被并成一条。
    private static let scrollGapS: TimeInterval = 0.4
    /// leftMouseDown 暂存:等 mouseUp 才定夺点击 vs 拖拽(否则拖拽会先误记一次 click)。
    /// frame = 无 AX 锚时(非 AX 应用)在 down **同步**抓的整窗原图(before 态),resolve 时按 click/drag
    /// 语义标注后落盘(延后渲染,是因为拖拽的终点要等 mouseUp 才知道)。
    private var pendingDown: (loc: CGPoint, ctx: [String: Any]?, frame: Keyframe?)?
    /// scrollWheel 合并成一条**连续**滚动。start=手势起始时间(作事件 t,保留时序);last=上一帧时间
    /// (判连续性,超 scrollGapS 切新手势);at=滚动光标点(标注用);frame=手势首帧抓的整窗原图。
    private var pendingScroll: PendingScroll?

    private struct PendingScroll {
        let app: String
        let ctx: [String: Any]?
        var dx: Double
        var dy: Double
        let start: Double
        var last: Double
        let at: CGPoint
        let frame: Keyframe?
    }
    /// 上一个弱 AX 动作待抓的「操作后」帧:windowID/bounds=被点的**具体窗口**(对准它读缓冲)、path=预定的
    /// frames/step-<n>-after.png。在**下一个事件**(界面已 settle)或 stop 时即时读、无标记落盘 → 让模型看
    /// 「这步做成了什么」。(滚动例外:在 flushScroll 里立即抓,避免与紧随的下一动作串步——见那里注释。)
    private var pendingAfter: (windowID: CGWindowID, bounds: CGRect, path: String)?

    private let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".wai/recordings", isDirectory: true)

    var isRecording: Bool { active != nil }

    private init() {}

    // MARK: - Start / stop

    /// Begin a recording. `goal` is the user's stated intent ("add a city to the
    /// World Clock"), used to anchor the distilled skill. Returns nil + reason if
    /// it can't start (already recording, no AX permission, tap creation failed).
    @discardableResult
    func start(goal: String) -> Result<String, RecordingError> {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.recordingEnabled) else {
            return .failure(.init(message: "演示录制未启用 —— 请在 设置 ▸ Computer Use 里打开。"))
        }
        if active != nil { return .failure(.init(message: "已经在录制了;先停止当前录制。")) }
        guard AXIsProcessTrusted() else {
            return .failure(.init(message: "需要辅助功能权限才能录制演示(系统设置 ▸ 隐私与安全性 ▸ 辅助功能)。"))
        }

        let id = "rec-" + Self.stamp()
        let dir = root.appendingPathComponent(id, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failure(.init(message: "无法创建录制目录:\(error.localizedDescription)"))
        }
        let eventsURL = dir.appendingPathComponent("events.jsonl")
        FileManager.default.createFile(atPath: eventsURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: eventsURL)

        // Listen-only tap: observe clicks / drags / scroll / key-down without altering input.
        // leftMouseUp 用于「点击 ↔ 拖拽」判定(down→up 位移);scrollWheel 合并成一条滚动。
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: recordingTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            handle = nil
            return .failure(.init(message: "无法创建事件监听(可能缺少辅助功能权限)。"))
        }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        active = Active(id: id, dir: dir, goal: goal, startedAt: Date(), eventCount: 0)
        visualSession.start()   // 预热 SCK 流:第一个无 AX 动作就能读到热帧,不冷启动阻塞
        writeMeta()
        return .success(id)
    }

    /// Stop recording. Finalizes the trace, kicks off offline distillation in the
    /// background, and returns a short summary (id, event count, dir).
    @discardableResult
    func stop() -> String? {
        guard active != nil else { return nil }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil; runLoopSource = nil
        flushPending()   // 收尾:未落盘的滚动/待定点击写出(active 尚在、handle 未关) + 计数
        visualSession.stop()                        // 停 SCK 流(pending 的关键帧早在 down 抓好、不依赖它)
        guard let act = active else { return nil }   // flush 后再读,eventCount 已含待定事件(Bug3)
        lastEventCount = act.eventCount              // 供 finishTeach 在 stop 后读到含待定的真实计数
        try? handle?.close(); handle = nil
        active = nil
        writeMetaFinal(act)
        // 不再后台蒸馏:改由岛在**本次会话**里让 agent 看截图 + 读轨迹、当场学成 skill 草稿
        // （IslandViewModel.distillTeachInSession）。这里只负责把轨迹落盘并收尾。
        return "录制完成 \(act.id):\(act.eventCount) 步"
    }

    /// 丢弃当前录制(胶囊上的 🗑):停掉监听、关句柄,并**删除整条轨迹**——不蒸馏、不留痕。
    /// 与 `stop()` 的差别在于这是用户主动作废,什么都不学。无进行中录制时静默返回。
    func discard() {
        guard let act = active else { return }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil; runLoopSource = nil
        pendingDown = nil; pendingScroll = nil; pendingAfter = nil   // 作废:待定事件/待抓 after 都丢弃
        visualSession.stop()                     // 停 SCK 流
        try? handle?.close(); handle = nil
        active = nil
        try? FileManager.default.removeItem(at: act.dir)   // 整目录删除,作废这次演示
    }

    // MARK: - Event capture (called from the tap trampoline, on the main runloop)

    fileprivate func record(_ type: CGEventType, _ event: CGEvent) {
        guard active != nil else { return }
        captureAfterIfPending()   // 上一个弱 AX 动作的「操作后」帧 = 此刻(下一个事件前)已 settle 的状态
        switch type {
        case .scrollWheel:
            accumulateScroll(event)                    // 累加,连续滚动折叠成一条
        case .leftMouseDown:
            flushScroll()
            let loc = event.location                   // global, top-left origin, points
            let ctx = AXContextSnapshot.hitTest(at: loc)
            // 无 AX 锚 → 在 down **同步**抓整窗 before 态(晚了这次点击会改屏);渲染延后到 mouseUp。
            pendingDown = (loc, ctx, captureKeyframeIfWeakAX(at: loc, ctx))
        case .leftMouseUp:
            flushScroll()
            resolveMouseUp(at: event.location)         // 据 down→up 位移判点击 vs 拖拽
        case .rightMouseDown:
            flushScroll()
            let loc = event.location
            let ctx = AXContextSnapshot.hitTest(at: loc)
            let kf = captureKeyframeIfWeakAX(at: loc, ctx)
            let f = renderKeyframe(kf, marker: .click(loc))
            emit(axObj(kind: "right_click", loc: loc, ctx: ctx,
                       frame: f?.before, frameAfter: f?.after, win: kf?.rect))
        case .keyDown:
            flushScroll()
            emitKey(event)
        default:
            return
        }
    }

    /// mouseUp:down→up 位移 < 阈值算点击,否则算拖拽(从 down 元素拖到 up 点,带 up 处元素简述)。
    private func resolveMouseUp(at up: CGPoint) {
        guard let down = pendingDown else { return }
        pendingDown = nil
        if hypot(up.x - down.loc.x, up.y - down.loc.y) < Self.dragThreshold {
            let f = renderKeyframe(down.frame, marker: .click(down.loc))
            emit(axObj(kind: "click", loc: down.loc, ctx: down.ctx,
                       frame: f?.before, frameAfter: f?.after, win: down.frame?.rect))
        } else {
            let f = renderKeyframe(down.frame, marker: .drag(from: down.loc, to: up))
            var obj = axObj(kind: "drag", loc: down.loc, ctx: down.ctx,
                            frame: f?.before, frameAfter: f?.after, win: down.frame?.rect)
            obj["x2"] = Int(up.x.rounded()); obj["y2"] = Int(up.y.rounded())
            if let upCtx = AXContextSnapshot.hitTest(at: up) {
                if let l = upCtx["label"] { obj["to_label"] = l }
                if let r = upCtx["role"] { obj["to_role"] = r }
            }
            emit(obj)
        }
    }

    /// scrollWheel:累加进 pendingScroll(app 变了先 flush)。首帧取一次 AX 上下文。
    private func accumulateScroll(_ event: CGEvent) {
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let dy = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)   // 纵向
        let dx = event.getDoubleValueField(.scrollWheelEventDeltaAxis2)   // 横向
        let now = Date().timeIntervalSince1970
        // 连续手势边界:同 app 且距上一帧 ≤ scrollGapS 才并进同一条;否则先 flush 旧手势再起新的。
        // 只按 app 合并会把相隔数分钟的两次滚动并成一条、甚至先下后上互相抵消整条消失(Bug2)。
        if var p = pendingScroll, p.app == app, now - p.last <= Self.scrollGapS {
            p.dx += dx; p.dy += dy; p.last = now; pendingScroll = p
        } else {
            flushScroll()
            let loc = event.location
            let ctx = AXContextSnapshot.hitTest(at: loc)
            pendingScroll = PendingScroll(app: app, ctx: ctx, dx: dx, dy: dy, start: now, last: now,
                                          at: loc, frame: captureKeyframeIfWeakAX(at: loc, ctx))
        }
    }

    /// 把一次连续滚动折叠成一条 scroll 事件。方向取主轴符号(仅作**提示**,蒸馏据目标语义化)。
    /// 事件时间戳取手势**起始**时间(保留与点击/按键的相对时序,而非落盘时刻)。
    private func flushScroll() {
        guard let p = pendingScroll else { return }
        pendingScroll = nil
        guard abs(p.dx) > 0.5 || abs(p.dy) > 0.5 else { return }   // 微抖动/净零位移不记
        let dir = abs(p.dy) >= abs(p.dx) ? (p.dy > 0 ? "up" : "down")
                                         : (p.dx > 0 ? "left" : "right")
        // x/y = 滚动光标点:供蒸馏期 OmniParser 近邻(缺它则默认窗口原点、候选恒取左上角=错,#4)。
        var obj: [String: Any] = ["t": p.start, "kind": "scroll", "direction": dir, "app": p.app,
                                  "x": Int(p.at.x.rounded()), "y": Int(p.at.y.rounded())]
        if let ctx = p.ctx { obj.merge(ctx) { a, _ in a } }
        if let f = renderKeyframe(p.frame, marker: .scroll(at: p.at, direction: dir)) {
            obj["frame"] = f.before; obj["frame_after"] = f.after
            if let rect = p.frame?.rect { obj["win"] = winArray(rect) }
        }
        emit(obj)
        // #3:滚动的「操作后」帧**立即**抓——flushScroll 总在**下一动作放行前**被调(各 case 开头/gap/stop),
        // 此刻画面 = 滚动已 settle、下一动作还没生效。若像点击那样延到"下一个事件"抓,会与紧随的点击结果串步。
        captureAfterIfPending()
    }

    /// 窗口屏幕矩形 → `[x,y,w,h]`(点,int)。存进事件供蒸馏期把点击点映射进帧的归一化坐标(OmniParser 近邻)。
    private func winArray(_ rect: CGRect) -> [Int] {
        [Int(rect.minX.rounded()), Int(rect.minY.rounded()),
         Int(rect.width.rounded()), Int(rect.height.rounded())]
    }

    /// 构造带 AX 上下文的动作对象(click/right_click/drag 共用)。frame=标注的「操作前」帧,frameAfter=
    /// 「操作后」结果帧,win=帧对应的窗口矩形(供 OmniParser 近邻),均为无 AX 锚时才有。
    private func axObj(kind: String, loc: CGPoint, ctx: [String: Any]?,
                       frame: String? = nil, frameAfter: String? = nil, win: CGRect? = nil) -> [String: Any] {
        var obj: [String: Any] = ["t": Date().timeIntervalSince1970, "kind": kind,
                                  "x": Int(loc.x.rounded()), "y": Int(loc.y.rounded())]
        if let ctx { obj.merge(ctx) { a, _ in a } }
        // ctx 无 app(非 AX 应用,如微信/QQ,hitTest 返空)→ 用前台 app 兜底,与 emitKey/scroll 对齐;
        // 否则弱 AX 点击丢 app 名(轨迹读不出在哪个 app)、且岛自身跳过也少一道保险。
        if obj["app"] == nil, let front = NSWorkspace.shared.frontmostApplication?.localizedName {
            obj["app"] = front
        }
        if let frame { obj["frame"] = frame }             // 「操作前」标注帧 → localImage 喂多模态模型
        if let frameAfter { obj["frame_after"] = frameAfter }   // 「操作后」结果帧(下个事件抓)
        if let win { obj["win"] = winArray(win) }         // 窗口矩形 → 蒸馏期 OmniParser 近邻映射
        return obj
    }

    /// AX 锚判定:有非空 label 或 identifier 才叫「有锚」(find_elements 能据此重定位)。
    /// 无锚(非 AX 应用如微信/QQ,或未命名控件)→ 需视觉轨迹兜底。与蒸馏侧 `_has_ax_anchor` 对齐。
    private func isWeakAX(_ ctx: [String: Any]?) -> Bool {
        guard let ctx else { return true }
        let label = (ctx["label"] as? String) ?? ""
        let ident = (ctx["identifier"] as? String) ?? ""
        return label.isEmpty && ident.isEmpty
    }

    /// 无 AX 锚的动作 → 取一张**被点窗口**整窗「操作前」帧;有锚(AX 富)→ nil,不抓(AX 富有干净语义锚,
    /// 不需要看图,也省隐私/体积)。只取不渲染——渲染延后到知道动作几何(点击 vs 拖拽、滚动方向)时。
    /// 目标 = **点击点所在的具体窗口**(`windowAt`,含 windowID+bounds+pid):① 同步在放行前抓帧时被点 app
    /// 常还没成前台,不能信 frontmostApplication;② 多窗口应用要按 windowID 而非 pid,否则抓错窗口/错位。
    /// 点岛自身跳过。帧来自 SCK 缓冲(即时读、不 block);流未热的空档 latestFrame 内部同步兜底(不丢帧)。
    private func captureKeyframeIfWeakAX(at loc: CGPoint, _ ctx: [String: Any]?) -> Keyframe? {
        guard isWeakAX(ctx),
              let w = VisualRecordingSession.windowAt(loc),
              w.pid != ProcessInfo.processInfo.processIdentifier,   // 点岛自身:事件会被 emit 跳过,别抓帧
              let img = visualSession.latestFrame(windowID: w.id, bounds: w.bounds) else { return nil }
        return (image: img, rect: w.bounds, pid: w.pid, windowID: w.id)
    }

    /// 把已抓的整窗原图按动作**标注**、落盘 `frames/step-<n>.png`,返回 (before, after) 相对路径;无帧 → nil。
    /// 同时登记 `pendingAfter`:下一个事件/stop 时抓这步的「操作后」帧(step-<n>-after.png)。
    /// 渲染+PNG 编码在主 runloop 同步做(整窗已降采样 ≤1800px,开销可控);同步落盘=蒸馏读图时一定在盘上。
    private func renderKeyframe(_ frame: Keyframe?, marker: VisualTraceRenderer.Marker) -> (before: String, after: String)? {
        guard let frame, let dir = active?.dir else { return nil }
        let step = (active?.keyframeCount ?? 0) + 1
        let n = String(format: "%03d", step)   // 文件序号=关键帧序,仅命名用
        let before = "frames/step-\(n).png"
        let after = "frames/step-\(n)-after.png"
        guard VisualTraceRenderer.render(base: frame.image, windowRect: frame.rect, marker: marker,
                                         to: dir.appendingPathComponent(before)) else { return nil }
        active?.keyframeCount = step
        pendingAfter = (windowID: frame.windowID, bounds: frame.rect, path: after)   // 「操作后」帧延后到下个事件抓
        return (before, after)
    }

    /// 抓上一个弱 AX 动作的「操作后」帧:在**下一个事件**(界面已 settle)从 SCK 缓冲即时读、**无标记**落盘
    /// (结果态,不是操作点)。对准**同一具体窗口**(windowID)、`retarget:false` 读——只读历史窗口,不把流从
    /// 当前窗口拽走(防抖动)。读不到(SCK 未热且兜底失败/窗口没了)就不写,`frame_after` 指向空文件 → 蒸馏侧跳过。
    private func captureAfterIfPending() {
        guard let pa = pendingAfter else { return }
        pendingAfter = nil
        guard let dir = active?.dir,
              let img = visualSession.latestFrame(windowID: pa.windowID, bounds: pa.bounds, retarget: false)
        else { return }
        VisualTraceRenderer.renderPlain(base: img, to: dir.appendingPathComponent(pa.path))
    }

    /// keyDown → key 事件。快捷键组合按语义记;安全输入框打码;普通输入记按键(蒸馏合并成 type X)。
    private func emitKey(_ event: CGEvent) {
        let mods = Self.modifierString(event.flags)
        var obj: [String: Any] = ["t": Date().timeIntervalSince1970, "kind": "key",
                                  "keycode": event.getIntegerValueField(.keyboardEventKeycode)]
        if !mods.isEmpty { obj["mods"] = mods }
        if AXContextSnapshot.focusedIsSecure() {
            obj["text"] = "•"
        } else if let s = Self.charsFor(event), !s.isEmpty {
            obj["text"] = s
        }
        if let app = NSWorkspace.shared.frontmostApplication?.localizedName { obj["app"] = app }
        emit(obj)
    }

    /// 落盘一条事件:跳过岛自身(用户在岛打字/点岛是跟 wai 对话,非演示),写文件 + 计数。
    private func emit(_ obj: [String: Any]) {
        if (obj["app"] as? String) == Self.selfAppName { return }
        append(obj)
        active?.eventCount += 1
    }

    /// 收尾:把未落盘的滚动 / 待定点击写出(stop 前调,active 尚在)。
    private func flushPending() {
        flushScroll()
        if let down = pendingDown {   // down 无 up(录制中途停)→ 当作点击落盘
            pendingDown = nil
            let f = renderKeyframe(down.frame, marker: .click(down.loc))
            emit(axObj(kind: "click", loc: down.loc, ctx: down.ctx,
                       frame: f?.before, frameAfter: f?.after, win: down.frame?.rect))
        }
        captureAfterIfPending()   // 最后一个动作的「操作后」= stop 时的状态(没有下一个事件来触发了)
    }

    private func append(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8), let h = handle else { return }
        try? h.write(contentsOf: Data((json + "\n").utf8))   // throwing API:磁盘满/句柄失效不抛 NSException 崩溃
    }

    /// wai 自己的 app 名(CFBundleName) —— record() 据此跳过岛自身的事件。
    /// 注:命中点 → 语义元组的 AX 富化已提炼到 `AXContextSnapshot`(L2/L3 共用 + 超时护栏)。
    static let selfAppName: String =
        (Bundle.main.infoDictionary?["CFBundleName"] as? String) ?? "WAI"

    private static func modifierString(_ flags: CGEventFlags) -> String {
        var parts: [String] = []
        if flags.contains(.maskCommand) { parts.append("cmd") }
        if flags.contains(.maskShift) { parts.append("shift") }
        if flags.contains(.maskAlternate) { parts.append("opt") }
        if flags.contains(.maskControl) { parts.append("ctrl") }
        return parts.joined(separator: "+")
    }

    /// Unicode characters produced by a key event (for ordinary typing).
    private static func charsFor(_ event: CGEvent) -> String? {
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: length)
        // Skip control chars (Return/Tab/etc. are captured via keycode).
        return s.unicodeScalars.allSatisfy { $0.value >= 0x20 } ? s : nil
    }

    // MARK: - Metadata + distill

    private func writeMeta() {
        guard let act = active else { return }
        let meta: [String: Any] = [
            "id": act.id, "goal": act.goal,
            "started_at": ISO8601DateFormatter().string(from: act.startedAt),
            "status": "recording",
        ]
        write(meta, to: act.dir.appendingPathComponent("meta.json"))
    }

    private func writeMetaFinal(_ act: Active) {
        let meta: [String: Any] = [
            "id": act.id, "goal": act.goal,
            "started_at": ISO8601DateFormatter().string(from: act.startedAt),
            "stopped_at": ISO8601DateFormatter().string(from: Date()),
            "event_count": act.eventCount, "status": "recorded",
        ]
        write(meta, to: act.dir.appendingPathComponent("meta.json"))
    }

    private func write(_ obj: [String: Any], to url: URL) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            try? data.write(to: url)
        }
    }

    // 注:events.jsonl → computer-use 词汇轨迹、Computer Playbook 草稿写盘等链路逻辑已移到 Python
    // (app-desktop/tools/skysight/teach.py,复用 skill_store.py)。Swift 这边只负责原生录制:
    // 把语义化的 AX 事件(role/label/identifier/subrole/window/app)落进 events.jsonl,
    // 由岛在「完成」时调 teach.py 处理。详见 [[teach-mode-computeruse-pipeline]]。

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}

/// CGEventTap C callback trampoline → hops to the main actor to record. Returns
/// the event unchanged (listen-only). Re-enables the tap if the system disables
/// it (timeout / user input flood).
private func recordingTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let userInfo {
            let svc = Unmanaged<RecordingService>.fromOpaque(userInfo).takeUnretainedValue()
            Task { @MainActor in svc.reEnable() }
        }
        return Unmanaged.passUnretained(event)
    }
    if let userInfo, let copy = event.copy() {
        let svc = Unmanaged<RecordingService>.fromOpaque(userInfo).takeUnretainedValue()
        // **同步**在放行事件前处理——关键帧的「操作前」态是硬要求:tap 装在主 runloop(见 start()),回调
        // 就在主线程,故用 `assumeIsolated` 直接同步进 MainActor 跑 record(),**不经 `Task` 异步跳转**。
        // 异步跳转会让 app 先处理完点击、界面已变之后 MainActor 才抓图(before 帧失真),且密集滚动会积压
        // 多个 Task。listen-only tap 不阻塞用户输入;无 AX 锚动作的整窗抓图 ~几十~百 ms(每手势仅一次)
        // 远低于 tap 超时(万一超时有 reEnable 兜底)。
        MainActor.assumeIsolated { svc.record(type, copy) }
    }
    return Unmanaged.passUnretained(event)
}

extension RecordingService {
    func reEnable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }
}
