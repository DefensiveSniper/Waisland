import AppKit
import CoreGraphics
import QuartzCore

/// 可见的「虚拟光标」叠层 —— 让用户**看见** wai 在屏幕上哪里操作。
///
/// 背景:wai 的 computer 工具用 `post_to_pid` 静默操控,真实光标从不移动、目标 app 不抢
/// 焦点(零干扰,优于 Codex Computer Use 移动真实光标的做法)。但「零干扰」的代价是用户
/// 看不见它在做什么。这里补上那层可感知:Rust 端每次点/拖/滚,会把目标屏幕坐标旁路 POST
/// 给岛(见 `EventKitHTTPServer` 的 `/overlay/cursor` 与 Rust 的 `cursor_sink`)。
///
/// v2(fork 自 Codex 的 Fog+Lens 观感,资产全部程序化绘制):
///   - **puck**(镜环 + 箭头指针的组合体)代替裸箭头:落点处一枚缓转掠光的玻璃镜环,
///     移动时收镜、只留箭头滑行,到位后镜环弹现 —— "镜落之处即操作之处"。
///   - **光标先行(travel-then-act)**:Rust 侧 paced 请求会等本叠层滑到位才收到 ACK、
///     才真正落点,涟漪/镜环因此与真实点击同拍(旧版是点完光标才追过去)。
///     `show(arrival:)` 的回调**保证恰好调用一次**,任何早退路径也不例外 —— 它挂着
///     HTTP 响应,漏调会吊死 Rust 侧最多 ~1s(有超时兜底,但不该依赖)。
///   - **只在目标上显示**:落点若已被别的 app 压住,整个不画 —— 判定用 AppKit 的全局
///     窗口命中测试(对齐上游 CUAService 的做法),一次查询、答案永不过期。
///
/// 关键不变量:**穿透点击**(`ignoresMouseEvents`)、**不抢焦点**(`nonactivatingPanel`)、
/// 不抢焦点、跨 Space;窗口不动,全部动效在 CALayer 上。真实光标永远不动。
@MainActor
final class AgentCursorOverlay {
    static let shared = AgentCursorOverlay()

    private var panel: NSPanel?
    /// 镜环+箭头的组合体(anchor 居中,position 即落点)。
    private var puckLayer: CALayer?
    private var lensLayer: CALayer?
    private var glyphLayer: CALayer?
    private var hostScreen: NSScreen?
    private var fadeTimer: Timer?
    /// 最近一次落点与目标 —— 光标常驻到 turn 结束,期间窗口栈随时在变,必须持续复核
    /// 「这个点还属于目标吗」,否则目标切到后台后光标仍浮在最前(实测反馈)。
    private var lastPoint: NSPoint?
    private var lastAXPoint: CGPoint?
    private var lastPID: pid_t?
    private var lastWindowID: CGWindowID?
    private let follower = WindowFollower()

    /// 指针图标尺寸(点)。
    private let glyphSize = NSSize(width: 26, height: 30)
    /// 镜环直径(点)。
    private let lensDiameter: CGFloat = 40
    /// puck 容器边长:容住镜环 + 辉光。
    private let puckSide: CGFloat = 64

    /// 本进程 pid —— 裁剪时排除自家窗口(叠层/岛面板),否则会把自己当遮挡。
    private static let ownPID = ProcessInfo.processInfo.processIdentifier
    private var ownPID: pid_t { Self.ownPID }

    /// 安全兜底:正常情况下由 IslandViewModel 在 turn 结束(.done / 流结束 / cancel)显式 `hide()`,
    /// 实现「常驻直到本次回复完成」。此处只在**彻底错过结束信号**(流挂死、永不收尾)时才强制淡出,
    /// 避免幽灵光标长期赖屏。注意:回复正文的 token 流**不会**重置本计时器(只有 computer 事件
    /// 经 `trackTarget` 才重置),故取值过小会在「做完最后一个动作 → 仍在流式写回复正文」这段把光标提前
    /// 淡掉——设为 10 分钟,实际操作里永远轮不到它,真正的收起以 `.done`/流结束为准。
    private let safetyHideInterval: TimeInterval = 600

    private init() {}

    // MARK: - 对外入口

    /// 在某个屏幕点(AX 约定:左上原点)高亮一次动作。`action` 决定到位后是否伴随点击涟漪。
    /// `windowID` 为目标元素所属窗口的 CGWindowID:据此把光标裁剪到该窗口被前台 app 遮挡后
    /// 的可见区域(只在目标 app 上露出);为 nil 时不裁剪。
    /// `arrival` 在指针**视觉到位**时恰好回调一次(paced 请求以此回 HTTP ACK → Rust 才落点);
    /// 开关关闭/定位失败等早退路径立即回调,绝不吊挂调用方。
    func show(action: String, atScreenPoint axPoint: CGPoint, windowID: CGWindowID? = nil,
              pid: pid_t? = nil, arrival: (() -> Void)? = nil) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.agentCursorEnabled) else {
            arrival?(); return
        }
        guard let (screen, viewPoint) = locate(axPoint) else { arrival?(); return }
        // 这个落点此刻属于目标 app 吗?不属于就不画 —— 画了就是糊在用户正用的窗口上。
        // 上游用的就是这个判定(windowNumberAtPoint:belowWindowWithWindowNumber:),一次
        // 查询、永不过期;此前那套「整窗可见区差集 + mask」两轮都出错,已弃。
        let globalPoint = NSPoint(x: screen.frame.minX + viewPoint.x,
                                  y: screen.frame.minY + viewPoint.y)
        lastPoint = globalPoint
        lastAXPoint = axPoint
        lastPID = pid
        lastWindowID = windowID
        if let pid,
           !WindowVisibility.point(globalPoint, belongsTo: pid, excludingPID: Self.ownPID) {
            // 落点先记到指针上:目标之后露出来时,复核直接在这里重新现身。
            ensurePanel(on: screen)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puckLayer?.position = viewPoint
            CATransaction.commit()
            panel?.orderOut(nil)
            arrival?()      // 仍要回调:paced 请求挂着 HTTP 响应,漏调会吊死内核侧
            return
        }
        ensurePanel(on: screen)
        guard let panel, puckLayer != nil else { arrival?(); return }
        if panel.isVisible == false { panel.orderFrontRegardless() }

        let clickLike = Self.isClickLike(action)
        movePuck(to: viewPoint) { [weak self] in
            // 到位:镜环弹现;点击类动作补涟漪 + 按压回弹,与真实落点同拍。
            if let self {
                self.lensSet(visible: true)
                if clickLike {
                    self.ripple(at: viewPoint)
                    self.clickDip()
                }
            }
            arrival?()
        }
    }

    /// CU 一开始就现身:光标落在目标窗口此刻露出的位置(中心优先)。已停在该目标上就不动;
    /// 目标窗口整个被盖住则不画 —— 画在别人的窗口上会误导。
    /// `frame` 是内核给的逻辑窗口边框(AX 左上原点);台前调度缩略图的窗口服务器几何不能当锚点。
    func present(pid: pid_t?, windowID: CGWindowID?, frame: CGRect? = nil) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.agentCursorEnabled), let pid else { return }
        if let panel, panel.isVisible, lastPID == pid, let p = lastPoint,
           WindowVisibility.point(p, belongsTo: pid, excludingPID: Self.ownPID) {
            return
        }
        let windowFrame = frame ?? windowID.flatMap(WindowVisibility.frame(ofWindow:))
        guard let windowFrame, let anchor = anchorPoint(pid: pid, in: windowFrame) else { return }
        show(action: "state", atScreenPoint: anchor, windowID: windowID, pid: pid)
    }

    /// 窗口里第一个此刻属于目标的点:中心,再试九宫格其余格点。返回 AX 约定的左上原点坐标。
    private func anchorPoint(pid: pid_t, in frame: CGRect) -> CGPoint? {
        guard let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        let fractions: [(CGFloat, CGFloat)] = [(0.5, 0.5), (0.25, 0.25), (0.75, 0.25),
                                               (0.25, 0.75), (0.75, 0.75), (0.5, 0.25),
                                               (0.5, 0.75), (0.25, 0.5), (0.75, 0.5)]
        for (fx, fy) in fractions {
            let point = CGPoint(x: frame.minX + frame.width * fx, y: frame.minY + frame.height * fy)
            let global = NSPoint(x: point.x, y: primaryH - point.y)
            if WindowVisibility.point(global, belongsTo: pid, excludingPID: Self.ownPID) {
                return point
            }
        }
        return nil
    }

    /// 盯住目标 app:窗口移动/切前后台时立刻复核落点归属,不等下一个 CU 动作。动作是秒级
    /// 才来一次的,只在动作时判一次必然过期 —— 那正是「目标在后台、光标却还在最前」的原因。
    func trackTarget(pid: pid_t?) {
        // 每个 CU 事件都续期兜底计时:菜单栏状态项与共享流不看光标画没画出,同样要有兜底收场。
        armFade()
        guard let pid else { return }
        follower.follow(pid: pid) { [weak self] in self?.revalidate() }
    }

    /// 复核落点归属:不再属于目标就收起;被收起后目标重新露出,就在原落点现身。
    private func revalidate() {
        guard let panel, let p = lastPoint, let pid = lastPID else { return }
        let belongs = WindowVisibility.point(p, belongsTo: pid, excludingPID: Self.ownPID)
        if panel.isVisible, !belongs {
            panel.orderOut(nil)
        } else if !panel.isVisible, belongs, let axPoint = lastAXPoint {
            show(action: "state", atScreenPoint: axPoint, windowID: lastWindowID, pid: pid)
        }
    }

    /// 立即隐藏(用户接管 / turn 结束时可调用)。角标与菜单栏一起收场。
    func hide() {
        releaseSession()
        panel?.orderOut(nil)
        // 复位组合体:不清 opacity 的话,下一轮 show() 的 `appearing` 判定(opacity<0.5)
        // 为 false → 走弹簧移动分支,光标会从上一轮的旧落点横跨屏幕"飞入",而非原地淡入。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        puckLayer?.removeAllAnimations()
        puckLayer?.opacity = 0
        lensLayer?.removeAllAnimations()
        lensLayer?.opacity = 1   // 默认镜环在位,下一轮首现即完整形态
        CATransaction.commit()
    }

    /// 显式隐藏与兜底淡出共用的收场:可感知层同一拍放手,避免各自记生命周期后
    /// 出现「光标没了但菜单栏状态项、共享指示器还亮着」这类不一致。
    private func releaseSession() {
        fadeTimer?.invalidate(); fadeTimer = nil
        follower.stop()
        lastPoint = nil; lastAXPoint = nil; lastPID = nil; lastWindowID = nil
        ComputerStatusItem.shared.hide()
        ComputerSharingSession.shared.end()
    }

    // MARK: - 坐标换算

    /// 把 AX 的「左上原点、整桌面」屏幕点换算到目标屏幕 + 该屏幕面板内的视图点(左下原点)。
    private func locate(_ axPoint: CGPoint) -> (NSScreen, CGPoint)? {
        // 主屏高度用于全局翻转(AX 左上 ↔ AppKit 左下共享主屏角原点)。
        guard let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        let globalAppKit = CGPoint(x: axPoint.x, y: primaryH - axPoint.y)
        let screen = NSScreen.screens.first { $0.frame.contains(globalAppKit) }
            ?? NSScreen.main
        guard let screen else { return nil }
        // 面板覆盖 screen.frame;视图点 = 全局点 − 屏幕原点。
        let viewPoint = CGPoint(x: globalAppKit.x - screen.frame.minX,
                                y: globalAppKit.y - screen.frame.minY)
        return (screen, viewPoint)
    }

    // MARK: - 面板与图层

    private func ensurePanel(on screen: NSScreen) {
        if let panel, hostScreen == screen {
            if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
            return
        }
        // 目标换屏:复用面板,迁移到新屏。
        if let panel {
            panel.setFrame(screen.frame, display: false)
            hostScreen = screen
            puckLayer?.removeAllAnimations()
            return
        }

        let p = NSPanel(contentRect: screen.frame,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true            // 穿透:绝不拦截用户的点击
        p.level = .screenSaver                 // 盖在普通窗口/全屏之上(雾幕在下一档)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.animationBehavior = .none

        let host = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        host.autoresizingMask = [.width, .height]   // 换屏 setFrame 时跟随窗口尺寸
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host

        let puck = makePuck()
        host.layer?.addSublayer(puck)

        self.panel = p
        self.puckLayer = puck
        self.hostScreen = screen
    }

    /// 组合体:玻璃镜环(下)+ 箭头指针(上)。anchor 居中 → position 即落点,
    /// 镜环围绕落点,箭头尖端钉在落点。
    private func makePuck() -> CALayer {
        let puck = CALayer()
        puck.bounds = CGRect(x: 0, y: 0, width: puckSide, height: puckSide)
        let center = CGPoint(x: puckSide / 2, y: puckSide / 2)

        let lens = makeLens()
        lens.position = center
        puck.addSublayer(lens)

        let glyph = CALayer()
        glyph.bounds = CGRect(origin: .zero, size: glyphSize)
        glyph.anchorPoint = CGPoint(x: 0, y: 1)   // 尖端(左上)对齐 puck 中心
        glyph.position = center
        glyph.contents = Self.cursorImage(size: glyphSize)
        glyph.contentsGravity = .resizeAspect
        glyph.shadowColor = NSColor.controlAccentColor.cgColor
        glyph.shadowRadius = 6
        glyph.shadowOpacity = 0.55
        glyph.shadowOffset = .zero
        puck.addSublayer(glyph)

        puck.opacity = 0
        self.lensLayer = lens
        self.glyphLayer = glyph
        return puck
    }

    /// 玻璃镜环(fork 自 Codex 的 Lens 意象,程序化绘制,不用任何资产):
    /// 极淡玻璃盘 + 亮描边 + 强调色辉光 + 左上内高光 + 一段缓转的镜面掠光。
    private func makeLens() -> CALayer {
        let d = lensDiameter
        let lens = CALayer()
        lens.bounds = CGRect(x: 0, y: 0, width: d, height: d)

        let glass = CALayer()
        glass.frame = lens.bounds
        glass.cornerRadius = d / 2
        glass.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        glass.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        glass.borderWidth = 1.2
        glass.shadowColor = NSColor.controlAccentColor.cgColor
        glass.shadowRadius = 10
        glass.shadowOpacity = 0.55
        glass.shadowOffset = .zero
        lens.addSublayer(glass)

        // 左上内高光:径向白渐变,限制在盘内 → 玻璃质感。
        let hi = CAGradientLayer()
        hi.type = .radial
        hi.frame = lens.bounds.insetBy(dx: 2, dy: 2)
        hi.cornerRadius = hi.frame.width / 2
        hi.masksToBounds = true
        hi.startPoint = CGPoint(x: 0.30, y: 0.72)   // 图层坐标 y 向上 → 左上偏
        hi.endPoint = CGPoint(x: 1.0, y: 0.0)
        hi.colors = [NSColor.white.withAlphaComponent(0.20).cgColor,
                     NSColor.white.withAlphaComponent(0).cgColor]
        lens.addSublayer(hi)

        // 镜面掠光:圆锥渐变亮一段 ~65° 的弧,用环形描边作 mask,缓慢绕环巡游。
        let shimmer = CAGradientLayer()
        shimmer.type = .conic
        shimmer.frame = lens.bounds
        shimmer.startPoint = CGPoint(x: 0.5, y: 0.5)
        shimmer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmer.colors = [NSColor.white.withAlphaComponent(0.6).cgColor,
                          NSColor.white.withAlphaComponent(0).cgColor,
                          NSColor.white.withAlphaComponent(0).cgColor]
        shimmer.locations = [0, 0.18, 1]
        let ringMask = CAShapeLayer()
        ringMask.path = CGPath(ellipseIn: lens.bounds.insetBy(dx: 1.2, dy: 1.2), transform: nil)
        ringMask.fillColor = NSColor.clear.cgColor
        ringMask.strokeColor = NSColor.black.cgColor
        ringMask.lineWidth = 2.4
        shimmer.mask = ringMask
        lens.addSublayer(shimmer)

        let sweep = CABasicAnimation(keyPath: "transform.rotation.z")
        sweep.fromValue = 0
        sweep.toValue = 2 * Double.pi
        sweep.duration = 7
        sweep.repeatCount = .infinity
        shimmer.add(sweep, forKey: "shimmer")

        return lens
    }

    // MARK: - 移动与动效

    /// 平滑(弹簧)移动组合体到视图点,并在**视觉到位**时恰好回调一次 `arrival`。
    /// 首次出现原地淡入;移动途中收起镜环(只留箭头滑行),到位由调用方决定何时亮镜。
    /// 到位时刻按距离折算(短跳快、跨屏封顶 0.6s)——弹簧尾段是亚像素收敛,不必等完。
    private func movePuck(to point: CGPoint, arrival: @escaping () -> Void) {
        guard let puck = puckLayer else { arrival(); return }
        let appearing = puck.opacity < 0.5
        if appearing {
            puck.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puck.position = point
            CATransaction.commit()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1; fade.duration = 0.18
            puck.add(fade, forKey: "fadeIn")
            puck.opacity = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { arrival() }
            return
        }
        let from = puck.presentation()?.position ?? puck.position
        let dist = hypot(point.x - from.x, point.y - from.y)
        if dist < 8 {
            // 原地/微距:不值得一段旅程,直接就位。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puck.position = point
            CATransaction.commit()
            puck.opacity = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { arrival() }
            return
        }
        lensSet(visible: false)   // 起飞收镜,旅途只留箭头
        let spring = CASpringAnimation(keyPath: "position")
        spring.fromValue = from
        spring.toValue = point
        spring.damping = 24
        spring.stiffness = 240
        spring.mass = 1
        spring.initialVelocity = 0
        spring.duration = spring.settlingDuration
        puck.add(spring, forKey: "move")
        puck.position = point
        puck.opacity = 1
        let visualArrival = min(0.16 + Double(dist) / 2400.0, 0.60)
        DispatchQueue.main.asyncAfter(deadline: .now() + visualArrival) { arrival() }
    }

    /// 镜环显隐:现身带一记 1.3→1.0 的落定弹缩,隐去为快速淡出。
    private func lensSet(visible: Bool) {
        guard let lens = lensLayer else { return }
        let target: Float = visible ? 1 : 0
        guard lens.opacity != target else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = lens.presentation()?.opacity ?? lens.opacity
        fade.toValue = target
        fade.duration = visible ? 0.22 : 0.12
        lens.add(fade, forKey: "lensFade")
        if visible {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 1.3
            pop.toValue = 1.0
            pop.duration = 0.22
            pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
            lens.add(pop, forKey: "lensPop")
        }
        lens.opacity = target
    }

    /// 点击按压:整个组合体短促缩放回弹,给"按下去了"的手感。
    private func clickDip() {
        guard let puck = puckLayer else { return }
        let dip = CABasicAnimation(keyPath: "transform.scale")
        dip.fromValue = 1.0
        dip.toValue = 0.9
        dip.duration = 0.09
        dip.autoreverses = true
        dip.timingFunction = CAMediaTimingFunction(name: .easeOut)
        puck.add(dip, forKey: "dip")
    }

    /// 点击涟漪:在落点泛起一圈强调色描边圆,扩散并淡出。
    private func ripple(at point: CGPoint) {
        guard let host = panel?.contentView?.layer else { return }
        let ring = CAShapeLayer()
        let r: CGFloat = 9
        ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
        ring.position = point
        ring.fillColor = NSColor.clear.cgColor
        ring.strokeColor = NSColor.controlAccentColor.cgColor
        ring.lineWidth = 2.5
        host.addSublayer(ring)

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.4; grow.toValue = 2.2
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9; fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true
        ring.opacity = 0
        ring.add(group, forKey: "ripple")
        // 动画结束后自移除。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ring.removeFromSuperlayer() }
    }

    // MARK: - 空闲淡出

    private func armFade() {
        fadeTimer?.invalidate()
        // 常驻直到任务完成:仅作安全兜底(见 `safetyHideInterval`),正常由 turn 结束显式 hide()。
        fadeTimer = Timer.scheduledTimer(withTimeInterval: safetyHideInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.fadeOut() }
        }
    }

    private func fadeOut() {
        // 兜底淡出后不再复核现身,等下一个 CU 动作重新定位。
        releaseSession()
        guard let puckLayer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = puckLayer.presentation()?.opacity ?? 1
        fade.toValue = 0; fade.duration = 0.3
        puckLayer.add(fade, forKey: "fadeOut")
        puckLayer.opacity = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            // 淡出期间又来了新动作会重新记下落点,那时面板归新动作所有,不能再撤。
            guard let self, self.lastPoint == nil else { return }
            self.panel?.orderOut(nil)
        }
    }

    // MARK: - 工具

    private static func isClickLike(_ action: String) -> Bool {
        // 点击/拖拽/二级动作/设值有明确「触发点」,值得泛涟漪;滚动只移动指针不泛圈。
        // drag_end 是 Rust 侧拖拽成功后补发的**终点**事件:指针滑到落点并泛涟漪,
        // 与 drag(起点)合起来呈现完整拖拽轨迹。
        switch action {
        case "click", "drag", "drag_end", "perform_secondary_action", "set_value", "select_text": return true
        default: return false
        }
    }

    /// 程序化绘制一枚强调色箭头指针(尖端在左上),供图层做 contents。flipped 上下文 →
    /// 用左上原点坐标绘制,尖端落在 (0,0)。
    private static func cursorImage(size: NSSize) -> CGImage? {
        let img = NSImage(size: size, flipped: true) { _ in
            let p = NSBezierPath()
            let w = size.width, h = size.height
            // 经典箭头轮廓(比例化到 w×h,尖端在左上)。
            p.move(to: CGPoint(x: 0.04 * w, y: 0.02 * h))
            p.line(to: CGPoint(x: 0.04 * w, y: 0.78 * h))
            p.line(to: CGPoint(x: 0.26 * w, y: 0.58 * h))
            p.line(to: CGPoint(x: 0.40 * w, y: 0.92 * h))
            p.line(to: CGPoint(x: 0.55 * w, y: 0.86 * h))
            p.line(to: CGPoint(x: 0.41 * w, y: 0.54 * h))
            p.line(to: CGPoint(x: 0.66 * w, y: 0.52 * h))
            p.close()
            NSColor.controlAccentColor.setFill()
            p.fill()
            NSColor.white.withAlphaComponent(0.95).setStroke()
            p.lineWidth = 1.5
            p.stroke()
            return true
        }
        var rect = CGRect(origin: .zero, size: size)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
